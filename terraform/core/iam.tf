locals {
  account   = data.aws_caller_identity.current.account_id
  partition = data.aws_partition.current.partition
}

# ── Instance side ──────────────────────────────────────────────────────────────
# Only what the SSM agent needs. No S3 access: modules arrive through presigned URLs.

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "instance" {
  name               = "${var.name_prefix}-instance"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "instance_ssm" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "instance" {
  name = "${var.name_prefix}-instance"
  role = aws_iam_role.instance.name
}

# ── Operator side ──────────────────────────────────────────────────────────────
# Whoever runs Ansible: a person's role, or a CI role.

data "aws_iam_policy_document" "operator" {
  statement {
    sid       = "StartSessionOnTaggedInstances"
    actions   = ["ssm:StartSession"]
    resources = ["arn:${local.partition}:ec2:*:${local.account}:instance/*"]

    condition {
      test     = "Null"
      variable = "ssm:resourceTag/${var.target_tag_key}"
      values   = ["false"]
    }
  }

  statement {
    sid       = "DefaultSessionDocument"
    actions   = ["ssm:StartSession"]
    resources = ["arn:${local.partition}:ssm:*:${local.account}:document/SSM-SessionManagerRunShell"]
  }

  statement {
    sid       = "Sessions"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession"]
    resources = ["arn:${local.partition}:ssm:*:${local.account}:session/*"]
  }

  statement {
    sid = "Discover"
    actions = [
      "ec2:DescribeInstances",
      "ec2:DescribeRegions",
      "ssm:DescribeInstanceInformation",
      "ssm:DescribeSessions",
      "ssm:GetConnectionStatus",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "TransferObjects"
    actions   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.transfer.arn}/*"]
  }

  statement {
    sid       = "TransferBucket"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.transfer.arn]
  }
}

resource "aws_iam_policy" "operator" {
  name        = "${var.name_prefix}-operator"
  description = "Run Ansible over SSM against instances tagged ${var.target_tag_key}"
  policy      = data.aws_iam_policy_document.operator.json
}

resource "aws_iam_role_policy_attachment" "operator" {
  for_each = toset(var.operator_role_names)

  role       = each.value
  policy_arn = aws_iam_policy.operator.arn
}
