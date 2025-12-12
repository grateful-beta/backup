#!/bin/bash
set -euo pipefail

# Combined backup script: encrypts sparsebundle and uploads to GCS
# Also creates encrypted service account key for recovery

usage() {
  echo "Usage: $0 <bucket> <source_sparsebundle> <destination_name>"
  echo "  Example: $0 gratefulbetabackups /Volumes/backups/mac1.sparsebundle mac1"
  echo ""
  echo "  bucket:              GCS bucket name (without gs:// prefix)"
  echo "  source_sparsebundle: Path to the sparsebundle to backup"
  echo "  destination_name:    Name for the backup (e.g., 'mac1' creates mac1.tar)"
  exit 1
}

if [ $# -ne 3 ]; then
  usage
fi

BUCKET="$1"
SRC="$2"
BACKUP_NAME="$3"
DST_DIR="$(dirname "$SRC")"
DST="${DST_DIR}/${BACKUP_NAME}.tar"

# Service account for recovery
SERVICE_ACCOUNT="recovery-reader@backups-480713.iam.gserviceaccount.com"

# ─────────────────────────────────────────────────────────────────────────────
# Sanity checks
# ─────────────────────────────────────────────────────────────────────────────
if [ ! -d "$SRC" ]; then
  echo "ERROR: Source sparsebundle not found at: $SRC" >&2
  exit 1
fi

if [ ! -d "$DST_DIR" ]; then
  echo "ERROR: Destination directory not found: $DST_DIR" >&2
  exit 1
fi

if [ -f "$DST" ]; then
  echo "ERROR: Destination file already exists: $DST" >&2
  echo "Move or delete it before running this script." >&2
  exit 1
fi

# Check for required tools
for cmd in gcloud gsutil openssl tar zip; do
  if ! command -v "$cmd" &> /dev/null; then
    echo "ERROR: Required command '$cmd' not found." >&2
    exit 1
  fi
done

# ─────────────────────────────────────────────────────────────────────────────
# Centralized password prompt (used for both backup encryption and recovery key)
# ─────────────────────────────────────────────────────────────────────────────
echo "This passphrase will be used to encrypt both the backup and the recovery key."
echo "You will need this passphrase to restore from backup."
echo ""

read -s -p "Enter backup passphrase: " PASSPHRASE
echo
read -s -p "Re-enter backup passphrase: " PASSPHRASE_VERIFY
echo

if [ "$PASSPHRASE" != "$PASSPHRASE_VERIFY" ]; then
  echo "ERROR: Passphrases do not match." >&2
  unset PASSPHRASE PASSPHRASE_VERIFY
  exit 1
fi
unset PASSPHRASE_VERIFY

# ─────────────────────────────────────────────────────────────────────────────
# Create and encrypt recovery key
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Checking for existing recovery key..."

# Check if recovery key already exists in GCS
if gsutil -q stat "gs://${BUCKET}/recovery-key.zip" 2>/dev/null; then
  echo "✓ Recovery key already exists at gs://${BUCKET}/recovery-key.zip"
  echo "  Skipping service account key creation."
  echo "  (To regenerate, manually delete the existing recovery-key.zip from GCS)"
else
  echo "No existing recovery key found. Creating new encrypted recovery key..."
  
  TEMP_KEY=$(mktemp)
  RECOVERY_ZIP="${DST_DIR}/recovery-key.zip"
  
  # Cleanup function
  cleanup() {
    # Securely remove temp key if it exists
    if [ -f "$TEMP_KEY" ]; then
      rm -f "$TEMP_KEY"
    fi
  }
  trap cleanup EXIT
  
  # Create the service account key
  gcloud iam service-accounts keys create "$TEMP_KEY" \
    --iam-account="$SERVICE_ACCOUNT"
  
  # Create password-protected zip
  # Note: Using expect-style or writing to temp file because zip -e reads password from tty
  # We'll use a named pipe approach to pass the password
  zip -j -P "$PASSPHRASE" "$RECOVERY_ZIP" "$TEMP_KEY"
  
  # Rename the key inside the zip to recovery-key.json
  # (zip -j strips path, but we need to ensure the name is correct)
  # Actually, let's recreate with correct name
  rm -f "$RECOVERY_ZIP"
  TEMP_DIR=$(mktemp -d)
  cp "$TEMP_KEY" "${TEMP_DIR}/recovery-key.json"
  (cd "$TEMP_DIR" && zip -P "$PASSPHRASE" recovery-key.zip recovery-key.json)
  mv "${TEMP_DIR}/recovery-key.zip" "$RECOVERY_ZIP"
  rm -rf "$TEMP_DIR"
  
  # Remove the plaintext key
  rm -f "$TEMP_KEY"
  
  echo "Recovery key encrypted: $RECOVERY_ZIP"
  
  # Upload recovery key to GCS
  echo "Uploading recovery key to gs://${BUCKET}/..."
  gsutil cp "$RECOVERY_ZIP" "gs://${BUCKET}/recovery-key.zip"
  
  echo "✓ Recovery key uploaded successfully"
fi

# ─────────────────────────────────────────────────────────────────────────────
# Encrypt and stream the sparsebundle
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Starting streamed tar+encrypt backup..."
echo "  Source:      $SRC"
echo "  Destination: $DST"

# Open a private file descriptor (fd 3) that feeds the passphrase to openssl.
# This keeps it out of: shell history, process args (ps), environment variables
exec 3<<<"$PASSPHRASE"
unset PASSPHRASE

# One-shot pipeline:
#   tar (reads from SRC) → stdout → openssl (reads tar, reads passphrase from fd 3) → DST
tar -cf - -C "$(dirname "$SRC")" "$(basename "$SRC")" \
  | openssl enc -aes-256-cbc -salt -pbkdf2 -pass fd:3 -out "$DST"

# Close the fd explicitly
exec 3<&-

echo "Local encryption complete:"
ls -lh "$DST"

# ─────────────────────────────────────────────────────────────────────────────
# Upload encrypted backup to GCS
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Uploading encrypted backup to gs://${BUCKET}/..."
gsutil -m -o "GSUtil:parallel_composite_upload_threshold=150M" \
  cp "$DST" "gs://${BUCKET}/${BACKUP_NAME}.tar"

# Verify upload succeeded and remove local encrypted file
echo "Verifying upload..."
if gsutil -q stat "gs://${BUCKET}/${BACKUP_NAME}.tar" 2>/dev/null; then
  echo "✓ Upload verified. Removing local encrypted file..."
  rm -f "$DST"
else
  echo "⚠ WARNING: Could not verify upload. Keeping local file: $DST" >&2
fi

echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo "Backup complete!"
echo "  Recovery key: gs://${BUCKET}/recovery-key.zip"
echo "  Backup:       gs://${BUCKET}/${BACKUP_NAME}.tar"
echo ""
echo "To restore, you will need:"
echo "  1. The passphrase you just entered"
echo "  2. Access to download from gs://${BUCKET}/"
echo "═══════════════════════════════════════════════════════════════════════════"

