# 문제 해결

[English](../en/troubleshooting.md) | 한국어

## macOS 에서 `A worker was found in a dead state`

`aws_ssm` 연결 플러그인은 fork 된 worker 안에서 boto3 를 씁니다. 부모 프로세스가 이미 네트워크를
썼으면(동적 인벤토리가 EC2 를 조회함) 자식 프로세스가 `_scproxy`·`getaddrinfo` 에서 SIGSEGV 로 죽습니다.

항상 `./run.sh` 로 실행하세요. 인벤토리 캐시를 별도 프로세스에서 갱신해 본 실행은 캐시만 읽게 하고,
`NO_PROXY='*'` 로 macOS 프록시 조회를 끕니다.

## 모든 세션이 `unable to validate encryption on Amazon S3 bucket` 으로 실패

계정의 Session Manager 설정이 세션 로그를 S3 에 남기도록 돼 있습니다. 로그는 **인스턴스** 역할이 쓰기 때문에,
이 역할이 로그 버킷에 쓸 수 있을 때까지 모든 세션이 실패합니다.

- `arn:aws:s3:::<로그 버킷>/*` 에 `s3:PutObject`
- `arn:aws:s3:::<로그 버킷>` 에 `s3:GetEncryptionConfiguration`
- KMS 나 CloudWatch Logs 를 켰으면 그 권한도

설정은 이렇게 확인합니다.

```bash
aws ssm get-document --name SSM-SessionManagerRunShell --query Content --output text
```

로그를 남기지 않는 세션 문서로 우회하지 마세요. 감사 기록이 빠집니다.

## `aws ssm describe-instance-information` 에 에이전트가 안 나타남

인스턴스가 SSM 엔드포인트에 닿지 못합니다. default VPC 라고 인터넷 게이트웨이가 있다는 보장은 없습니다.
콘솔 출력(`aws ec2 get-console-output --latest`)에 이런 줄이 남습니다.

```text
SSM Agent unable to acquire credentials ... dial tcp ...:443: i/o timeout
```

서브넷에 나가는 경로(인터넷 게이트웨이나 NAT)를 주거나, `ssm`·`ssmmessages`·`ec2messages` VPC 엔드포인트를
만드세요. `terraform/lab` 이 전용 VPC 를 만드는 이유입니다.

## 특정 리전 노드만 연결 실패

전송 버킷과 그 노드의 리전이 다릅니다. `inventory/group_vars/all.yml` 의
`ansible_aws_ssm_s3_addressing_style: virtual` 을 유지하세요.

## 인스턴스에서 모듈 다운로드 실패

인스턴스에 `curl` 과 S3 로 가는 경로가 있어야 합니다. S3 권한은 필요 없습니다. presigned URL 만 씁니다.

## 인스턴스 두 대가 호스트 하나로 합쳐짐

`Name` 태그는 중복될 수 있습니다. 그래서 인벤토리 호스트 이름을 `<Name>_<instance-id>` 로 만듭니다.

## 재부팅 직후 `wait_for_connection` 이 바로 통과하는데 실제로는 재부팅 안 됨

인스턴스가 내려가기 전에 확인이 끝난 것입니다. `tasks/reboot.yml` 은 `systemd-run` 으로 몇 초 뒤 재부팅을
예약해 명령이 정상 종료되게 하고, 재부팅 전후 `/proc/sys/kernel/random/boot_id` 를 비교합니다.

## Ubuntu 에서 SSM 으로 띄운 `tcpdump` 가 `timeout`·`kill` 로 안 멈춤

Ubuntu 의 SSM 에이전트는 snap 이라, 에이전트가 띄운 명령이 그 AppArmor 제약을 물려받습니다. 자체 AppArmor
프로필이 있는 프로그램(`tcpdump`)은 `timeout`·`kill` 에 반응하지 않을 수 있습니다. 이런 프로그램은
`systemd-run` 으로 띄우세요.

## `/root` 아래나 서비스 유닛에서 권한 오류

세션은 `ssm-user` 로 시작합니다. `ansible_become: true` 를 유지하세요.

## 엉뚱한 AWS 계정에서 실행됨

`AWS_PROFILE` 없이 실행해서 default 프로파일이 쓰였습니다. `run.sh` 는 환경에 자격 증명이 없으면 실행하지
않고, `check_aws.yml` 이 호스트에 손대기 전에 계정을 `EXPECTED_AWS_ACCOUNT_ID` 와 비교합니다.

## `tags` 호스트 변수 deprecation 경고

```text
[DEPRECATION WARNING]: The 'tags' host variable is deprecated. Use 'ec2_tags' instead.
```

`amazon.aws` 인벤토리 플러그인(11.2 이상)이 `tags` 를 쓰든 안 쓰든 매번 찍습니다. 이 저장소는 이미
`ec2_tags` 로 그룹을 만듭니다. 무시해도 됩니다.

## 설정 백업 파일이 설정으로 읽힘

`ansible.builtin.template` 의 `backup: true` 는 대상 옆에 `<파일>.<pid>.<날짜>~` 를 만듭니다. include 디렉터리의
모든 파일을 읽는 프로그램이면 이 백업도 읽습니다. `config-deploy.yml`·`docker-compose-deploy.yml` 은 새 파일이
검사를 통과하거나 백업으로 되돌린 직후 백업을 지웁니다.
