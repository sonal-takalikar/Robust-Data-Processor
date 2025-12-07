import json
import boto3
import os
import uuid
from datetime import datetime

sqs = boto3.client('sqs')
QUEUE_URL = os.environ['QUEUE_URL']

def lambda_handler(event, context):
    """
    API Gateway Lambda handler for /ingest endpoint
    Handles both JSON and text/plain content types
    """
    try:
        content_type = event.get('headers', {}).get('content-type', '') or \
                       event.get('headers', {}).get('Content-Type', '')
        
        body = event.get('body', '')
        
        # Handle JSON payload
        if 'application/json' in content_type:
            data = json.loads(body)
            tenant_id = data.get('tenant_id')
            log_id = data.get('log_id', str(uuid.uuid4()))
            text = data.get('text', '')
            source = 'json'
            
            if not tenant_id or not text:
                return {
                    'statusCode': 400,
                    'body': json.dumps({'error': 'Missing tenant_id or text'})
                }
        
        # Handle text/plain payload
        elif 'text/plain' in content_type:
            tenant_id = event.get('headers', {}).get('x-tenant-id') or \
                       event.get('headers', {}).get('X-Tenant-ID')
            
            if not tenant_id:
                return {
                    'statusCode': 400,
                    'body': json.dumps({'error': 'Missing X-Tenant-ID header'})
                }
            
            text = body
            log_id = str(uuid.uuid4())
            source = 'text_upload'
        
        else:
            return {
                'statusCode': 400,
                'body': json.dumps({'error': 'Unsupported content type'})
            }
        
        # Normalize message for queue
        message = {
            'tenant_id': tenant_id,
            'log_id': log_id,
            'text': text,
            'source': source,
            'received_at': datetime.utcnow().isoformat()
        }
        
        # Send to SQS (non-blocking)
        sqs.send_message(
            QueueUrl=QUEUE_URL,
            MessageBody=json.dumps(message)
        )
        
        # Return immediately (async)
        return {
            'statusCode': 202,
            'body': json.dumps({
                'message': 'Accepted',
                'log_id': log_id,
                'tenant_id': tenant_id
            })
        }
    
    except Exception as e:
        print(f"Error: {str(e)}")
        return {
            'statusCode': 500,
            'body': json.dumps({'error': 'Internal server error'})
        }