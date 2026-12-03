# ansible-over-ssm

[English](README.md) | 한국어

SSH 대신 AWS Systems Manager Session Manager로 EC2에 Ansible을 실행하는 방법을 정리한 레포입니다.
22번 포트를 열 필요가 없고, SSH 키를 나눠 주거나 교체할 일도 없으며, 모든 세션이 CloudTrail에 남습니다.

AWS 쪽 최소 구성(Terraform), 태그 기반 동적 인벤토리, 평소 운영에 쓰는 플레이북 몇 개,
그리고 이 구성을 실제 운영에서 쓰면서 겪은 문제들을 담았습니다.

## 동작 방식

```mermaid
flowchart LR
  A["노트북 또는 CI<br/>ansible + boto3"] -- "1. 모듈 업로드" --> S[("S3 전송 버킷")]
  A -- "2. StartSession" --> M["SSM"]
  E["EC2<br/>SSM 에이전트"] -- "아웃바운드 443" --> M
  E -- "3. presigned URL 로 curl" --> S
```

1. `amazon.aws.aws_ssm` 연결 플러그인이 태스크마다 모듈 파일을 S3 버킷에 올립니다.
2. 인스턴스에 Session Manager 세션을 엽니다. 인스턴스의 SSM 에이전트가 SSM 쪽으로 나가는 연결을
   유지하고 있어서, 보안 그룹에 인바운드 규칙이 하나도 없어도 됩니다.
3. 인스턴스는 presigned URL로 모듈을 받아 실행하고, 결과는 세션으로 돌려보냅니다.

인스턴스는 presigned URL만 쓰기 때문에 인스턴스 IAM 역할에 S3 권한을 줄 필요가 없습니다.

## 구성

| 경로 | 내용 |
|---|---|
| `terraform/core/` | 전송 버킷(파일은 1일 뒤 만료), 인스턴스 프로필, 실행자 IAM 정책 |
| `terraform/lab/` | 선택 실습 환경. 전용 VPC 와 인스턴스 2대(Amazon Linux 2023, Ubuntu 24.04), nginx, 인바운드 규칙 없음 |
| `inventory/aws_ec2.yml` | 동적 인벤토리. `Role` 태그가 있는 인스턴스만 대상이고 `role_<값>` 그룹이 됨. `Env` 태그는 `env_<값>` 그룹 |
| `inventory/group_vars/all.yml` | SSM 연결 설정 |
| `run.sh` | macOS 에서 worker 가 죽는 문제를 피하는 래퍼 ([함정](#함정) 참고) |
| `playbooks/check_aws.yml` | 모든 플레이북이 맨 앞에서 불러오는 계정 확인 |
| `playbooks/facts.yml` | OS, 커널, 업타임, 메모리, 디스크, 재부팅 필요 여부. 조회만 함 |
| `playbooks/service-restart.yml` | systemd 서비스를 한 대씩 재시작하고 헬스체크 |
| `playbooks/patch.yml` | OS 업데이트를 한 대씩 적용하고, 필요한 노드만 재부팅 |
| `tasks/` | 공통 헬스체크, 재부팅 단계 |

## 준비물

인스턴스
- SSM 에이전트가 설치돼 실행 중이어야 합니다. Amazon Linux 2023, Ubuntu AMI 에는 기본으로 들어 있습니다.
- SSM 엔드포인트로 나가는 HTTPS가 열려 있어야 합니다. 인터넷 경로나 VPC 엔드포인트
  (`ssm`, `ssmmessages`, `ec2messages`) 둘 중 하나면 됩니다.
- 모듈을 받을 `curl`.

로컬
- `ansible-core` 2.17 이상과 `boto3` 가 있는 Python (`pip install -r requirements.txt`)
- `amazon.aws` 컬렉션 9.0 이상 (`ansible-galaxy collection install -r requirements.yml`)
- AWS CLI용 [Session Manager 플러그인](https://docs.aws.amazon.com/ko_kr/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
- Terraform 1.6 이상

## 빠른 시작

1. 버킷과 IAM 리소스를 만듭니다.

   ```bash
   terraform -chdir=terraform/core init
   terraform -chdir=terraform/core apply
   terraform -chdir=terraform/core output
   ```

2. 인스턴스를 준비합니다. 먼저 실습해 보려면 [실습 환경](#실습-환경)으로 넘어가세요.
   - `instance_profile_name` 인스턴스 프로필을 붙입니다. 이미 쓰는 역할이 있으면 거기에 `AmazonSSMManagedInstanceCore` 만 추가해도 됩니다.
   - `Role` 태그를 붙입니다(예: `Role=web`). 이 태그가 없는 인스턴스는 대상에서 빠집니다.

3. 실행 권한을 받습니다. 쓰는 역할에 `operator_policy_arn` 을 붙이거나, `operator_role_names` 에
   역할 이름을 넣고 다시 apply 합니다.

4. 환경 변수를 설정합니다.

   ```bash
   cp .envrc.example .envrc   # 1번 output 값으로 채움
   source .envrc
   ```

5. 실행해 봅니다.

   ```bash
   ./run.sh ansible-inventory --graph
   ./run.sh ansible all -m ping
   ./run.sh ansible-playbook playbooks/facts.yml
   ```

## 플레이북

무언가를 바꾸는 플레이북은 `-e target=<그룹 또는 호스트>` 를 꼭 넘겨야 합니다. 먼저 `--check --diff` 로
돌려 보고 실행하세요.

```bash
# 상태 조회 (조회만)
./run.sh ansible-playbook playbooks/facts.yml -e target=role_web

# nginx 를 한 대씩 재시작하고, 매번 80 포트와 /healthz 확인
./run.sh ansible-playbook playbooks/service-restart.yml \
  -e target=role_web -e service=nginx -e health_port=80 -e health_url=http://127.0.0.1/healthz

# 보안 업데이트, 필요한 노드만 재부팅, 이후 nginx 확인
./run.sh ansible-playbook playbooks/patch.yml -e target=env_dev --check
./run.sh ansible-playbook playbooks/patch.yml -e target=env_dev -e service=nginx -e health_port=80
```

## 안전장치

- **계정 확인.** 모든 플레이북은 `check_aws.yml` 로 시작합니다. 자격 증명이 `EXPECTED_AWS_ACCOUNT_ID`
  가 아닌 계정이면 호스트에 손대기 전에 멈춥니다. 여러 프로파일이 계정만 다르고 같은 역할 이름을 쓸 때
  특히 필요합니다.
- **대상 명시.** 무언가를 바꾸는 플레이북에는 기본 대상이 없습니다.
- **한 대씩.** `serial: 1`, `max_fail_percentage: 0`. 앞 노드가 헬스체크를 통과해야 다음 노드로 넘어가고,
  한 대라도 실패하면 전체를 멈춥니다.
- **사전 점검.** `--check --diff` 로 바뀔 내용을 먼저 봅니다. check 모드에서는 헬스체크와 재부팅을 건너뜁니다.

## 함정

| 증상 | 원인과 조치 |
|---|---|
| macOS 에서 `A worker was found in a dead state` | 부모 프로세스가 동적 인벤토리로 네트워크를 이미 쓴 뒤, fork 된 worker 안의 boto3 가 SIGSEGV 로 죽음. `./run.sh` 로 실행. 인벤토리 캐시를 별도 프로세스에서 갱신하고 `NO_PROXY='*'` 를 설정함 |
| 특정 리전 노드만 연결 실패 | 전송 버킷과 리전이 다름. `ansible_aws_ssm_s3_addressing_style: virtual` 유지 |
| 인스턴스에서 모듈 다운로드 실패 | `curl` 이 없거나 S3 로 가는 경로가 없음. 인스턴스 역할에 S3 권한은 필요 없음 |
| 인스턴스 두 대가 호스트 하나로 합쳐짐 | `Name` 태그 중복. 그래서 인벤토리 호스트 이름을 `<Name>_<instance-id>` 로 씀 |
| 재부팅 명령 직후 `wait_for_connection` 이 바로 성공하는데 실제로는 재부팅 안 됨 | 인스턴스가 내려가기 전에 확인이 끝남. `tasks/reboot.yml` 은 `systemd-run` 으로 재부팅을 예약하고 재부팅 전후 `boot_id` 를 비교함 |
| 모든 세션이 `unable to validate encryption on Amazon S3 bucket` 으로 실패 | 계정의 Session Manager 설정이 세션 로그를 S3 에 남기도록 돼 있음. 로그는 인스턴스 역할이 쓰므로 그 버킷에 `s3:PutObject`, 버킷 자체에 `s3:GetEncryptionConfiguration` 이 필요함(KMS·CloudWatch Logs 를 켰으면 그 권한도). `aws ssm get-document --name SSM-SessionManagerRunShell` 로 확인 |
| `aws ssm describe-instance-information` 에 에이전트가 안 나타남 | 인스턴스에서 SSM 엔드포인트로 나가는 경로가 없음. default VPC 라고 인터넷 게이트웨이가 있다는 보장은 없음. 콘솔 출력에 `SSM Agent unable to acquire credentials ... i/o timeout` 이 남음 |
| Ubuntu 에서 SSM 으로 띄운 `tcpdump` 가 `timeout`·`kill` 로 안 멈춤 | Ubuntu 의 SSM 에이전트는 snap 이라 실행한 명령이 그 AppArmor 제약을 물려받음. 이런 프로그램은 `systemd-run` 으로 띄움 |
| `/root` 아래 파일이나 서비스 유닛에서 권한 오류 | 세션은 `ssm-user` 로 시작함. `ansible_become: true` 유지 |
| 엉뚱한 AWS 계정에서 실행됨 | `AWS_PROFILE` 없이 실행해서 default 프로파일이 쓰임. `run.sh` 는 환경에 자격 증명이 없으면 실행하지 않고, `check_aws.yml` 이 계정을 확인함 |

## 실습 환경

`terraform/lab/` 은 인터넷 게이트웨이가 있는 작은 VPC 와 `Role=web`, `Env=lab` 태그를 단 `t3.micro` 2대를
만듭니다. 보안 그룹에 인바운드 규칙은 없습니다. 하루 약 $0.5 입니다.

```bash
terraform -chdir=terraform/lab apply -var instance_profile_name=ansible-ssm-instance
./run.sh ansible role_web -m ping
./run.sh ansible-playbook playbooks/service-restart.yml \
  -e target=role_web -e service=nginx -e health_port=80 -e health_url=http://127.0.0.1/
```

lab 을 먼저 지우고 core 를 지웁니다.

```bash
terraform -chdir=terraform/lab destroy -var instance_profile_name=ansible-ssm-instance
terraform -chdir=terraform/core destroy
```

## 테스트 환경

ansible-core 2.21, amazon.aws 11.4, boto3 1.43, session-manager-plugin 1.2.835, SSM 에이전트 3.3,
Amazon Linux 2023 과 Ubuntu 24.04 (`t3.micro`).

## 비용

버킷에는 파일이 최대 하루만 남아서 비용이 거의 없습니다. Session Manager 자체는 EC2 대상이면 무료입니다.
인터넷 경로 대신 VPC 엔드포인트를 쓰면 엔드포인트가 AZ별 시간 단위로 과금됩니다.
