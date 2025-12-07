#!/bin/bash
export AWS_PROFILE=memlab

# Load environment variables from .env file
if [ -f .env ]; then
    export $(cat .env | grep -v '^#' | xargs)
else
    echo "Error: .env file not found!"
    echo "Copy .env.example to .env and fill in your values"
    exit 1
fi

echo "Deploying Log Processor System..."
echo "Region: $AWS_REGION"

# Validate required variables
if [ -z "$QUEUE_URL" ] || [ -z "$ROLE_ARN" ] || [ -z "$AWS_REGION" ]; then
    echo "Error: Missing required environment variables in .env"
    exit 1
fi

# Create deployment packages
echo "Creating Lambda deployment packages..."

# API Lambda
mkdir -p api_package
cp api_lambda.py api_package/lambda_function.py
cd api_package
zip -r ../api_lambda.zip .
cd ..
rm -rf api_package

# Worker Lambda
mkdir -p worker_package
cp worker_lambda.py worker_package/lambda_function.py
cd worker_package
zip -r ../worker_lambda.zip .
cd ..
rm -rf worker_package

# Deploy API Lambda
echo "Deploying API Lambda..."
API_FUNCTION_NAME="log-api-ingest"

aws lambda create-function \
    --function-name $API_FUNCTION_NAME \
    --runtime python3.11 \
    --role $ROLE_ARN \
    --handler lambda_function.lambda_handler \
    --zip-file fileb://api_lambda.zip \
    --timeout 30 \
    --memory-size 256 \
    --environment Variables="{QUEUE_URL=$QUEUE_URL}" \
    --region $AWS_REGION 2>/dev/null || \
aws lambda update-function-code \
    --function-name $API_FUNCTION_NAME \
    --zip-file fileb://api_lambda.zip \
    --region $AWS_REGION

# Deploy Worker Lambda
echo "Deploying Worker Lambda..."
WORKER_FUNCTION_NAME="log-worker-processor"

aws lambda create-function \
    --function-name $WORKER_FUNCTION_NAME \
    --runtime python3.11 \
    --role $ROLE_ARN \
    --handler lambda_function.lambda_handler \
    --zip-file fileb://worker_lambda.zip \
    --timeout 300 \
    --memory-size 512 \
    --environment Variables="{DYNAMODB_TABLE=$DYNAMODB_TABLE}" \
    --region $AWS_REGION 2>/dev/null || \
aws lambda update-function-code \
    --function-name $WORKER_FUNCTION_NAME \
    --zip-file fileb://worker_lambda.zip \
    --region $AWS_REGION

# Get SQS Queue ARN
QUEUE_ARN=$(aws sqs get-queue-attributes \
    --queue-url $QUEUE_URL \
    --attribute-names QueueArn \
    --region $AWS_REGION \
    --query 'Attributes.QueueArn' \
    --output text)

# Connect Worker to SQS
echo "Connecting Worker Lambda to SQS..."
aws lambda create-event-source-mapping \
    --function-name $WORKER_FUNCTION_NAME \
    --event-source-arn $QUEUE_ARN \
    --batch-size 10 \
    --region $AWS_REGION 2>/dev/null || echo "Event source mapping already exists"

# Create API Gateway
echo "Creating API Gateway..."
API_ID=$(aws apigatewayv2 create-api \
    --name "log-processor-api" \
    --protocol-type HTTP \
    --region $AWS_REGION \
    --query 'ApiId' \
    --output text 2>/dev/null)

if [ -z "$API_ID" ]; then
    echo "API already exists, fetching existing API ID..."
    API_ID=$(aws apigatewayv2 get-apis \
        --region $AWS_REGION \
        --query "Items[?Name=='log-processor-api'].ApiId" \
        --output text)
fi

# Get Lambda ARN
LAMBDA_ARN=$(aws lambda get-function \
    --function-name $API_FUNCTION_NAME \
    --region $AWS_REGION \
    --query 'Configuration.FunctionArn' \
    --output text)

# Create integration
INTEGRATION_ID=$(aws apigatewayv2 create-integration \
    --api-id $API_ID \
    --integration-type AWS_PROXY \
    --integration-uri $LAMBDA_ARN \
    --payload-format-version 2.0 \
    --region $AWS_REGION \
    --query 'IntegrationId' \
    --output text 2>/dev/null)

if [ -z "$INTEGRATION_ID" ]; then
    INTEGRATION_ID=$(aws apigatewayv2 get-integrations \
        --api-id $API_ID \
        --region $AWS_REGION \
        --query 'Items[0].IntegrationId' \
        --output text)
fi

# Create route
aws apigatewayv2 create-route \
    --api-id $API_ID \
    --route-key "POST /ingest" \
    --target integrations/$INTEGRATION_ID \
    --region $AWS_REGION 2>/dev/null || echo "Route already exists"

# Create stage
aws apigatewayv2 create-stage \
    --api-id $API_ID \
    --stage-name prod \
    --auto-deploy \
    --region $AWS_REGION 2>/dev/null || echo "Stage already exists"

# Grant API Gateway permission to invoke Lambda
aws lambda add-permission \
    --function-name $API_FUNCTION_NAME \
    --statement-id apigateway-invoke \
    --action lambda:InvokeFunction \
    --principal apigateway.amazonaws.com \
    --source-arn "arn:aws:execute-api:$AWS_REGION:*:$API_ID/*/*/ingest" \
    --region $AWS_REGION 2>/dev/null || echo "Permission already exists"

# Get API URL
API_URL="https://$API_ID.execute-api.$AWS_REGION.amazonaws.com/prod/ingest"

echo ""
echo "================================"
echo "Deployment Complete!"
echo "================================"
echo "API URL: $API_URL"
echo ""
echo "Add this to your .env file:"
echo "API_URL=$API_URL"
echo ""
echo "Test with JSON:"
echo "curl -X POST $API_URL \\"
echo "  -H 'Content-Type: application/json' \\"
echo "  -d '{\"tenant_id\":\"acme\",\"log_id\":\"123\",\"text\":\"User 555-0199 logged in\"}'"
echo ""
echo "Test with Text:"
echo "curl -X POST $API_URL \\"
echo "  -H 'Content-Type: text/plain' \\"
echo "  -H 'X-Tenant-ID: beta' \\"
echo "  -d 'Raw log data from server'"
echo ""