# modules/assets/main.tf — CONTAINS BUGS. Fix before extending.
resource "aws_s3_bucket" "assets" {
  bucket = var.bucket_name
  acl    = "public-read"
}

resource "aws_iam_role" "assets_reader" {
  name               = "${var.env}-assets-reader"
  assume_role_policy = data.aws_iam_policy_document.irsa.json
}

resource "aws_iam_role_policy" "assets_read" {
  role   = aws_iam_role.reader.id
  policy = jsonencode({
    Version   = "2012-10-17",
    Statement = [{ Effect = "Allow", Action = "s3:*", Resource = "*" }]
  })
}

variable "bucket_name" { type = string }
variable "env" { type = string }
