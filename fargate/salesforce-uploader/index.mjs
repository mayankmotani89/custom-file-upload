/**
 * Fargate: Salesforce Uploader
 * Continuously polls the salesforce-queue.
 *
 * For each message { fileId, cleanKey }:
 *   1. Copy file from clean bucket → mock Salesforce bucket
 *   2. Update DynamoDB status: 'completed'
 *   3. Delete SQS message
 *
 * On failure: update DynamoDB status: 'failed'
 *
 * Runs as a long-lived ECS service. Auto-scales based on queue depth.
 */

import {
  SQSClient,
  ReceiveMessageCommand,
  DeleteMessageCommand,
} from '@aws-sdk/client-sqs';
import { S3Client, CopyObjectCommand } from '@aws-sdk/client-s3';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, UpdateCommand } from '@aws-sdk/lib-dynamodb';

const REGION = process.env.AWS_REGION || 'ap-southeast-2';
const SALESFORCE_QUEUE_URL = process.env.SALESFORCE_QUEUE_URL;
const CLEAN_BUCKET = process.env.CLEAN_BUCKET;
const SALESFORCE_BUCKET = process.env.SALESFORCE_BUCKET;
const FILES_TABLE = process.env.FILES_TABLE;

const sqs = new SQSClient({ region: REGION });
const s3 = new S3Client({ region: REGION });
const dynamo = DynamoDBDocumentClient.from(new DynamoDBClient({ region: REGION }));

let running = true;

process.on('SIGTERM', () => {
  console.log('SIGTERM received — stopping after current poll cycle');
  running = false;
});
process.on('SIGINT', () => {
  console.log('SIGINT received — stopping');
  running = false;
});

async function poll() {
  if (!running) return;
  try {
    const result = await sqs.send(new ReceiveMessageCommand({
      QueueUrl: SALESFORCE_QUEUE_URL,
      MaxNumberOfMessages: 10,
      WaitTimeSeconds: 20,
    }));

    if (!result.Messages || result.Messages.length === 0) return;

    await Promise.allSettled(result.Messages.map(async (msg) => {
      try {
        await processMessage(msg);
        await sqs.send(new DeleteMessageCommand({
          QueueUrl: SALESFORCE_QUEUE_URL,
          ReceiptHandle: msg.ReceiptHandle,
        }));
      } catch (err) {
        console.error('Message processing failed (will retry):', err.message, '\nMessage:', msg.Body);
      }
    }));
  } catch (err) {
    console.error('Error polling Salesforce queue:', err.message);
    await sleep(5000);
  }
}

async function processMessage(msg) {
  const { fileId, cleanKey } = JSON.parse(msg.Body);
  console.log(`Uploading to Salesforce: fileId=${fileId} key=${cleanKey}`);

  // Destination key in mock Salesforce bucket (preserve same path)
  const salesforceKey = `salesforce-uploads/${cleanKey}`;

  try {
    // Copy from clean bucket to mock Salesforce bucket
    await s3.send(new CopyObjectCommand({
      CopySource: encodeURIComponent(`${CLEAN_BUCKET}/${cleanKey}`),
      Bucket: SALESFORCE_BUCKET,
      Key: salesforceKey,
    }));

    console.log(`Copied to mock Salesforce: s3://${SALESFORCE_BUCKET}/${salesforceKey}`);

    // Mark as completed in DynamoDB
    await updateStatus(fileId, 'completed', null);
    console.log(`Marked as completed: fileId=${fileId}`);

  } catch (err) {
    console.error(`Failed to upload fileId=${fileId}:`, err.message);
    await updateStatus(fileId, 'failed', err.message).catch(console.error);
    throw err;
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

async function main() {
  console.log('Salesforce Uploader started');
  console.log('Salesforce queue:', SALESFORCE_QUEUE_URL);
  console.log('Clean bucket:', CLEAN_BUCKET);
  console.log('Salesforce bucket:', SALESFORCE_BUCKET);
  console.log('DynamoDB table:', FILES_TABLE);

  while (running) {
    await poll();
  }

  console.log('Salesforce Uploader stopped');
}

main().catch(err => {
  console.error('Fatal error:', err);
  process.exit(1);
});
