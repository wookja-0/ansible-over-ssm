# ansible-over-ssm

[English](README.md) | 한국어

SSH 대신 AWS Systems Manager Session Manager 로 EC2 에 Ansible 을 실행합니다.
AWS 구성(Terraform), 태그 기반 인벤토리, 평소 운영에 쓰는 플레이북(패치, 재시작, 설정·Docker 배포,
정리, 로그 수집), 그리고 쓰면서 겪은 문제들을 담았습니다.

## 왜 SSM 인가

| | SSH | SSM (이 저장소) |
|---|---|---|
| 인바운드 포트 | 실행 위치에서 22 번 열어야 함 | 없음. 에이전트가 밖으로 연결 |
| 자격 증명 | SSH 키 배포·교체 | AWS 자격 증명 (IAM, SSO, MFA) |
| 누가 어느 호스트에 접근하나 | 키 배포, bastion 규칙 | IAM 정책. 인스턴스 태그로 범위 제한 |
| 감사 | 직접 남기는 만큼 | 모든 세션이 CloudTrail 에, 세션 로그는 선택 |
| 프라이빗 서브넷 | bastion 이나 VPN | 인스턴스가 SSM 엔드포인트에 닿기만 하면 됨 |

## 동작 방식

```mermaid
flowchart LR
  A["노트북 또는 CI<br/>ansible + boto3"] -- "1. 모듈 업로드" --> S[("S3 전송 버킷")]
  A -- "2. StartSession" --> M["SSM"]
  E["EC2<br/>SSM 에이전트"] -- "아웃바운드 443" --> M
  E -- "3. presigned URL 로 curl" --> S
```

1. `amazon.aws.aws_ssm` 연결 플러그인이 태스크마다 모듈을 S3 버킷에 올립니다.
2. 인스턴스에 Session Manager 세션을 엽니다. 에이전트가 SSM 쪽으로 나가는 연결을 유지하고 있어서
   보안 그룹에 인바운드 규칙이 필요 없습니다.
3. 인스턴스는 presigned URL 로 모듈을 받아 실행하고, 결과는 세션으로 돌아옵니다. 인스턴스 역할에
   S3 권한은 필요 없습니다.

## 10분 안에 따라 해 보기

실험해도 되는 AWS 계정, Terraform 1.6 이상, `ansible-core` 2.17 이상이 있는 Python,
[Session Manager 플러그인](https://docs.aws.amazon.com/ko_kr/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)이 필요합니다.

```bash
pip install -r requirements.txt
ansible-galaxy collection install -r requirements.yml

export AWS_PROFILE=<프로파일> AWS_REGION=ap-northeast-2

# 버킷과 IAM, 그다음 실습 인스턴스 2대 (전용 VPC, nginx, 인바운드 규칙 없음, 하루 약 $0.5)
terraform -chdir=terraform/core init && terraform -chdir=terraform/core apply
terraform -chdir=terraform/lab init && terraform -chdir=terraform/lab apply -var instance_profile_name=ansible-ssm-instance

# `terraform -chdir=terraform/core output` 값
export ANSIBLE_SSM_BUCKET=ansible-ssm-transfer-<계정 ID>
export EXPECTED_AWS_ACCOUNT_ID=<계정 ID>

./run.sh ansible role_web -m ping
./run.sh ansible-playbook playbooks/facts.yml -e target=role_web
```

다 쓰면 lab 을 먼저 지우고 core 를 지웁니다.

```bash
terraform -chdir=terraform/lab destroy -var instance_profile_name=ansible-ssm-instance
terraform -chdir=terraform/core destroy
```

> 인벤토리는 설정한 리전에서 `Role` 태그가 있는 실행 중 인스턴스를 전부 가져옵니다. 계정에 이미 그런
> 인스턴스가 있으면 `./run.sh ansible-inventory --graph` 로 먼저 확인하고, 항상 `-e target=` 을 직접 넘기세요.

## 내 인스턴스에 적용하기

1. `terraform/core` 를 apply 합니다. 계정이 Session Manager 세션 로그를 S3 에 남기고 있으면
   [문제 해결](docs/ko/troubleshooting.md#모든-세션이-unable-to-validate-encryption-on-amazon-s3-bucket-으로-실패)을 보세요.
2. 인스턴스에 `ansible-ssm-instance` 프로필을 붙이거나, 이미 쓰는 역할에 `AmazonSSMManagedInstanceCore` 를 추가합니다.
3. 태그를 붙입니다(예: `Role=web`, `Env=prod`). `role_web`, `env_prod` 그룹으로 잡힙니다.
4. Ansible 을 실행할 역할에 `ansible-ssm-operator` 정책을 붙이거나, `operator_role_names` 에 그 역할을 넣고
   다시 apply 합니다. 이 정책으로는 `Role` 태그가 있는 인스턴스에만 세션을 열 수 있습니다.
5. `.envrc.example` 을 `.envrc` 로 복사해 채우고 불러옵니다.

## 플레이북

| 플레이북 | 하는 일 | 호스트 변경 |
|---|---|---|
| `facts.yml` | OS, 커널, 업타임, 메모리, 디스크, 재부팅 필요 여부 | 아니오 |
| `service-restart.yml` | systemd 유닛 롤링 재시작 + 헬스체크 | 예 |
| `patch.yml` | OS 업데이트, 필요한 노드만 재부팅 | 예 |
| `config-deploy.yml` | 설정 파일 배포 → 검사 → reload. 검사 실패 시 이전 파일로 복구 | 예 |
| `docker-install.yml` | Docker Engine 과 compose v2 플러그인 설치 | 예 |
| `docker-compose-deploy.yml` | compose 앱 배포·업데이트. pull·기동·헬스체크 실패 시 이전 버전으로 복구 | 예 |
| `disk-cleanup.yml` | 저널, 패키지 캐시, 선택적으로 안 쓰는 Docker 데이터 정리 | 예 |
| `collect-logs.yml` | 저널과 로그 파일을 `collected/` 로 수집 | 아니오 |

모든 플레이북은 `-e target=<그룹 또는 호스트>` 를 받고, 변수 설명은 각 파일 맨 위에 있습니다. 호스트를 바꾸는
플레이북은 한 대씩 돌고, 먼저 `--check --diff` 로 돌려 보길 권합니다. 아래 출력은 lab 에서 실제로 돌린 결과를
줄인 것이고, 호스트 이름은 짧게 바꿨습니다.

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

PLAY [Rolling restart] ****************************************************   <- 여기서 다음 호스트 시작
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

할 일이 없거나 재부팅이 필요 없는 호스트는 재부팅 단계를 건너뜁니다. `-e allow_reboot=false` 는 재부팅이
필요한 호스트만 알려 주고, `-e security_only=false` 는 전체 업데이트를 적용합니다.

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

`--check` 를 빼고 다시 돌리면 적용됩니다. `check_cmd` 가 실패하면 이전 파일로 되돌리고, 서비스는 reload 하지
않고 멈춥니다.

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

Amazon Linux 는 compose 플러그인을 GitHub 릴리스에서 받아 체크섬을 확인합니다. Ubuntu 는 배포판 패키지를 써서
버전이 다릅니다.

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

이미지를 받지 못하거나 새 버전이 헬스체크에 실패하면, 이전 compose 파일로 되돌리고 이전 버전을 다시 띄운 뒤
다음 호스트로 넘어가기 전에 멈춥니다.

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

## 안전장치

- **계정 확인.** 모든 플레이북은 `check_aws.yml` 로 시작합니다. 자격 증명이 `EXPECTED_AWS_ACCOUNT_ID` 가 아닌
  계정이면 호스트에 손대기 전에 멈춥니다.
- **대상 명시.** 호스트를 바꾸는 플레이북에는 기본 대상이 없습니다.
- **한 대씩.** `serial: 1`, `max_fail_percentage: 0`. 앞 호스트가 확인을 통과해야 다음으로 넘어가고, 한 대라도
  실패하면 멈춥니다. `-e batch=N` 으로 넓힐 수 있습니다.
- **사전 점검.** `--check --diff` 로 바뀔 내용을 봅니다. check 모드에서는 헬스체크와 재부팅을 건너뜁니다.
- **실패 시 복구.** `config-deploy` 와 `docker-compose-deploy` 는 검사, pull, 기동, 헬스체크가 실패하면 이전 상태로
  되돌립니다.

## 한계

- SSH 보다 느립니다. 태스크마다 S3 와 세션을 거칩니다. lab 기준 `facts.yml` 2대 약 11초, 2대 롤링 재시작 약 40초.
- 여기서는 Linux 만 다룹니다. 연결 플러그인은 Windows 도 지원하지만 이 플레이북들은 아닙니다.
- SSH 가 필요한 `synchronize`(rsync)는 못 씁니다. 큰 파일은 S3 를 거쳐 옮겨집니다.
- `amazon.aws` 인벤토리가 매번 `tags` 호스트 변수 deprecation 경고를 찍습니다. 플러그인이 내는 경고이고,
  이 저장소는 이미 `ec2_tags` 를 씁니다.

## 문제 해결

[docs/ko/troubleshooting.md](docs/ko/troubleshooting.md): macOS worker 크래시, 세션 로그 설정 때문에 세션이 실패하는
경우, 에이전트가 등록되지 않는 경우, 재부팅 확인이 너무 일찍 통과하는 경우 등.

## 구성

```text
terraform/core/     전송 버킷, 인스턴스 프로필, 실행자 정책
terraform/lab/      선택 실습 VPC 와 인스턴스 2대
inventory/          aws_ec2 동적 인벤토리와 SSM 연결 설정
playbooks/          위 플레이북들과 check_aws.yml
tasks/              공통 헬스체크, 재부팅 단계
files/              nginx 설정·compose 파일 예시
run.sh              macOS worker 크래시를 피하는 래퍼
```

## 테스트 환경

ansible-core 2.21, amazon.aws 11.4, boto3 1.43, session-manager-plugin 1.2.835, SSM 에이전트 3.3,
Docker compose 5.8 / 2.40, Amazon Linux 2023 과 Ubuntu 24.04 (`t3.micro`).

## 비용

전송 버킷에는 파일이 최대 하루만 남아서 비용이 거의 없습니다. Session Manager 는 EC2 대상이면 무료입니다.
인터넷 경로 대신 VPC 엔드포인트를 쓰면 엔드포인트가 AZ 별 시간 단위로 과금됩니다.

## 라이선스

[MIT](LICENSE)
