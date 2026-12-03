output "account_id" {
  description = "EXPECTED_AWS_ACCOUNT_ID"
  value       = local.account
}

output "bucket_name" {
  description = "ANSIBLE_SSM_BUCKET"
  value       = aws_s3_bucket.transfer.bucket
}

output "instance_profile_name" {
  description = "Attach to instances you want to manage"
  value       = aws_iam_instance_profile.instance.name
}

output "operator_policy_arn" {
  description = "Attach to the role that runs Ansible"
  value       = aws_iam_policy.operator.arn
}
