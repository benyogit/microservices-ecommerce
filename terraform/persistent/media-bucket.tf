# Where catalogue-service's product images actually live (see
# services/catalogue-service/infra/storage/s3-media-storage.ts) — not
# to be confused with the Terraform state bucket in main.tf. Lives in
# persistent/ for the same reason the state bucket and ECR repos do:
# product images must survive every nightly/idle destroy of
# ephemeral/'s EKS cluster, which has nothing to do with this bucket's
# lifecycle at all.
resource "aws_s3_bucket" "catalogue_media" {
  bucket = "${var.project_name}-catalogue-media"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "catalogue_media" {
  bucket = aws_s3_bucket.catalogue_media.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Deliberately NOT locked down like the state bucket: S3MediaStorage's
# getPublicUrl() builds a direct, unsigned URL to each object — product
# images are meant to be publicly viewable without a signed GET, so
# public *read* is intentional here. Uploads are the one thing that
# stays locked down — they only ever happen via a presigned PUT URL
# (getUploadUrl()), so nothing here lets an anonymous caller write to
# or list the bucket, only read an object whose exact key it already
# has.
resource "aws_s3_bucket_public_access_block" "catalogue_media" {
  bucket = aws_s3_bucket.catalogue_media.id

  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = false
  restrict_public_buckets = false
}

data "aws_iam_policy_document" "catalogue_media_public_read" {
  statement {
    sid       = "PublicReadGetObject"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.catalogue_media.arn}/*"]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
  }
}

resource "aws_s3_bucket_policy" "catalogue_media_public_read" {
  bucket = aws_s3_bucket.catalogue_media.id
  policy = data.aws_iam_policy_document.catalogue_media_public_read.json
  # The bucket policy can't actually grant public access while the
  # public access block is still set to block policy-granted access —
  # this ordering is what makes `block_public_policy = false` above
  # take effect before this policy is attached.
  depends_on = [aws_s3_bucket_public_access_block.catalogue_media]
}

# A presigned PUT URL (getUploadUrl()) is issued server-side but
# executed directly by whatever requested it — a browser-based CMS
# needs CORS for that PUT to actually complete. Allowed methods are
# deliberately just PUT/GET: nothing browses, lists, or deletes from
# this bucket client-side.
resource "aws_s3_bucket_cors_configuration" "catalogue_media" {
  bucket = aws_s3_bucket.catalogue_media.id

  cors_rule {
    allowed_methods = ["PUT", "GET"]
    # Tighten to the CMS's real origin before this is anything but a
    # demo — there's no CMS built yet to know that origin.
    allowed_origins = ["*"]
    allowed_headers = ["*"]
    max_age_seconds = 3000
  }
}
