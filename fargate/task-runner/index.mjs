/**
 * Fargate: Task Runner
 * Continuously polls the clean-queue and quarantine-queue.
 *
 * Clean queue message   → update DynamoDB status: 'processing'
 *                       → forward to salesforce-queue for upload
 * Quarantine queue msg  → update DynamoDB status: 'infected'
 *
 * Runs as a long-lived ECS service. Auto-scales based on queue depth.
 */

import {
  SQSClient,
  ReceiveMessageCommand,
  DeleteMessageCommand,
  SendMessageCommand,
} from '@aws-sdk/client-sqs';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, UpdateCommand } from '@aws-sdk/lib-dynamodb';

const REGION = process.env.AWS_REGION || 'ap-southeast-2';
const CLEAN_QUEUE_URL = process.env.CLEAN_QUEUE_URL;
const QUARANTINE_QUEUE_URL = process.env.QUARANTINE_QUEUE_URL;
const SALESFORCE_QUEUE_URL = process.env.SALESFORCE_QUEUE_URL;
const FILES_TABLE = process.env.FILES_TABLE;

const sqs = new SQSClient({ region: REGION });
const dynamo = DynamoDBDocumentClient.from(new DynamoDBClient({ region: REGION }));

let running = true;

// Graceful shutdown
process.on('SIGTERM', () => {
  console.log('SIGTERM received — stopping after current poll cycle');
  running = false;
});
process.on('SIGINT', () => {
  console.log('SIGINT received — stopping');
  running = false;
});

async function pollQueue(queueUrl, handler) {
  if (!running) return;
  try {
    const result = await sqs.send(new ReceiveMessageCommand({
      QueueUrl: queueUrl,
      MaxNumberOfMessages: 10,
      WaitTimeSeconds: 20,  // long-polling
    }));

    if (!result.Messages || result.Messages.length === 0) return;

    await Promise.allSettled(result.Messages.map(async (msg) => {
      try {
        await handler(msg);
        await sqs.send(new DeleteMessageCommand({
          QueueUrl: queueUrl,
          ReceiptHandle: msg.ReceiptHandle,
        }));
      } catch (err) {
        // Don't delete — let SQS retry (visibility timeout will expire)
        console.error('Message processing failed (will retry):', err.message, '\nMessage:', msg.Body);
      }
    }));
  } catch (err) {
    console.error(`Error polling queue ${queueUrl}:`, err.message);
    // Back off briefly on errors to avoid tight error loops
    await sleep(5000);
  }
}

async function handleCleanMessage(msg) {
  // S3 sends an event envelope; extract the key
  const body = JSON.parse(msg.Body);

  // S3 event may be wrapped in an SNS envelope or sent directly
  const s3Event = body.Records ? body : JSON.parse(body.Message || 'null');
  if (!s3Event?.Records) {
    console.warn('Unrecognised clean queue message shape, skipping:', msg.Body);
    return;
  }

  for (const record of s3Event.Records) {
    const rawKey = record.s3.object.key;
    const cleanKey = decodeURIComponent(rawKey.replace(/\+/g, ' '));
    const fileId = cleanKey.split('/')[0];

    console.log(`Clean file: fileId=${fileId} key=${cleanKey}`);

    // Update status to 'processing'
    await updateStatus(fileId, 'processing', null);

    // Forward to Salesforce uploader queue
    await sqs.send(new SendMessageCommand({
      QueueUrl: SALESFORCE_QUEUE_URL,
      MessageBody: JSON.stringify({ fileId, cleanKey }),
    }));

    console.log(`Forwarded to Salesforce queue: fileId=${fileId}`);
  }
}

async function handleQuarantineMessage(msg) {
  const body = JSON.parse(msg.Body);
  const s3Event = body.Records ? body : JSON.parse(body.Message || 'null');
  if (!s3Event?.Records) {
    console.warn('Unrecognised quarantine queue message shape, skipping:', msg.Body);
    return;
  }

  for (const record of s3Event.Records) {
    const rawKey = record.s3.object.key;
    const quarantineKey = decodeURIComponent(rawKey.replace(/\+/g, ' '));
    const fileId = quarantineKey.split('/')[0];

    console.log(`Quarantined file: fileId=${fileId} key=${quarantineKey}`);
    await updateStatus(fileId, 'infected', null);
    console.log(`Marked as infected: fileId=${fileId}`);
  }
}

async function updateStatus(fileId, status, errorMessage) {
  const now = new Date().toISOString();
  await dynamo.send(new UpdateCommand({
    TableName: FILES_TABLE,
    Key: { fileId },
    UpdateExpression: 'SET #s = :status, updatedAt = :now, errorMessage = :errorMessage',
    ExpressionAttributeNames: { '#s': 'status' },
    ExpressionAttributeValues: {
      ':status': status,
      ':now': now,
      ':errorMessage': errorMessage,
    },
  }));
}

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

// Main loop: poll both queues concurrently
async function main() {
  console.log('Task Runner started');
  console.log('Clean queue:', CLEAN_QUEUE_URL);
  console.log('Quarantine queue:', QUARANTINE_QUEUE_URL);
  console.log('Salesforce queue:', SALESFORCE_QUEUE_URL);
  console.log('DynamoDB table:', FILES_TABLE);

  while (running) {
    await Promise.all([
      pollQueue(CLEAN_QUEUE_URL, handleCleanMessage),
      pollQueue(QUARANTINE_QUEUE_URL, handleQuarantineMessage),
    ]);
  }

  console.log('Task Runner stopped');
}

main().catch(err => {
  console.error('Fatal error:', err);
  process.exit(1);
});
