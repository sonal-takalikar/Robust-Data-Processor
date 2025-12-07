import json
import boto3
import os
import time
from datetime import datetime

dynamodb = boto3.resource('dynamodb')
table = dynamodb.Table(os.environ['DYNAMODB_TABLE'])

def lambda_handler(event, context):
    """
    SQS-triggered worker that processes messages
    Simulates heavy processing and stores in DynamoDB
    """
    for record in event['Records']:
        try:
            # Parse message from SQS
            message = json.loads(record['body'])
            
            tenant_id = message['tenant_id']
            log_id = message['log_id']
            text = message['text']
            source = message['source']
            
            # Simulate heavy processing (0.05s per character)
            char_count = len(text)
            sleep_time = char_count * 0.05
            
            print(f"Processing {log_id} for tenant {tenant_id}: {char_count} chars, sleeping {sleep_time}s")
            time.sleep(sleep_time)
            
            # Simple data modification (redact phone numbers)
            modified_text = text
            import re
            modified_text = re.sub(r'\d{3}-\d{4}', '[REDACTED]', modified_text)
            
            # Store in DynamoDB with tenant isolation
            from decimal import Decimal
            table.put_item(
                Item={
                    'tenant_id': tenant_id,  # Partition key
                    'log_id': log_id,        # Sort key
                    'source': source,
                    'original_text': text,
                    'modified_data': modified_text,
                    'char_count': Decimal(str(char_count)),
                    'processing_time_seconds': Decimal(str(sleep_time)),
                    'processed_at': datetime.utcnow().isoformat(),
                    'received_at': message.get('received_at', '')
                }
            )
            
            print(f"Successfully processed {log_id} for tenant {tenant_id}")
        
        except Exception as e:
            print(f"Error processing message: {str(e)}")
            # SQS will retry automatically due to visibility timeout
            raise  # Re-raise to trigger retry
    
    return {
        'statusCode': 200,
        'body': json.dumps('Processing complete')
    }