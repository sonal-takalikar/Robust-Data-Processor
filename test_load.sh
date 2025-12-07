#!/bin/bash

# Load environment variables from .env file
if [ -f .env ]; then
    export $(cat .env | grep -v '^#' | xargs)
else
    echo "Error: .env file not found!"
    exit 1
fi

echo "========================================="
echo "LOAD TEST: 1000 Requests Per Minute"
echo "========================================="
echo "API URL: $API_URL"
echo ""

# Create temp file for results
RESULTS_FILE=$(mktemp)

# Function to send JSON request
send_json() {
    local id=$1
    local tenant="acme"
    local response=$(curl -X POST "$API_URL" \
        -H "Content-Type: application/json" \
        -d "{\"tenant_id\":\"$tenant\",\"log_id\":\"load-json-$id\",\"text\":\"Load test message number $id from tenant $tenant\"}" \
        -s -o /dev/null -w "%{http_code}")
    echo "$response" >> "$RESULTS_FILE"
}

# Function to send text request
send_text() {
    local id=$1
    local tenant="beta"
    local response=$(curl -X POST "$API_URL" \
        -H "Content-Type: text/plain" \
        -H "X-Tenant-ID: $tenant" \
        -d "Load test log entry number $id from tenant $tenant at $(date +%s)" \
        -s -o /dev/null -w "%{http_code}")
    echo "$response" >> "$RESULTS_FILE"
}

echo "Sending 1000 requests over 60 seconds (~17 req/sec)..."
echo "Starting at: $(date)"
start_time=$(date +%s)

# Send requests at ~17/second (1000 over 60 seconds)
for i in {1..1000}; do
    if [ $((i % 2)) -eq 0 ]; then
        send_json $i &
    else
        send_text $i &
    fi
    
    # Sleep every 17 requests to maintain ~17 req/sec rate
    if [ $((i % 17)) -eq 0 ]; then
        sleep 1
    fi
done

# Wait for all background jobs to complete
echo "Waiting for all requests to complete..."
wait

end_time=$(date +%s)
duration=$((end_time - start_time))

# Count results
total=$(wc -l < "$RESULTS_FILE")
success=$(grep -c "^202$" "$RESULTS_FILE" 2>/dev/null || echo 0)
http_503=$(grep -c "^503$" "$RESULTS_FILE" 2>/dev/null || echo 0)
http_500=$(grep -c "^500$" "$RESULTS_FILE" 2>/dev/null || echo 0)
other=$(grep -v "^202$\|^503$\|^500$" "$RESULTS_FILE" | wc -l)

# Calculate rate
rpm=$(awk "BEGIN {printf \"%.0f\", ($total / $duration) * 60}")

echo ""
echo "========================================="
echo "LOAD TEST RESULTS"
echo "========================================="
echo "Total Requests:     $total"
echo "Duration:           ${duration}s"
echo "Requests/Min:       $rpm RPM"
echo ""
echo "✅ Success (202):   $success ($(awk "BEGIN {printf \"%.1f\", ($success/$total)*100}")%)"
echo "⚠️  Throttled (503): $http_503 ($(awk "BEGIN {printf \"%.1f\", ($http_503/$total)*100}")%)"
echo "❌ Errors (500):    $http_500"
echo "❓ Other:           $other"
echo "========================================="

# Cleanup
rm "$RESULTS_FILE"

echo ""
echo "Waiting 10 seconds for processing..."
sleep 10

echo "Checking DynamoDB count..."
aws dynamodb scan \
  --table-name log-processor-db \
  --select COUNT \
  --profile memlab \
  --region us-east-2 \
  --query 'Count' \
  --output text

echo ""
echo "To verify tenant isolation:"
echo "aws dynamodb query --table-name log-processor-db --key-condition-expression 'tenant_id = :tid' --expression-attribute-values '{\":tid\":{\"S\":\"acme\"}}' --profile memlab --region us-east-2 --select COUNT"