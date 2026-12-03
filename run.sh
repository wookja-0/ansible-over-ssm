#!/usr/bin/env bash
# Usage: ./run.sh ansible-playbook playbooks/facts.yml
#        ./run.sh ansible all -m ping
#
# On macOS, running ansible directly with the aws_ssm connection can die with
# "A worker was found in a dead state". The connection plugin uses boto3 inside
# forked workers. If the parent process already touched the network stack (the
# EC2 dynamic inventory does), the child can segfault in _scproxy/getaddrinfo.
#
# So this wrapper
#   1) refreshes the inventory cache in a separate process, and the real run only
#      reads the cache, and
#   2) sets NO_PROXY so Python skips the macOS system proxy lookup.
# On Linux none of this is needed, but it does no harm.
set -euo pipefail

cd "$(dirname "$0")"

if [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
  echo "Set AWS_PROFILE (or credentials in the environment) first. See .envrc.example" >&2
  exit 1
fi

export NO_PROXY='*' no_proxy='*'

ansible-inventory --flush-cache --graph > /dev/null

exec "$@"
