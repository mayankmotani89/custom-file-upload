/**
 * Lambda: File Router
 * Triggered by S3 ObjectCreated on the staging bucket.
 * Classifies the file by name and routes it to the appropriate destination:
 *   - filename contains "bad" (case-insensitive) → quarantine bucket
 *   - otherwise → clean bucket
 * Deletes the object from staging after routing.
 * Updates DynamoDB with the new status and final key.
 */

import { S3Client, CopyObjectCommand, DeleteObjectCommand } from '@aws-sdk/client-s3';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, UpdateCommand } from '@aws-sdk/lib-dynamodb';

const REGION = process.env.AWS_REGION;
const STAGING_BUCKET = process.env.STAGING_BUCKET;
const QUARANTINE_BUCKET = process.env.QUARANTINE_BUCKET;
const CLEAN_BUCKET = process.env.CLEAN_BUCKET;
const FILES_TABLE = process.env.FILES_TABLE;

const s3 = new S3Client({ region: REGION });
const dynamo = DynamoDBDocumentClient.from(new DynamoDBClient({ region: REGION }));

export const handler = async (event) => {
  const results = await Promise.allSettled(
    event.Records.map(record => processRecord(record))
  );

  // Log any failures but don't throw — allow partial success
  results.forEach((result, i) => {
    if (result.status === 'rejected') {
      console.error(`Record ${i} failed:`, result.reason);
    }
  });
};

async function processRecord(record) {
  const rawKey = record.s3.object.key;
  const stagingKey = decodeURIComponent(rawKey.replace(/\+/g, ' '));

  // Key format: {fileId}/{fileName}
  const slashIndex = stagingKey.indexOf('/');
  if (slashIndex === -1) {
    throw new Error(`Unexpected S3 key format (no slash): ${stagingKey}`);
  }

  const fileId = stagingKey.substring(0, slashIndex);
  const fileName = stagingKey.substring(slashIndex + 1);

  console.log(`Routing file: fileId=${fileId} fileName=${fileName}`);

  const isQuarantine = fileName.toLowerCase().includes('bad');
  const destinationBucket = isQuarantine ? QUARANTINE_BUCKET : CLEAN_BUCKET;
  const newStatus = isQuarantine ? 'quarantined' : 'uploaded';

  const copySource = encodeURIComponent(`${STAGING_BUCKET}/${stagingKey}`);

  try {
    // Copy to destination
    await s3.send(new CopyObjectCommand({
      CopySource: copySource,
      Bucket: destinationBucket,
      Key: stagingKey,
    }));

    console.log(`Copied to ${destinationBucket}/${stagingKey}`);

    // Delete from staging
    await s3.send(new DeleteObjectCommand({
      Bucket: STAGING_BUCKET,
      Key: stagingKey,
    }));

    console.log(`Deleted from staging: ${stagingKey}`);

    // Update DynamoDB
    await updateStatus(fileId, newStatus, stagingKey, null);
    console.log(`DynamoDB updated: fileId=${fileId} status=${newStatus}`);

  } catch (err) {
    console.error(`Error routing ${stagingKey}:`, err);
    await updateStatus(fileId, 'failed', null, err.message).catch(console.error);
    throw err;
  }
}

async function updateStatus(fileId, status, finalKey, errorMessage) {
  const now = new Date().toISOString();
  await dynamo.send(new UpdateCommand({
    TableName: FILES_TABLE,
    Key: { fileId },
    UpdateExpression: 'SET #s = :status, updatedAt = :now, finalKey = :finalKey, errorMessage = :errorMessage',
    ExpressionAttributeNames: { '#s': 'status' },
    ExpressionAttributeValues: {
      ':status': status,
      ':now': now,
      ':finalKey': finalKey,
      ':errorMessage': errorMessage,
    },
  }));
}
