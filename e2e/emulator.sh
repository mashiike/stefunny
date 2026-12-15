#!/usr/bin/env bash
# Start AWS Emulator, run a command with the AWS CLI and SDK pointed at it, then stop the emulator.
#
# Usage: e2e/emulator.sh <command> [args...]
#
# Needs the aws-emulator command on PATH. See e2e/README.md.
# AWS_EMULATOR_PORT (default 9297) and AWS_EMULATOR_LOG (default /tmp/aws-emulator-<port>.log) can be set.
set -euo pipefail

[[ $# -gt 0 ]] || { echo "usage: $0 <command> [args...]" >&2; exit 2; }
command -v aws-emulator > /dev/null || { echo "aws-emulator is not installed; see e2e/README.md" >&2; exit 1; }

port=${AWS_EMULATOR_PORT:-9297}
dir="$HOME/.aws/emulator/$port"
logfile=${AWS_EMULATOR_LOG:-/tmp/aws-emulator-$port.log}

aws-emulator --version
aws-emulator --port "$port" --telemetry "${AWS_EMULATOR_TELEMETRY:-off}" --idle-timeout 1800 > "$logfile" 2>&1 &
emulator_pid=$!
trap 'kill "$emulator_pid" 2> /dev/null || true; wait "$emulator_pid" 2> /dev/null || true' EXIT

ready=false
for _ in $(seq 60); do
  if [[ -f $dir/ca.pem ]] && curl -sf --cacert "$dir/ca.pem" "https://127.0.0.1:$port/__admin/health" > /dev/null; then
    ready=true
    break
  fi
  kill -0 "$emulator_pid" 2> /dev/null || break
  sleep 1
done
if [[ $ready != true ]]; then
  echo "AWS Emulator did not become ready; log follows" >&2
  cat "$logfile" >&2
  exit 1
fi

# Never let real credentials reach the command.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
export AWS_ENDPOINT_URL="https://127.0.0.1:$port"
export AWS_SHARED_CREDENTIALS_FILE="$dir/emulator_credentials"
export AWS_CONFIG_FILE="$dir/config"
export AWS_CA_BUNDLE="$dir/ca.pem"
export AWS_EC2_METADATA_DISABLED=true
export AWS_DISABLE_HOST_PREFIX_INJECTION=true
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION=us-east-1
export AWS_PAGER=""

"$@"
