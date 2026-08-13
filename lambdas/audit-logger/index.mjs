/**
 * Lambda: Audit Logger
 * Triggered by DynamoDB Streams on the files table.
 * Writes an immutable JSON audit log to S3 for every INSERT and MODIFY event.
 *
 * Log key format: audit/{YYYY}/{MM}/{DD}/{fileId}-{timestamp}.json
 */

import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3';
import { unmarshall } from '@aws-sdk/util-dynamodb';

const REGION = process.env.AWS_REGION;
const AUDIT_BUCKET = process.env.AUDIT_BUCKET;

const s3 = new S3Client({ region: REGION });

export const handler = async (event) => {
  const results = await Promise.allSettled(
    event.Records
      .filter(r => r.eventName === 'INSERT' || r.eventName === 'MODIFY')
      .map(record => processRecord(record))
  );

  results.forEach((result, i) => {
    if (result.status === 'rejected') {
      console.error(`Audit record ${i} failed:`, result.reason);
    }
  });
};

async function processRecord(record) {
  const newImage = record.dynamodb.NewImage ? unmarshall(record.dynamodb.NewImage) : null;
  const oldImage = record.dynamodb.OldImage ? unmarshall(record.dynamodb.OldImage) : null;

  const fileId = newImage?.fileId || oldImage?.fileId || 'unknown';
  const oldStatus = oldImage?.status || null;
  const newStatus = newImage?.status || null;

  const timestamp = new Date().toISOString();
  const [datePart] = timestamp.split('T');
  const [year, month, day] = datePart.split('-');

  const auditRecord = {
    auditTimestamp: timestamp,
    eventName: record.eventName,
    eventSource: record.eventSource,
    awsRegion: record.awsRegion,
    fileId,
    statusTransition: { from: oldStatus, to: newStatus },
    newImage,
    oldImage,
  };

  const s3Key = `audit/${year}/${month}/${day}/${fileId}-${Date.now()}.json`;

  await s3.send(new PutObjectCommand({
    Bucket: AUDIT_BUCKET,
    Key: s3Key,
    Body: JSON.stringify(auditRecord, null, 2),
    ContentType: 'application/json',
  }));

  console.log(`Audit log written: s3://${AUDIT_BUCKET}/${s3Key} (${oldStatus} → ${newStatus})`);
}
