# -----------------------------------------------------------------------------
# STACK CONFIGURATION - AWS GLOBAL RESOURCES (Japanese Theme: `kyoto`)
# -----------------------------------------------------------------------------
# Non-sensitive configuration file defining resources.
# -----------------------------------------------------------------------------

aws_region   = "ap-southeast-1" # Singapore Region
enable_debug = true

# Resource Definitions
# Defines the map of resources to be managed in this AWS account.
resources = {
  s3_buckets = {
    "backups" = {
      bucket_name                        = "hyperion-velero-backups"
      versioning                         = true
      force_destroy                      = false
      block_public_access                = true
      noncurrent_version_expiration_days = 14
    }
    "homelab" = {
      bucket_name                        = "atlas-homelab"
      versioning                         = true
      force_destroy                      = false
      block_public_access                = true
      noncurrent_version_expiration_days = 180
    }
    # Per-cluster object/asset backups for in-cluster apps (rclone crypt).
    # Apps get prefixes: apps/<app>/assets/...
    "app-backups" = {
      bucket_name                        = "hyperion-app-backups"
      versioning                         = true
      force_destroy                      = false
      block_public_access                = true
      noncurrent_version_expiration_days = 30
    }
  }

  # --- Managed IAM Groups ---
  iam_groups = {
    "backup-operators" = {
      group_name = "backup-operators"
    }
  }

  # --- Managed IAM Users ---
  iam_users = {
    "velero-backup" = {
      username = "sa-musashi"
      groups   = ["backup-operators"]
    }
  }

  # --- Managed Custom Policies ---
  iam_policies = {
    "velero-backup-policy" = {
      policy_name = "VeleroBackupPolicy"
      description = "Scoped S3 access for Velero backup/restore operations"
      policy_document = {
        Version = "2012-10-17"
        Statement = [
          {
            Effect = "Allow"
            Action = [
              "s3:GetObject",
              "s3:PutObject",
              "s3:DeleteObject",
              "s3:ListBucket",
              "s3:GetBucketLocation",
              "s3:ListMultipartUploadParts",
              "s3:AbortMultipartUpload",
              # Versioned-bucket access. All these buckets have versioning on,
              # so a read addressed by ?versionId= (e.g. rclone's post-upload
              # verify HEAD, or restoring a specific object version) needs the
              # *Version actions — plain s3:GetObject only covers the latest
              # version and returns 403 Forbidden otherwise.
              "s3:GetObjectVersion",
              "s3:DeleteObjectVersion",
              "s3:ListBucketVersions",
              # Required to thaw GLACIER / DEEP_ARCHIVE objects before download.
              # Without this, `rclone backend restore` and `aws s3api
              # restore-object` both fail with AccessDenied and a cold backup
              # cannot be recovered at all.
              "s3:RestoreObject",
              # Read-only visibility into bucket lifecycle/versioning config,
              # used by restore drills to confirm retention behaviour.
              "s3:GetBucketLifecycleConfiguration",
              "s3:GetBucketVersioning"
            ]
            Resource = [
              "arn:aws:s3:::hyperion-velero-backups",
              "arn:aws:s3:::hyperion-velero-backups/*",
              "arn:aws:s3:::hyperion-app-backups",
              "arn:aws:s3:::hyperion-app-backups/*",
              "arn:aws:s3:::atlas-homelab",
              "arn:aws:s3:::atlas-homelab/*"
            ]
          }
        ]
      }
    }
  }

  # --- Managed Group Policy Attachments ---
  iam_group_policy_attachments = {
    "velero-attachment" = {
      group      = "backup-operators"
      policy_key = "velero-backup-policy"
    }
  }
}
