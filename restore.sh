#!/bin/bash
set -euo pipefail

# Restore script: downloads and decrypts backup from GCS
# Can optionally install prerequisites (homebrew, gcloud)

usage() {
  echo "Usage: $0 <bucket> <backup_name> <restore_dir>"
  echo "  Example: $0 gratefulbetabackups mac1 /Volumes/backups"
  echo ""
  echo "  bucket:      GCS bucket name (without gs:// prefix)"
  echo "  backup_name: Name of the backup (e.g., 'mac1' for mac1.tar)"
  echo "  restore_dir: Directory to restore the backup into"
  echo ""
  echo "Options:"
  echo "  --install-prereqs   Install Homebrew and gcloud CLI if missing"
  exit 1
}

INSTALL_PREREQS=false

# Parse arguments
POSITIONAL_ARGS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --install-prereqs)
      INSTALL_PREREQS=true
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      POSITIONAL_ARGS+=("$1")
      shift
      ;;
  esac
done

set -- "${POSITIONAL_ARGS[@]}"

if [ $# -ne 3 ]; then
  usage
fi

BUCKET="$1"
BACKUP_NAME="$2"
RESTORE_DIR="$3"

# ─────────────────────────────────────────────────────────────────────────────
# Install prerequisites if requested
# ─────────────────────────────────────────────────────────────────────────────
if [ "$INSTALL_PREREQS" = true ]; then
  echo "Installing prerequisites..."
  
  # Install Homebrew if not present
  if ! command -v brew &> /dev/null; then
    echo "Installing Homebrew..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    
    # Add homebrew to PATH for this session (Apple Silicon vs Intel)
    if [ -f "/opt/homebrew/bin/brew" ]; then
      eval "$(/opt/homebrew/bin/brew shellenv)"
    elif [ -f "/usr/local/bin/brew" ]; then
      eval "$(/usr/local/bin/brew shellenv)"
    fi
  else
    echo "Homebrew already installed."
  fi
  
  # Install gcloud CLI if not present
  if ! command -v gcloud &> /dev/null; then
    echo "Installing Google Cloud CLI..."
    brew install --cask google-cloud-sdk
    
    # Source gcloud for this session
    if [ -f "$(brew --prefix)/share/google-cloud-sdk/path.zsh.inc" ]; then
      source "$(brew --prefix)/share/google-cloud-sdk/path.zsh.inc"
    fi
  else
    echo "gcloud CLI already installed."
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# Verify required tools
# ─────────────────────────────────────────────────────────────────────────────
MISSING_TOOLS=()
for cmd in curl unzip gcloud gsutil openssl tar; do
  if ! command -v "$cmd" &> /dev/null; then
    MISSING_TOOLS+=("$cmd")
  fi
done

if [ ${#MISSING_TOOLS[@]} -ne 0 ]; then
  echo "ERROR: Required tools missing: ${MISSING_TOOLS[*]}" >&2
  echo "Run with --install-prereqs to install Homebrew and gcloud CLI." >&2
  exit 1
fi

# Verify restore directory exists
if [ ! -d "$RESTORE_DIR" ]; then
  echo "ERROR: Restore directory does not exist: $RESTORE_DIR" >&2
  exit 1
fi

# ─────────────────────────────────────────────────────────────────────────────
# Centralized password prompt
# ─────────────────────────────────────────────────────────────────────────────
echo "This passphrase is used for both the recovery key and backup decryption."
echo ""
read -s -p "Enter backup passphrase: " PASSPHRASE
echo

# ─────────────────────────────────────────────────────────────────────────────
# Download and extract recovery key
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Downloading recovery key from gs://${BUCKET}/..."

TEMP_DIR=$(mktemp -d)
RECOVERY_ZIP="${TEMP_DIR}/recovery-key.zip"
RECOVERY_KEY="${TEMP_DIR}/recovery-key.json"

cleanup() {
  if [ -d "$TEMP_DIR" ]; then
    rm -rf "$TEMP_DIR"
  fi
}
trap cleanup EXIT

curl -o "$RECOVERY_ZIP" "https://storage.googleapis.com/${BUCKET}/recovery-key.zip"

# Extract with password
echo "Extracting recovery key..."
unzip -P "$PASSPHRASE" -d "$TEMP_DIR" "$RECOVERY_ZIP"

if [ ! -f "$RECOVERY_KEY" ]; then
  echo "ERROR: recovery-key.json not found in zip file" >&2
  exit 1
fi

# ─────────────────────────────────────────────────────────────────────────────
# Authenticate with GCS
# ─────────────────────────────────────────────────────────────────────────────
echo "Authenticating with Google Cloud..."
gcloud auth activate-service-account --key-file="$RECOVERY_KEY"

# ─────────────────────────────────────────────────────────────────────────────
# Download encrypted backup
# ─────────────────────────────────────────────────────────────────────────────
BACKUP_TAR="${RESTORE_DIR}/${BACKUP_NAME}.tar"

echo ""
echo "Downloading encrypted backup from gs://${BUCKET}/${BACKUP_NAME}.tar..."
gsutil -m cp "gs://${BUCKET}/${BACKUP_NAME}.tar" "$BACKUP_TAR"

# ─────────────────────────────────────────────────────────────────────────────
# Decrypt and extract backup
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Decrypting and extracting backup to ${RESTORE_DIR}..."

# Use file descriptor to pass passphrase securely
exec 3<<<"$PASSPHRASE"
unset PASSPHRASE

# Decrypt and extract in one pipeline
# The tar archive contains the sparsebundle directory
openssl enc -d -aes-256-cbc -pbkdf2 -pass fd:3 -in "$BACKUP_TAR" \
  | tar -xvf - -C "$RESTORE_DIR"

exec 3<&-

# ─────────────────────────────────────────────────────────────────────────────
# Cleanup and summary
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Removing encrypted tarball (decrypted data now extracted)..."
rm -f "$BACKUP_TAR"

echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo "Restore complete!"
echo "  Restored to: ${RESTORE_DIR}/"
ls -la "$RESTORE_DIR"
echo "═══════════════════════════════════════════════════════════════════════════"
