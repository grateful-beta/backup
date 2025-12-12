# Encrypted Cloud Backup

Backup and restore encrypted sparsebundles to/from Google Cloud Storage.

## Prerequisites (One-time setup)

1. Create GCP project
2. Create a GCS bucket:
   - Disable public access prevention
   - Use fine-grained access control
3. Create a service account with Storage Object Viewer role for the bucket
   - Name: `recovery-reader@<project>.iam.gserviceaccount.com`
4. Set public read ACL on `recovery-key.zip` after uploading (so restore can download without auth)

## Backup

```bash
./backup.sh <bucket> <source_sparsebundle> <backup_name>
```

This will:
1. Prompt for a passphrase (used for both the recovery key and backup encryption)
2. Create a service account key and encrypt it into `recovery-key.zip`
3. Upload the encrypted recovery key to GCS
4. Tar and encrypt the sparsebundle with AES-256-CBC
5. Upload the encrypted backup to GCS

## Restore

```bash
./restore.sh <bucket> <backup_name> <restore_dir>
```

This will:
1. (Optionally) Install Homebrew and gcloud CLI
2. Download and decrypt the recovery key
3. Authenticate with GCS using the service account
4. Download the encrypted backup
5. Decrypt and extract the sparsebundle

## Important Notes

- **Same passphrase** is used for both the recovery key zip and the backup encryption
- **Recovery key must be publicly readable** in GCS so restore can download it without authentication
- The encrypted backup itself should NOT be public (accessed via service account after auth)
- Keep your passphrase safe - it's required for recovery!
