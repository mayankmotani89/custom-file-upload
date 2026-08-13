/**
 * Lambda: Status
 * GET /files/{fileId} — returns current file processing status for frontend polling.
 *
 * Returns: { fileId, fileName, status, createdAt, updatedAt, errorMessage, finalKey, downloadUrl? }
 *
 * downloadUrl is a pre-signed S3 GET URL (clean bucket) included whenever the file
 * has been routed to the clean bucket (status: uploaded, processing, or completed).
 * Expiry is controlled by PRESIGN_DOWNLOAD_EXPIRY_SECONDS (default: 120 seconds).
 *
 * Status values:
 *   pending_upload -> uploaded -> processing -> completed
 *                             -> quarantined -> infected
 *                  -> failed (error at any stage)
 */

import { S3Client, GetObjectCommand } from '@aws-sdk/client-s3';
import { getSignedUrl } from '@aws-sdk/s3-request-presigner';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, GetCommand } from '@aws-sdk/lib-dynamodb';

const REGION = process.env.AWS_REGION;
const FILES_TABLE = process.env.FILES_TABLE;
const CLEAN_BUCKET = process.env.CLEAN_BUCKET;
const PRESIGN_DOWNLOAD_EXPIRY_SECONDS = parseInt(process.env.PRESIGN_DOWNLOAD_EXPIRY_SECONDS || '120', 10);

const s3 = new S3Client({ region: REGION });
const dynamo = DynamoDBDocumentClient.from(new DynamoDBClient({ region: REGION }));

// Statuses where the file exists in the clean bucket and a download URL is meaningful
const CLEAN_BUCKET_STATUSES = new Set(['uploaded', 'processing', 'completed']);

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'Content-Type,x-api-key',
  'Access-Control-Allow-Methods': 'GET,OPTIONS',
};

export const handler = async (event) => {
  if (event.httpMethod === 'OPTIONS') {
    return { statusCode: 200, headers: corsHeaders, body: '' };
  }

  const fileId = event.pathParameters?.fileId;
  if (!fileId) {
    return response(400, { error: 'fileId path parameter is required' });
  }

  const result = await dynamo.send(new GetCommand({
    TableName: FILES_TABLE,
    Key: { fileId },
    ProjectionExpression: 'fileId, fileName, contentType, fileSize, #s, stagingKey, finalKey, createdAt, updatedAt, errorMessage',
    ExpressionAttributeNames: { '#s': 'status' },
  }));

  if (!result.Item) {
    return response(404, { error: 'File not found' });
  }

  const item = result.Item;

  // Generate a pre-signed GET URL when the file is in the clean bucket
  let downloadUrl = null;
  if (CLEAN_BUCKET_STATUSES.has(item.status) && item.finalKey) {
    downloadUrl = await getSignedUrl(
      s3,
      new GetObjectCommand({
        Bucket: CLEAN_BUCKET,
        Key: item.finalKey,
      }),
      { expiresIn: PRESIGN_DOWNLOAD_EXPIRY_SECONDS }
    );
  }

  return response(200, { ...item, downloadUrl });
};

function response(statusCode, body) {
  return {
    statusCode,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  };
}
