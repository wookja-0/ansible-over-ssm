variable "region" {
  description = "Region for the transfer bucket. Instances can be in any region."
  type        = string
  default     = "ap-northeast-2"
}

variable "name_prefix" {
  description = "Prefix for the bucket, IAM policy, role and instance profile."
  type        = string
  default     = "ansible-ssm"
}

variable "target_tag_key" {
  description = "Operators can only start sessions on instances that have this tag. Keep it in sync with the inventory filter."
  type        = string
  default     = "Role"
}

variable "operator_role_names" {
  description = "Existing IAM roles that run Ansible. The operator policy is attached to each. Leave empty to attach it yourself."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    Project = "ansible-over-ssm"
  }
}
