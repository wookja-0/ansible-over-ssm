# ansible-over-ssm

English | [한국어](README.ko.md)

Run Ansible against EC2 through AWS Systems Manager Session Manager instead of SSH.
No inbound port 22, no SSH keys to hand out or rotate, and every session shows up in CloudTrail.

This repo has the minimum AWS setup (Terraform), a tag-based dynamic inventory, a few
playbooks for day-to-day work, and the problems I hit running this setup in production.

## How it works

```mermaid
flowchart LR
  A["Laptop or CI<br/>ansible + boto3"] -- "1. upload module" --> S[("S3 transfer bucket")]
  A -- "2. StartSession" --> M["SSM"]
  E["EC2<br/>SSM agent"] -- "outbound 443" --> M
  E -- "3. curl presigned URL" --> S
```

1. For each task, the `amazon.aws.aws_ssm` connection plugin uploads the module to an S3 bucket.
2. It opens a Session Manager session to the instance. The SSM agent on the instance keeps an
   outbound connection to SSM, so the security group needs no inbound rules.
3. The instance downloads the module with a presigned URL, runs it, and sends the result back
   through the session.

Because the instance only uses presigned URLs, its IAM role needs no S3 permissions.

## What's in here

| Path | What |
|---|---|
| `terraform/core/` | Transfer bucket (files expire after 1 day), instance profile, operator IAM policy |
| `terraform/lab/` | Optional practice environment: its own VPC and two instances (Amazon Linux 2023, Ubuntu 24.04) running nginx, no inbound rules |
| `inventory/aws_ec2.yml` | Dynamic inventory. Instances with a `Role` tag become `role_<value>` groups, `Env` becomes `env_<value>` |
| `inventory/group_vars/all.yml` | SSM connection settings |
| `run.sh` | Wrapper that avoids a macOS worker crash (see [Gotchas](#gotchas)) |
| `playbooks/check_aws.yml` | Account guard imported by every playbook |
| `playbooks/facts.yml` | OS, kernel, uptime, memory, disk, pending reboot. Read-only |
| `playbooks/service-restart.yml` | Rolling restart of a systemd service with health checks |
| `playbooks/patch.yml` | OS updates one host at a time, reboot only when needed |
| `tasks/` | Shared health check and reboot steps |

## Prerequisites

Instances
- SSM agent installed and running. Amazon Linux 2023 and Ubuntu AMIs ship with it.
- Outbound HTTPS to the SSM endpoints, either through the internet or through VPC endpoints
  (`ssm`, `ssmmessages`, `ec2messages`).
- `curl` installed, for downloading modules.

Your machine
- Python with `ansible-core` 2.17+ and `boto3` (`pip install -r requirements.txt`)
- The `amazon.aws` collection 9.0+ (`ansible-galaxy collection install -r requirements.yml`)
- [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) for the AWS CLI
- Terraform 1.6+

## Quick start

1. Create the bucket and IAM resources.

   ```bash
   terraform -chdir=terraform/core init
   terraform -chdir=terraform/core apply
   terraform -chdir=terraform/core output
   ```

2. Prepare the instances. To try things out first, skip to [Lab](#lab).
   - Attach the `instance_profile_name` instance profile (or add `AmazonSSMManagedInstanceCore` to the role they already have).
   - Add a `Role` tag, for example `Role=web`. Instances without it are ignored.

3. Give yourself access. Attach `operator_policy_arn` to the role you use, or list the role in
   `operator_role_names` and apply again.

4. Set the environment.

   ```bash
   cp .envrc.example .envrc   # fill in the values from step 1
   source .envrc
   ```

5. Run something.

   ```bash
   ./run.sh ansible-inventory --graph
   ./run.sh ansible all -m ping
   ./run.sh ansible-playbook playbooks/facts.yml
   ```

## Playbooks

Commands that change something take an explicit `-e target=<group or host>`. Run them with
`--check --diff` first.

```bash
# Read-only summary
./run.sh ansible-playbook playbooks/facts.yml -e target=role_web

# Restart nginx one host at a time, check port 80 and /healthz after each
./run.sh ansible-playbook playbooks/service-restart.yml \
  -e target=role_web -e service=nginx -e health_port=80 -e health_url=http://127.0.0.1/healthz

# Security updates, reboot only where needed, then check nginx
./run.sh ansible-playbook playbooks/patch.yml -e target=env_dev --check
./run.sh ansible-playbook playbooks/patch.yml -e target=env_dev -e service=nginx -e health_port=80
```

## Safety defaults

- **Account guard.** Every playbook starts with `check_aws.yml`. If the credentials belong to an
  account other than `EXPECTED_AWS_ACCOUNT_ID`, it stops before touching any host. This matters
  when several profiles assume the same role name in different accounts.
- **Explicit target.** Playbooks that change something have no default target.
- **One host at a time.** `serial: 1` and `max_fail_percentage: 0`. The next host starts only after
  the previous one passes its health check, and the first failure stops the run.
- **Dry run.** `--check --diff` shows what would change. Health checks and reboots are skipped in
  check mode.

## Gotchas

| Symptom | Cause and fix |
|---|---|
| `A worker was found in a dead state` on macOS | boto3 in a forked worker segfaults after the parent already used the network (dynamic inventory). Use `./run.sh`, which refreshes the inventory cache in a separate process and sets `NO_PROXY='*'` |
| Hosts in one region fail, others work | The transfer bucket is in a different region. Keep `ansible_aws_ssm_s3_addressing_style: virtual` |
| Modules fail to download on the instance | `curl` is missing, or the instance has no route to S3. The instance role does not need S3 permissions |
| Two instances collapse into one host | Duplicate `Name` tags. The inventory uses `<Name>_<instance-id>` as the host name for this reason |
| `wait_for_connection` succeeds right after a reboot command, but nothing rebooted | The check ran before the instance went down. `tasks/reboot.yml` schedules the reboot with `systemd-run` and compares `boot_id` before and after |
| Every session fails with `unable to validate encryption on Amazon S3 bucket` | The account's Session Manager preferences log sessions to S3. The instance role writes the log, so it needs `s3:PutObject` on that bucket and `s3:GetEncryptionConfiguration` on the bucket itself (plus KMS or CloudWatch Logs permissions if those are enabled). Check with `aws ssm get-document --name SSM-SessionManagerRunShell` |
| The agent never shows up in `aws ssm describe-instance-information` | The instance has no route to the SSM endpoints. A default VPC is not guaranteed to have an internet gateway. The console output shows `SSM Agent unable to acquire credentials ... i/o timeout` |
| `timeout` or `kill` cannot stop `tcpdump` started over SSM on Ubuntu | The SSM agent on Ubuntu is a snap, and commands inherit its AppArmor confinement. Start such programs with `systemd-run` instead |
| Permission denied on files under `/root` or service units | Sessions start as `ssm-user`. Keep `ansible_become: true` |
| The run uses the wrong AWS account | No `AWS_PROFILE` set, so the default profile was used. `run.sh` refuses to run without credentials in the environment, and `check_aws.yml` checks the account |

## Lab

`terraform/lab/` creates a small VPC with an internet gateway and two `t3.micro` instances
tagged `Role=web`, `Env=lab`. The security group has no inbound rules. It costs about $0.5 a day.

```bash
terraform -chdir=terraform/lab apply -var instance_profile_name=ansible-ssm-instance
./run.sh ansible role_web -m ping
./run.sh ansible-playbook playbooks/service-restart.yml \
  -e target=role_web -e service=nginx -e health_port=80 -e health_url=http://127.0.0.1/
```

Destroy the lab first, then core:

```bash
terraform -chdir=terraform/lab destroy -var instance_profile_name=ansible-ssm-instance
terraform -chdir=terraform/core destroy
```

## Tested with

ansible-core 2.21, amazon.aws 11.4, boto3 1.43, session-manager-plugin 1.2.835, SSM agent 3.3,
on Amazon Linux 2023 and Ubuntu 24.04 (`t3.micro`).

## Cost

The bucket holds files for a day at most, so it costs close to nothing. Session Manager itself is
free for EC2. VPC endpoints, if you use them instead of internet access, are billed per hour per AZ.
