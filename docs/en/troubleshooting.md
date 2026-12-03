# Troubleshooting

English | [한국어](../ko/troubleshooting.md)

## `A worker was found in a dead state` on macOS

The `aws_ssm` connection plugin uses boto3 inside forked workers. If the parent process already
touched the network stack (the EC2 dynamic inventory does), the child can segfault in
`_scproxy` / `getaddrinfo`.

Run everything through `./run.sh`. It refreshes the inventory cache in a separate process, so the
real run only reads the cache, and sets `NO_PROXY='*'` so Python skips the macOS proxy lookup.

## Every session fails with `unable to validate encryption on Amazon S3 bucket`

The account's Session Manager preferences send session logs to S3. The log is written by the
**instance** role, so every session fails until that role can write to the log bucket:

- `s3:PutObject` on `arn:aws:s3:::<log bucket>/*`
- `s3:GetEncryptionConfiguration` on `arn:aws:s3:::<log bucket>`
- KMS or CloudWatch Logs permissions too, if those are enabled

Check the preferences with:

```bash
aws ssm get-document --name SSM-SessionManagerRunShell --query Content --output text
```

Do not work around it with a session document that skips logging; that defeats the audit trail.

## The agent never shows up in `aws ssm describe-instance-information`

The instance cannot reach the SSM endpoints. A default VPC is not guaranteed to have an internet
gateway. The console output (`aws ec2 get-console-output --latest`) shows something like:

```text
SSM Agent unable to acquire credentials ... dial tcp ...:443: i/o timeout
```

Give the subnet a route out (internet gateway or NAT) or add VPC endpoints for `ssm`,
`ssmmessages` and `ec2messages`. This is why `terraform/lab` creates its own VPC.

## Hosts in one region fail, others work

The transfer bucket is in a different region from those hosts. Keep
`ansible_aws_ssm_s3_addressing_style: virtual` in `inventory/group_vars/all.yml`.

## Modules fail to download on the instance

The instance needs `curl` and a route to S3. It does not need S3 permissions; it only uses
presigned URLs.

## Two instances collapse into one host

`Name` tags are not unique. The inventory builds host names as `<Name>_<instance-id>` for this
reason.

## `wait_for_connection` passes right after a reboot, but nothing rebooted

The check ran before the instance went down. `tasks/reboot.yml` schedules the reboot a few seconds
out with `systemd-run`, so the triggering command returns cleanly, and then compares
`/proc/sys/kernel/random/boot_id` before and after.

## `timeout` or `kill` cannot stop `tcpdump` started over SSM on Ubuntu

The SSM agent on Ubuntu is a snap, and the commands it starts inherit its AppArmor confinement.
Programs with their own AppArmor profile (`tcpdump`) may not respond to `timeout` or `kill`.
Start them with `systemd-run` instead.

## Permission denied under `/root` or on service units

Sessions start as `ssm-user`. Keep `ansible_become: true`.

## The run used the wrong AWS account

No `AWS_PROFILE` was set, so the default profile was used. `run.sh` refuses to run without
credentials in the environment, and `check_aws.yml` compares the account with
`EXPECTED_AWS_ACCOUNT_ID` before any host is touched.

## Deprecation warning about the `tags` host variable

```text
[DEPRECATION WARNING]: The 'tags' host variable is deprecated. Use 'ec2_tags' instead.
```

The `amazon.aws` inventory plugin (11.2+) prints this on every run, whether or not you use `tags`.
This repo already groups by `ec2_tags`. It is safe to ignore.

## A config backup is loaded as config

`ansible.builtin.template` with `backup: true` writes `<file>.<pid>.<date>~` next to the target.
Programs that load every file in an include directory would read it. `config-deploy.yml` and
`docker-compose-deploy.yml` delete the backup as soon as the new file passes its checks, or after
restoring it.
