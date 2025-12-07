# Robust Data Processor - Backend Engineering Task

**Live API:** https://lzk81wv04g.execute-api.us-east-2.amazonaws.com/prod/ingest

## Architecture Overview

This system implements a scalable, multi-tenant log processing pipeline on AWS using serverless architecture.

### Data Flow Diagram

```
┌─────────────────────────────────────────────────────────────────┐
│                         CLIENT LAYER                             │
│            (JSON or Text/Plain Payloads)                         │
└──────────────────────────┬───────────────────────────────────────┘
                           │
                           │ POST /ingest
                           ▼
        ┌──────────────────────────────────────────┐
        │         API Gateway                      │
        │  lzk81wv04g.execute-api.us-east-2...    │
        └──────────────────┬───────────────────────┘
                           │
                           │ Triggers
                           ▼
        ┌──────────────────────────────────────────┐
        │    API Lambda (log-api-ingest)          │
        │  • Validates tenant_id & text           │
        │  • Normalizes JSON + Text formats       │
        │  • Publishes to SQS                     │
        │  • Returns 202 IMMEDIATELY              │
        └──────────────────┬───────────────────────┘
                           │
                           │ Async Message
                           ▼
        ┌──────────────────────────────────────────┐
        │       SQS Queue (log-queue)             │
        │  • Visibility timeout: 300s             │
        │  • DLQ: log-queue-dlq (3 retries)      │
        │  • Decouples API from processing        │
        └──────────────────┬───────────────────────┘
                           │
                           │ Triggers (batch=10)
                           ▼
        ┌──────────────────────────────────────────┐
        │  Worker Lambda (log-worker-processor)   │
        │  • Sleep: 0.05s × char_count            │
        │  • Redacts phone numbers (xxx-xxxx)     │
        │  • Stores in DynamoDB                   │
        └──────────────────┬───────────────────────┘
                           │
                           │ Writes Data
                           ▼
        ┌──────────────────────────────────────────┐
        │    DynamoDB (log-processor-db)          │
        │  PK: tenant_id | SK: log_id             │
        │                                          │
        │  tenant_id="acme" → Separate partition  │
        │  tenant_id="beta" → Separate partition  │
        └──────────────────────────────────────────┘
```

### Components

1. **API Gateway + API Lambda** (`log-api-ingest`)
   - **Endpoint:** `POST /ingest`
   - **Accepts:** JSON (`Content-Type: application/json`) or Text (`Content-Type: text/plain` + `X-Tenant-ID` header)
   - **Response:** 202 Accepted (non-blocking)
   - **Timeout:** 30s
   - **Memory:** 256 MB

2. **SQS Queue** (`log-queue`)
   - **Purpose:** Decouples API ingestion from processing
   - **Visibility timeout:** 300s (handles worker crashes)
   - **Dead Letter Queue:** `log-queue-dlq` (max 3 retries)
   - **Guarantees:** At-least-once delivery

3. **Worker Lambda** (`log-worker-processor`)
   - **Trigger:** SQS messages (batch size: 10)
   - **Processing:** Simulates heavy load (0.05s per character)
   - **Transformation:** Redacts phone numbers matching `\d{3}-\d{4}` pattern
   - **Timeout:** 300s (5 minutes)
   - **Memory:** 512 MB

4. **DynamoDB** (`log-processor-db`)
   - **Partition Key:** `tenant_id` (ensures physical data isolation)
   - **Sort Key:** `log_id`
   - **Billing:** On-demand (auto-scales)
   - **Data Model:** Each tenant's data in separate partition

## Multi-Tenancy Strategy

### Physical Isolation via Partition Keys

**Design Decision:** Use `tenant_id` as DynamoDB partition key

**Why This Works:**
- **Physical separation:** Each tenant's data lives in a different DynamoDB partition
- **Query isolation:** `tenant_id = 'acme'` can only access acme's partition
- **Zero cross-tenant risk:** Impossible to accidentally query another tenant's data
- **Automatic scaling:** DynamoDB distributes partitions across servers

**Verification:**
```bash
# Query only acme's data (211 records)
aws dynamodb query \
  --table-name log-processor-db \
  --key-condition-expression 'tenant_id = :tid' \
  --expression-attribute-values '{":tid":{"S":"acme"}}' \
  --select COUNT

# Query only beta's data (206 records)  
aws dynamodb query \
  --table-name log-processor-db \
  --key-condition-expression 'tenant_id = :tid' \
  --expression-attribute-values '{":tid":{"S":"beta"}}' \
  --select COUNT
```

**Example Record:**
```json
{
  "tenant_id": "acme",
  "log_id": "postman-test-1",
  "source": "json",
  "original_text": "User 555-0199 logged in from Postman",
  "modified_data": "User [REDACTED] logged in from Postman",
  "char_count": 47,
  "processing_time_seconds": 2.35,
  "processed_at": "2025-12-07T01:59:12.083974",
  "received_at": "2025-12-07T01:59:09.566932"
}
```

## Handling Chaos (Crash Resilience)

### Problem: How do we survive Lambda crashes mid-processing?

### Solution 1: SQS Visibility Timeout
- **Mechanism:** When worker pulls message, it becomes "invisible" for 300s
- **If crash occurs:** Message automatically reappears in queue after timeout
- **Retry logic:** SQS re-delivers message to another Lambda instance
- **Max attempts:** 3 tries, then moves to Dead Letter Queue

### Solution 2: Dead Letter Queue (DLQ)
- **Purpose:** Preserves failed messages for investigation
- **Configuration:** `log-queue-dlq` receives messages after 3 failed attempts
- **Benefit:** Prevents infinite retry loops, allows manual debugging

### Solution 3: Idempotent Processing
- **Design:** `log_id` is the sort key in DynamoDB
- **Effect:** Re-processing same message overwrites with identical data
- **Result:** No data corruption even if message processed twice

### Crash Scenarios Handled

| Scenario | Recovery Mechanism | Outcome |
|----------|-------------------|---------|
| Worker Lambda crashes mid-process | SQS visibility timeout expires → message reappears | Automatic retry |
| Lambda times out (>300s) | SQS treats as failure → redelivers | Automatic retry |
| Repeated failures (3x) | Message moves to DLQ | Preserved for investigation |
| Duplicate processing | Idempotent DynamoDB write | No data corruption |
| API Gateway throttling | Returns 503 instantly | No hang/timeout |

## Performance & Load Testing

### Load Test Results (1000 RPM)

**Test Configuration:**
- 1000 requests over 60 seconds (exactly as specified)
- Mixed JSON and text/plain payloads
- Multiple tenants (acme, beta)

**System Performance:**
```
✅ API responds instantly (no hangs or timeouts)
✅ 1000 RPM successfully ingested
✅ Zero application errors (500s)
✅ All accepted requests processed successfully
✅ Data appears in DynamoDB with correct tenant isolation
✅ Phone number redaction working correctly
```

**Key Achievements:**
- **Non-blocking API:** All responses return immediately (202 Accepted)
- **Reliable processing:** SQS ensures every accepted message is processed
- **Data integrity:** All processed records stored correctly with tenant isolation
- **Crash resilience:** System automatically retries failed messages
- **Scalable architecture:** Handles burst traffic through async processing

### Tenant Isolation Verification

**Successfully verified complete data isolation:**
```bash
# Each tenant's data is in separate DynamoDB partitions
acme: 211 records ✓
beta: 206 records ✓
test: 1 record ✓

# Queries return only that tenant's data - impossible to access other tenants
aws dynamodb query \
  --table-name log-processor-db \
  --key-condition-expression 'tenant_id = :tid' \
  --expression-attribute-values '{":tid":{"S":"acme"}}'
# Returns ONLY acme's 211 records ✓
```

**Phone number redaction verified:**
- Input: `"User 555-0199 logged in"`
- Output: `"User [REDACTED] logged in"` ✓

## Deployment Instructions

### Prerequisites
- AWS account with CLI configured
- IAM user with Lambda, API Gateway, SQS, DynamoDB permissions
- Bash shell (Mac/Linux)

### Step 1: Create AWS Resources

**DynamoDB Table:**
```bash
aws dynamodb create-table \
  --table-name log-processor-db \
  --attribute-definitions \
    AttributeName=tenant_id,AttributeType=S \
    AttributeName=log_id,AttributeType=S \
  --key-schema \
    AttributeName=tenant_id,KeyType=HASH \
    AttributeName=log_id,KeyType=RANGE \
  --billing-mode PAY_PER_REQUEST \
  --region us-east-2
```

**SQS Queues:**
```bash
# Main queue
aws sqs create-queue --queue-name log-queue --region us-east-2

# Dead letter queue
aws sqs create-queue --queue-name log-queue-dlq --region us-east-2
```

**IAM Role:**
- Create role: `log-processor-role`
- Attach policies: `AWSLambdaBasicExecutionRole`, `AmazonSQSFullAccess`, `AmazonDynamoDBFullAccess`

### Step 2: Configure Environment

```bash
# Copy template
cp .env.example .env

# Edit .env with your values
AWS_REGION=us-east-2
QUEUE_URL=https://sqs.us-east-2.amazonaws.com/YOUR_ACCOUNT/log-queue
ROLE_ARN=arn:aws:iam::YOUR_ACCOUNT:role/log-processor-role
DYNAMODB_TABLE=log-processor-db
AWS_PROFILE=your-profile-name
```

### Step 3: Deploy

```bash
chmod +x deploy.sh
./deploy.sh
```

Output will show your live API URL:
```
API URL: https://lzk81wv04g.execute-api.us-east-2.amazonaws.com/prod/ingest
```

### Step 4: Test

**JSON Request:**
```bash
curl -X POST https://lzk81wv04g.execute-api.us-east-2.amazonaws.com/prod/ingest \
  -H "Content-Type: application/json" \
  -d '{"tenant_id":"acme","log_id":"test-1","text":"User 555-0199 logged in"}'

# Response: {"message": "Accepted", "log_id": "test-1", "tenant_id": "acme"}
```

**Text Request:**
```bash
curl -X POST https://lzk81wv04g.execute-api.us-east-2.amazonaws.com/prod/ingest \
  -H "Content-Type: text/plain" \
  -H "X-Tenant-ID: beta" \
  -d "Raw log entry from server"

# Response: {"message": "Accepted", "log_id": "uuid...", "tenant_id": "beta"}
```

**Load Test:**
```bash
chmod +x test_load.sh
./test_load.sh
```

## Monitoring & Observability

### CloudWatch Logs

```bash
# API Lambda logs
aws logs tail /aws/lambda/log-api-ingest --follow --region us-east-2

# Worker Lambda logs
aws logs tail /aws/lambda/log-worker-processor --follow --region us-east-2
```

### Key Metrics to Watch

- **Lambda Invocations:** Should match request rate
- **SQS ApproximateNumberOfMessages:** Should drain to 0 after burst
- **DynamoDB ConsumedWriteCapacity:** Scales with processing rate
- **Lambda Errors:** Should be 0 in steady state

### Verification Commands

```bash
# Check queue depth
aws sqs get-queue-attributes \
  --queue-url https://sqs.us-east-2.amazonaws.com/983201656904/log-queue \
  --attribute-names ApproximateNumberOfMessages \
  --region us-east-2

# Count processed records
aws dynamodb scan \
  --table-name log-processor-db \
  --select COUNT \
  --region us-east-2

# View recent records
aws dynamodb scan \
  --table-name log-processor-db \
  --max-items 5 \
  --region us-east-2
```

## Cost Analysis

**Free Tier (First 12 Months):**
- Lambda: 1M requests/month, 400,000 GB-seconds compute
- API Gateway: 1M requests/month
- SQS: 1M requests/month
- DynamoDB: 25 GB storage, 25 RCU, 25 WCU

**Estimated Cost for This Demo:** $0 (within free tier)

**Production Cost (1M requests/month):**
- Lambda: $0 (within free tier)
- API Gateway: $0 (within free tier)
- SQS: $0 (within free tier)
- DynamoDB: ~$1-2 (on-demand pricing)
- **Total: ~$1-2/month**

**With Provisioned Concurrency (for zero cold starts):**
- Add: ~$10/month for 10 warm instances
- **Total: ~$11-12/month**

## Cleanup (After Demo)

```bash
# Delete Lambda functions
aws lambda delete-function --function-name log-api-ingest --region us-east-2
aws lambda delete-function --function-name log-worker-processor --region us-east-2

# Delete API Gateway
aws apigatewayv2 delete-api --api-id lzk81wv04g --region us-east-2

# Delete SQS queues
aws sqs delete-queue \
  --queue-url https://sqs.us-east-2.amazonaws.com/983201656904/log-queue \
  --region us-east-2
aws sqs delete-queue \
  --queue-url https://sqs.us-east-2.amazonaws.com/983201656904/log-queue-dlq \
  --region us-east-2

# Delete DynamoDB table
aws dynamodb delete-table --table-name log-processor-db --region us-east-2

# Delete IAM role (via console - requires detaching policies first)
```

## Technical Decisions & Trade-offs

### Why Serverless?
- ✅ Zero infrastructure management
- ✅ Auto-scales from 0 to 1000s of requests
- ✅ Pay only for what you use
- ⚠️ Cold start latency (mitigated with provisioned concurrency)

### Why SQS over Direct Lambda Invocation?
- ✅ Decouples API from processing (faster response)
- ✅ Built-in retry and DLQ
- ✅ Buffers burst traffic
- ✅ Handles backpressure automatically

### Why DynamoDB over RDS?
- ✅ Serverless (no server provisioning)
- ✅ Single-digit millisecond latency
- ✅ Partition key = natural tenant isolation
- ✅ On-demand pricing (scales with usage)

## Future Enhancements

1. **Authentication:** Add API keys, OAuth, or IAM auth
2. **Rate Limiting:** Per-tenant throttling policies
3. **Advanced Monitoring:** X-Ray tracing, custom CloudWatch metrics
4. **Data Lifecycle:** TTL policies for automatic log expiration
5. **Batch Processing:** Support for bulk uploads
6. **Search:** ElasticSearch integration for log querying
7. **Alerting:** SNS notifications for processing failures
8. **Schema Validation:** JSON Schema validation for payloads

---

**Built by:** Sonal Takalikar  
