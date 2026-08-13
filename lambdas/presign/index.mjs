/**
 * Lambda: Presign
 * POST /files — generates a pre-signed S3 upload URL and creates a DynamoDB record.
 *
 * Input body: { fileName: string, contentType: string, fileSize: number }
 * Returns:    { fileId: string, uploadUrl: string }
 */

import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3';
import { getSignedUrl } from '@aws-sdk/s3-request-presigner';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, PutCommand } from '@aws-sdk/lib-dynamodb';
import { randomUUID } from 'crypto';

const REGION = process.env.AWS_REGION;
const STAGING_BUCKET = process.env.STAGING_BUCKET;
const FILES_TABLE = process.env.FILES_TABLE;
const PRESIGN_UPLOAD_EXPIRY_SECONDS = parseInt(process.env.PRESIGN_UPLOAD_EXPIRY_SECONDS || '120', 10);

const s3 = new S3Client({ region: REGION });
const dynamo = DynamoDBDocumentClient.from(new DynamoDBClient({ region: REGION }));

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'Content-Type',
  'Access-Control-Allow-Methods': 'POST,OPTIONS',
};

export const handler = async (event) => {
  // Handle preflight
  if (event.httpMethod === 'OPTIONS') {
    return { statusCode: 200, headers: corsHeaders, body: '' };
  }

  let body;
  try {
    body = JSON.parse(event.body || '{}');
  } catch {
    return response(400, { error: 'Invalid JSON body' });
  }

  const { fileName, contentType, fileSize } = body;

  if (!fileName || typeof fileName !== 'string' || fileName.trim() === '') {
    return response(400, { error: 'fileName is required' });
  }
  if (!contentType || typeof contentType !== 'string') {
    return response(400, { error: 'contentType is required' });
  }
  if (fileSize === undefined || typeof fileSize !== 'number' || fileSize <= 0) {
    return response(400, { error: 'fileSize must be a positive number' });
  }

  // Sanitise fileName: strip path traversal, keep only the base name
  const safeName = fileName.replace(/[^a-zA-Z0-9._\- ]/g, '_').trim();
  const fileId = randomUUID();
  const stagingKey = `${fileId}/${safeName}`;
  const now = new Date().toISOString();

  // Generate pre-signed PUT URL (client uploads directly to S3 — no data through Lambda)
  const presignedUploadUrl = await getSignedUrl(
    s3,
    new PutObjectCommand({
      Bucket: STAGING_BUCKET,
      Key: stagingKey,
      ContentType: contentType,
    }),
    { expiresIn: PRESIGN_UPLOAD_EXPIRY_SECONDS }
  );

  // Create DynamoDB record
  await dynamo.send(new PutCommand({
    TableName: FILES_TABLE,
    Item: {
      fileId,
      fileName: safeName,
      contentType,
      fileSize,
      status: 'pending_upload',
      stagingKey,
      finalKey: null,
      presignedUploadUrl,
      createdAt: now,
      updatedAt: now,
      errorMessage: null,
    },
  }));

  return response(200, { fileId, uploadUrl: presignedUploadUrl });
};

function response(statusCode, body) {
  return {
    statusCode,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  };
}
