/**
 * Frontend: Secure File Upload
 * Vanilla JS — no external dependencies.
 *
 * Flow:
 *  1. User selects/drops a file
 *  2. POST /files → get { fileId, uploadUrl }
 *  3. PUT uploadUrl → upload directly to S3 (XHR for progress tracking)
 *  4. Poll GET /files/{fileId} every 3 seconds → update status UI
 */

// Injected at deploy time by 03-deploy-frontend.ps1
const API_URL = '__API_URL__';
const API_KEY = '__API_KEY__';

const POLL_INTERVAL_MS = 3000;
const POLL_TIMEOUT_MS = 30 * 1000; // 30 seconds

// Terminal statuses — stop polling when reached
const TERMINAL_STATUSES = new Set(['completed', 'quarantined', 'infected', 'failed']);

// Status labels shown in the UI
const STATUS_LABELS = {
  pending_upload: 'Awaiting upload',
  uploaded:       'Received - routing file',
  quarantined:    'Quarantined (threat detected)',
  processing:     'Processing - sending to Salesforce',
  infected:       'Quarantined - virus/malware detected',
  completed:      'Delivered to Salesforce',
  failed:         'Processing failed',
};

// ============================================================
// State
// ============================================================
let selectedFile = null;
let currentFileId = null;
let pollTimer = null;
let pollDeadline = null;
const statusTimeline = [];

// ============================================================
// DOM refs
// ============================================================
const dropZone       = document.getElementById('dropZone');
const fileInput      = document.getElementById('fileInput');
const fileInfoEl     = document.getElementById('fileInfo');
const fileNameEl     = document.getElementById('fileName');
const fileSizeEl     = document.getElementById('fileSize');
const uploadBtn      = document.getElementById('uploadBtn');
const uploadSection  = document.getElementById('uploadSection');
const progressSection = document.getElementById('progressSection');
const progressFill   = document.getElementById('progressFill');
const progressPct    = document.getElementById('progressPct');
const statusSection  = document.getElementById('statusSection');
const statusFileNameEl = document.getElementById('statusFileName');
const statusFileIdEl   = document.getElementById('statusFileId');
const statusBadgeEl    = document.getElementById('statusBadge');
const statusUpdatedAtEl = document.getElementById('statusUpdatedAt');
const errorRowEl     = document.getElementById('errorRow');
const statusErrorEl  = document.getElementById('statusError');
const downloadRowEl  = document.getElementById('downloadRow');
const downloadLinkEl = document.getElementById('downloadLink');
const timelineEl     = document.getElementById('timeline');
const resetBtn       = document.getElementById('resetBtn');
const errorBanner    = document.getElementById('errorBanner');
const errorMessageEl = document.getElementById('errorMessage');

// ============================================================
// File selection
// ============================================================
fileInput.addEventListener('change', () => {
  if (fileInput.files[0]) handleFileSelected(fileInput.files[0]);
});

dropZone.addEventListener('click', () => fileInput.click());

dropZone.addEventListener('dragover', (e) => {
  e.preventDefault();
  dropZone.classList.add('drag-over');
});

dropZone.addEventListener('dragleave', () => dropZone.classList.remove('drag-over'));

dropZone.addEventListener('drop', (e) => {
  e.preventDefault();
  dropZone.classList.remove('drag-over');
  if (e.dataTransfer.files[0]) handleFileSelected(e.dataTransfer.files[0]);
});

function handleFileSelected(file) {
  selectedFile = file;
  fileNameEl.textContent = file.name;
  fileSizeEl.textContent = formatBytes(file.size);
  fileInfoEl.hidden = false;
  uploadBtn.disabled = false;
  hideError();
}

// ============================================================
// Upload
// ============================================================
uploadBtn.addEventListener('click', startUpload);

async function startUpload() {
  if (!selectedFile) return;
  hideError();
  uploadBtn.disabled = true;

  let fileId, uploadUrl;

  try {
    ({ fileId, uploadUrl } = await requestPresignedUrl(selectedFile));
  } catch (err) {
    showError(`Failed to initiate upload: ${err.message}`);
    uploadBtn.disabled = false;
    return;
  }

  currentFileId = fileId;
  statusTimeline.length = 0;
  addTimelineEntry('pending_upload', new Date().toISOString());

  uploadSection.hidden = true;
  progressSection.hidden = false;

  try {
    await uploadToS3(uploadUrl, selectedFile);
  } catch (err) {
    progressSection.hidden = true;
    uploadSection.hidden = false;
    uploadBtn.disabled = false;
    showError(`Upload failed: ${err.message}`);
    return;
  }

  progressSection.hidden = true;
  showStatusSection(fileId);
  startPolling(fileId);
}

async function requestPresignedUrl(file) {
  const res = await fetch(`${API_URL}/files`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'x-api-key': API_KEY },
    body: JSON.stringify({
      fileName: file.name,
      contentType: file.type || 'application/octet-stream',
      fileSize: file.size,
    }),
  });

  if (!res.ok) {
    const body = await res.json().catch(() => ({}));
    throw new Error(body.error || `HTTP ${res.status}`);
  }

  return res.json();
}

function uploadToS3(uploadUrl, file) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();

    xhr.upload.addEventListener('progress', (e) => {
      if (e.lengthComputable) {
        const pct = Math.round((e.loaded / e.total) * 100);
        progressFill.style.width = `${pct}%`;
        progressPct.textContent = `${pct}%`;
      }
    });

    xhr.addEventListener('load', () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        progressFill.style.width = '100%';
        progressPct.textContent = '100%';
        resolve();
      } else {
        reject(new Error(`S3 responded with HTTP ${xhr.status}`));
      }
    });

    xhr.addEventListener('error', () => reject(new Error('Network error during S3 upload')));
    xhr.addEventListener('abort', () => reject(new Error('Upload cancelled')));

    xhr.open('PUT', uploadUrl);
    xhr.setRequestHeader('Content-Type', file.type || 'application/octet-stream');
    xhr.send(file);
  });
}

// ============================================================
// Status polling
// ============================================================
function showStatusSection(fileId) {
  statusSection.hidden = false;
  statusFileIdEl.textContent = fileId;
  statusFileNameEl.textContent = selectedFile?.name || '-';
  updateBadge('polling');
}

function startPolling(fileId) {
  pollDeadline = Date.now() + POLL_TIMEOUT_MS;
  scheduleNextPoll(fileId);
}

function scheduleNextPoll(fileId) {
  pollTimer = setTimeout(() => poll(fileId), POLL_INTERVAL_MS);
}

async function poll(fileId) {
  if (Date.now() > pollDeadline) {
    updateBadge('failed');
    showError('Timed out waiting for file to finish processing.');
    return;
  }

  try {
    const res = await fetch(`${API_URL}/files/${fileId}`, {
      headers: { 'x-api-key': API_KEY },
    });
    if (!res.ok) {
      console.warn('Status poll returned', res.status);
      scheduleNextPoll(fileId);
      return;
    }

    const data = await res.json();
    updateStatusDisplay(data);

    if (TERMINAL_STATUSES.has(data.status)) {
      clearTimeout(pollTimer);
      return;
    }

    scheduleNextPoll(fileId);
  } catch (err) {
    console.error('Poll error:', err);
    scheduleNextPoll(fileId);
  }
}

function updateStatusDisplay(data) {
  const { status, updatedAt, errorMessage, downloadUrl } = data;

  updateBadge(status);
  statusUpdatedAtEl.textContent = updatedAt ? formatTimestamp(updatedAt) : '-';

  if (errorMessage) {
    errorRowEl.hidden = false;
    statusErrorEl.textContent = errorMessage;
  }

  // Show download link only after file has completed the full pipeline
  if (status === 'completed' && downloadUrl) {
    downloadLinkEl.href = downloadUrl;
    downloadRowEl.hidden = false;
  } else {
    downloadRowEl.hidden = true;
  }

  // Add to timeline if this is a new status
  const lastEntry = statusTimeline[statusTimeline.length - 1];
  if (!lastEntry || lastEntry.status !== status) {
    addTimelineEntry(status, updatedAt);
  }
}

function updateBadge(status) {
  const label = STATUS_LABELS[status] || status;
  statusBadgeEl.className = `status-badge ${status}`;

  if (status === 'polling' || (!TERMINAL_STATUSES.has(status) && status !== 'pending_upload')) {
    statusBadgeEl.innerHTML = `<span class="spinner"></span>${label}`;
  } else {
    statusBadgeEl.textContent = label;
  }
}

function addTimelineEntry(status, timestamp) {
  statusTimeline.push({ status, timestamp });
  const entry = document.createElement('div');
  const isError = status === 'infected' || status === 'failed';
  const isDone = status === 'completed';
  entry.className = `timeline-entry${isDone ? ' completed' : isError ? ' error' : ''}`;
  entry.innerHTML = `
    <span class="timeline-time">${timestamp ? formatTimestamp(timestamp) : 'now'}</span>
    <span>${STATUS_LABELS[status] || status}</span>
  `;
  timelineEl.appendChild(entry);
}

// ============================================================
// Reset
// ============================================================
resetBtn.addEventListener('click', () => {
  clearTimeout(pollTimer);
  selectedFile = null;
  currentFileId = null;
  statusTimeline.length = 0;

  // Reset form
  fileInput.value = '';
  fileInfoEl.hidden = true;
  uploadBtn.disabled = true;
  uploadSection.hidden = false;
  progressSection.hidden = true;
  statusSection.hidden = true;
  errorRowEl.hidden = true;
  downloadRowEl.hidden = true;
  downloadLinkEl.href = '#';
  progressFill.style.width = '0%';
  progressPct.textContent = '0%';
  timelineEl.innerHTML = '';
  hideError();
});

// ============================================================
// Error banner
// ============================================================
function showError(msg) {
  errorMessageEl.textContent = msg;
  errorBanner.hidden = false;
}

function hideError() {
  errorBanner.hidden = true;
  errorMessageEl.textContent = '';
}

// ============================================================
// Utilities
// ============================================================
function formatBytes(bytes) {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function formatTimestamp(iso) {
  try {
    return new Date(iso).toLocaleString(undefined, {
      month: 'short', day: 'numeric',
      hour: '2-digit', minute: '2-digit', second: '2-digit',
    });
  } catch {
    return iso;
  }
}
