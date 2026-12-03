# ansible-over-ssm

English | [한국어](README.ko.md)

Run Ansible against EC2 through AWS Systems Manager Session Manager instead of SSH.
This repo has the AWS setup (Terraform), a tag-based inventory, playbooks for everyday work
(patching, restarts, config and Docker deploys, cleanup, log collection), and the problems I ran
into along the way.

## Why SSM

| | SSH | SSM (this repo) |
|---|---|---|
| Inbound ports | 22 open to wherever you run from | None. The agent connects out |
| Credentials | SSH keys to distribute and rotate | Your AWS identity (IAM, SSO, MFA) |
| Who can reach which host | Key distribution, bastion rules | IAM policy, scoped by instance tag |
| Audit | Whatever you log yourself | CloudTrail for every session, optional session logs |
| Private subnets | Bastion or VPN | Works as long as the instance reaches the SSM endpoints |

## How it works

```mermaid
flowchart LR
  A["Laptop or CI<br/>ansible + boto3"] -- "1. upload module" --> S[("S3 transfer bucket")]
  A -- "2. StartSession" --> M["SSM"]
  E["EC2<br/>SSM agent"] -- "outbound 443" --> M
  E -- "3. curl presigned URL" --> S
```

1. For each task, the `amazon.aws.aws_ssm` connection plugin uploads the module to an S3 bucket.
2. It opens a Session Manager session to the instance. The agent on the instance keeps an outbound
   connection to SSM, so the security group needs no inbound rules.
3. The instance downloads the module with a presigned URL, runs it, and the result comes back
   through the session. The instance role needs no S3 permissions.

## Try it in about 10 minutes

You need an AWS account you can experiment in, Terraform 1.6+, Python with `ansible-core` 2.17+,
and the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html).

```bash
pip install -r requirements.txt
ansible-galaxy collection install -r requirements.yml

export AWS_PROFILE=<your profile> AWS_REGION=ap-northeast-2

# Bucket and IAM, then two lab instances (own VPC, nginx, no inbound rules, about $0.5/day)
terraform -chdir=terraform/core init && terraform -chdir=terraform/core apply
terraform -chdir=terraform/lab init && terraform -chdir=terraform/lab apply -var instance_profile_name=ansible-ssm-instance

# Values from `terraform -chdir=terraform/core output`
export ANSIBLE_SSM_BUCKET=ansible-ssm-transfer-<account id>
export EXPECTED_AWS_ACCOUNT_ID=<account id>

./run.sh ansible role_web -m ping
./run.sh ansible-playbook playbooks/facts.yml -e target=role_web
```

When you are done, destroy the lab first, then core:

```bash
terraform -chdir=terraform/lab destroy -var instance_profile_name=ansible-ssm-instance
terraform -chdir=terraform/core destroy
```

> The inventory picks up every running instance with a `Role` tag in the configured region.
> If your account already has such instances, run `./run.sh ansible-inventory --graph` first and
> always pass an explicit `-e target=`.

## Use it on your own instances

1. Apply `terraform/core`. If the account logs Session Manager sessions to S3, see
   [Troubleshooting](docs/en/troubleshooting.md#every-session-fails-with-unable-to-validate-encryption-on-amazon-s3-bucket).
2. Attach the `ansible-ssm-instance` profile to the instances, or add `AmazonSSMManagedInstanceCore`
   to the role they already have.
3. Tag them, for example `Role=web` and `Env=prod`. They show up as groups `role_web` and `env_prod`.
4. Attach the `ansible-ssm-operator` policy to the role you run Ansible with, or list that role in
   `operator_role_names` and apply again. It can only open sessions on instances with a `Role` tag.
5. Copy `.envrc.example` to `.envrc`, fill it in, and load it.

## Playbooks

| Playbook | What it does | Changes hosts |
|---|---|---|
| `facts.yml` | OS, kernel, uptime, memory, disk, pending reboot | No |
| `service-restart.yml` | Rolling restart of a systemd unit with health checks | Yes |
| `patch.yml` | OS updates, reboot only where needed | Yes |
| `config-deploy.yml` | Deploy a config file, validate, reload. Restores the old file if validation fails | Yes |
| `docker-install.yml` | Docker Engine and the compose v2 plugin | Yes |
| `docker-compose-deploy.yml` | Deploy or update a compose app. Rolls back if pull, start or health check fails | Yes |
| `disk-cleanup.yml` | Journal, package cache, optionally unused Docker data | Yes |
| `collect-logs.yml` | Journal and log files from hosts into `collected/` | No |

Every playbook takes `-e target=<group or host>` and documents its variables at the top of the
file. Playbooks that change hosts run one host at a time; try them with `--check --diff` first.
Outputs below come from the lab and are trimmed; host names are shortened.

### facts.yml

```bash
./run.sh ansible-playbook playbooks/facts.yml -e target=role_web
```

```text
ok: [lab-al2023] =>
    msg: 'Amazon 2023 | kernel 6.18.62-127.181.amzn2023.x86_64 | up 0.0d | mem free 695/913 MB | / 21% used | reboot pending: no'
ok: [lab-ubuntu] =>
    msg: 'Ubuntu 24.04 | kernel 7.0.0-1018-aws | up 0.0d | mem free 628/909 MB | / 33% used | reboot pending: no'
```

### service-restart.yml

```bash
./run.sh ansible-playbook playbooks/service-restart.yml -e target=role_web \
  -e service=nginx -e health_port=80 -e health_url=http://127.0.0.1/
```

```text
PLAY [Rolling restart] ****************************************************
TASK [Restart nginx] ******************************************************
changed: [lab-al2023]
TASK [Unit is active] *****************************************************
ok: [lab-al2023]
TASK [Local port is listening] ********************************************
ok: [lab-al2023]
TASK [Health URL returns 200] *********************************************
ok: [lab-al2023]

PLAY [Rolling restart] ****************************************************   <- next host starts here
...
PLAY RECAP ****************************************************************
lab-al2023 : ok=8  changed=1  unreachable=0  failed=0  skipped=0
lab-ubuntu : ok=8  changed=1  unreachable=0  failed=0  skipped=0
```

### patch.yml

```bash
./run.sh ansible-playbook playbooks/patch.yml -e target=role_web -e service=nginx -e health_port=80
```

```text
TASK [Security updates (apt, unattended-upgrade)] *************************
changed: [lab-ubuntu]
TASK [Schedule reboot in 5 seconds] ***************************************
changed: [lab-ubuntu]
TASK [Wait for the SSM agent to come back] ********************************
ok: [lab-ubuntu]
TASK [Host rebooted] ******************************************************
ok: [lab-ubuntu]
TASK [Kernel after] *******************************************************
ok: [lab-ubuntu] =>
    msg: 7.0.0-1018-aws
```

Hosts with nothing to do (or no reboot needed) skip the reboot steps. `-e allow_reboot=false`
only reports which hosts need one; `-e security_only=false` applies all updates.

### config-deploy.yml

```bash
./run.sh ansible-playbook playbooks/config-deploy.yml -e target=role_web \
  -e src=files/nginx/healthz.conf -e dest=/etc/nginx/conf.d/healthz.conf \
  -e "check_cmd='nginx -t'" -e service=nginx -e health_url=http://127.0.0.1:8081/healthz --check --diff
```

```text
TASK [Write file] *********************************************************
--- before
+++ after: files/nginx/healthz.conf
+server {
+    listen 127.0.0.1:8081;
...
changed: [lab-al2023]
```

Run it again without `--check` to apply. If `check_cmd` fails, the previous file is put back,
the service is not reloaded and the run stops:

```text
TASK [Check the full config] **********************************************
fatal: [lab-al2023]: FAILED! => ...
TASK [Put the previous file back] *****************************************
changed: [lab-al2023]
TASK [Stop here] **********************************************************
fatal: [lab-al2023]: FAILED! =>
    msg: Deploying /etc/nginx/conf.d/healthz.conf failed. The previous state was restored and the service was not reloaded.
NO MORE HOSTS LEFT ********************************************************
```

### docker-install.yml

```bash
./run.sh ansible-playbook playbooks/docker-install.yml -e target=role_web
```

```text
ok: [lab-al2023] =>
    msg: compose 5.8.1
ok: [lab-ubuntu] =>
    msg: compose 2.40.3+ds1-0ubuntu1~24.04.1
```

Amazon Linux gets the compose plugin from GitHub releases (checksum verified). Ubuntu uses the
distro package, so the versions differ.

### docker-compose-deploy.yml

```bash
./run.sh ansible-playbook playbooks/docker-compose-deploy.yml -e target=role_web \
  -e project=whoami -e src=files/compose/whoami/compose.yaml -e image_tag=v1.12 \
  -e health_url=http://127.0.0.1:8080/
```

```text
TASK [Write compose file] *************************************************
changed: [lab-al2023]
TASK [Pull images] ********************************************************
ok: [lab-al2023]
TASK [Start or update containers] *****************************************
changed: [lab-al2023]
TASK [Health URL returns 200] *********************************************
ok: [lab-al2023]
TASK [Running containers] *************************************************
ok: [lab-al2023] =>
    msg:
    - whoami traefik/whoami:v1.12 Up 3 seconds
```

If the image cannot be pulled, or the new version fails its health check, the previous compose
file is restored, the previous version is started again, and the run stops before the next host.

### disk-cleanup.yml

```bash
./run.sh ansible-playbook playbooks/disk-cleanup.yml -e target=role_web -e docker_prune=true
```

```text
ok: [lab-al2023] =>
    msg:
    - 'before: 8.0G  1.7G  6.3G  21%'
    - 'after:  8.0G  1.5G  6.5G  19%'
    - 'journal: Vacuuming done, freed 0B of archived journals from /var/log/journal/...'
```

### collect-logs.yml

```bash
./run.sh ansible-playbook playbooks/collect-logs.yml -e target=role_web \
  -e '{"units": ["nginx"], "paths": ["/var/log/nginx/*.log"]}' -e "since='2 hours ago'"
```

```text
$ ls collected/
lab-al2023-20261203T092242Z.tar.gz
lab-ubuntu-20261203T092242Z.tar.gz

$ tar -tzf collected/lab-al2023-20261203T092242Z.tar.gz
./journal-nginx.log
./var/log/nginx/access.log
./var/log/nginx/error.log
```

## Safety defaults

- **Account guard.** Every playbook starts with `check_aws.yml`. If the credentials belong to an
  account other than `EXPECTED_AWS_ACCOUNT_ID`, it stops before any host is touched.
- **Explicit target.** Playbooks that change hosts have no default target.
- **One host at a time.** `serial: 1` and `max_fail_percentage: 0`. The next host starts only after
  the previous one passes its checks, and the first failure stops the run. `-e batch=N` widens it.
- **Dry run.** `--check --diff` shows what would change. Health checks and reboots are skipped in
  check mode.
- **Restore on failure.** `config-deploy` and `docker-compose-deploy` put the previous state back
  when validation, the pull, the start or a health check fails.

## Limitations

- Slower than SSH: every task goes through S3 and a session. In the lab, `facts.yml` on two hosts
  takes about 11 seconds and a rolling restart of two hosts about 40.
- Linux only here. The connection plugin supports Windows, but these playbooks do not.
- No `synchronize`/rsync, which needs SSH. Large files travel through S3.
- The `amazon.aws` inventory prints a deprecation warning about the `tags` host variable on every
  run. It comes from the plugin; this repo already uses `ec2_tags`.

## Troubleshooting

See [docs/en/troubleshooting.md](docs/en/troubleshooting.md): the macOS worker crash, sessions
failing because of session logging, agents that never register, reboot checks that pass too early,
and more.

## Layout

```text
terraform/core/     transfer bucket, instance profile, operator policy
terraform/lab/      optional practice VPC and two instances
inventory/          aws_ec2 dynamic inventory and SSM connection settings
playbooks/          the playbooks above, plus check_aws.yml
tasks/              shared health check and reboot steps
files/              example nginx config and compose file
run.sh              wrapper that avoids the macOS worker crash
```

## Tested with

ansible-core 2.21, amazon.aws 11.4, boto3 1.43, session-manager-plugin 1.2.835, SSM agent 3.3,
Docker compose 5.8 / 2.40, on Amazon Linux 2023 and Ubuntu 24.04 (`t3.micro`).

## Cost

The transfer bucket keeps files for a day at most, so it costs close to nothing. Session Manager is
free for EC2. VPC endpoints, if you use them instead of internet access, are billed per hour per AZ.

## License

[MIT](LICENSE)
