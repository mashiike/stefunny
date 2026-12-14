#!/usr/bin/env bash
# End-to-end test of the stefunny CLI against AWS Emulator.
#
# It needs a running emulator and the environment variables that point the AWS CLI
# and SDK at it (see e2e/emulator.sh). It refuses to run against real AWS.
#
# Usage: e2e/run.sh [path/to/stefunny]
set -euo pipefail

STEFUNNY="$(cd "$(dirname "${1:-./dist/stefunny}")" && pwd)/$(basename "${1:-./dist/stefunny}")"
cd "$(dirname "$0")"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

stefunny() { "$STEFUNNY" --config stefunny.yaml "$@"; }

# expect_exit <code> <command...>: run a command and fail unless it exits with <code>.
expect_exit() {
  local want=$1 got=0
  shift
  "$@" || got=$?
  [[ $got -eq $want ]] || fail "expected exit code $want, got $got: $*"
}

# Safety: only ever talk to a local emulator.
case "${AWS_ENDPOINT_URL:-}" in
  https://127.0.0.1:*) ;;
  *) fail "AWS_ENDPOINT_URL must point to a local AWS Emulator (https://127.0.0.1:<port>), got '${AWS_ENDPOINT_URL:-}'" ;;
esac
account=$(aws sts get-caller-identity --query Account --output text)
[[ $account == "000000000000" ]] || fail "caller identity account is $account, not the emulator's 000000000000"

export E2E_TFSTATE_BUCKET=stefunny-e2e-tfstate
# tfstate-lookup finds an S3 bucket's region with an unsigned HeadBucket, which AWS Emulator rejects
# without the X-Amz-Bucket-Region header that S3 returns. Its custom S3 endpoint setting skips that lookup.
export AWS_ENDPOINT_URL_S3="$AWS_ENDPOINT_URL"

log "Set up IAM roles, log group and a terraform.tfstate on S3"
trust_policy() {
  printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"%s"},"Action":"sts:AssumeRole"}]}' "$1"
}
sfn_role=$(aws iam create-role --role-name stefunny-e2e-sfn \
  --assume-role-policy-document "$(trust_policy states.amazonaws.com)" --query Role.Arn --output text)
# Step Functions checks that the role may deliver logs, as on AWS.
aws iam put-role-policy --role-name stefunny-e2e-sfn --policy-name logs-delivery --policy-document '{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery", "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries", "logs:PutResourcePolicy", "logs:DescribeResourcePolicies", "logs:DescribeLogGroups"
    ],
    "Resource": "*"
  }]
}'
scheduler_role=$(aws iam create-role --role-name stefunny-e2e-scheduler \
  --assume-role-policy-document "$(trust_policy scheduler.amazonaws.com)" --query Role.Arn --output text)
events_role=$(aws iam create-role --role-name stefunny-e2e-events \
  --assume-role-policy-document "$(trust_policy events.amazonaws.com)" --query Role.Arn --output text)
for role in stefunny-e2e-scheduler stefunny-e2e-events; do
  aws iam put-role-policy --role-name "$role" --policy-name start-execution --policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"states:StartExecution","Resource":"*"}]}'
done
aws logs create-log-group --log-group-name /stefunny/e2e
log_group=$(aws logs describe-log-groups --log-group-name-prefix /stefunny/e2e \
  --query 'logGroups[0].arn' --output text)
log_group=${log_group%:\*}

tfstate_resource() {
  jq -n --arg type "$1" --arg name "$2" --arg arn "$3" \
    '{mode: "managed", type: $type, name: $name, provider: "provider[\"registry.terraform.io/hashicorp/aws\"]",
      instances: [{schema_version: 0, attributes: {arn: $arn, id: $arn}}]}'
}
tfstate=$(mktemp)
jq -n --argjson r1 "$(tfstate_resource aws_iam_role state_machine "$sfn_role")" \
      --argjson r2 "$(tfstate_resource aws_iam_role scheduler "$scheduler_role")" \
      --argjson r3 "$(tfstate_resource aws_iam_role event_bridge "$events_role")" \
      --argjson r4 "$(tfstate_resource aws_cloudwatch_log_group state_machine "$log_group")" \
      '{version: 4, terraform_version: "1.9.0", serial: 1, lineage: "stefunny-e2e", outputs: {},
        resources: [$r1, $r2, $r3, $r4]}' > "$tfstate"
aws s3api create-bucket --bucket "$E2E_TFSTATE_BUCKET" > /dev/null
aws s3 cp "$tfstate" "s3://$E2E_TFSTATE_BUCKET/terraform.tfstate"
rm -f "$tfstate"

log "render"
rendered=$(stefunny render definition --format json)
jq -e '.States.Hello.Result.greeting == "hello"' <<<"$rendered" > /dev/null \
  || fail "render did not produce the expected definition: $rendered"

log "deploy --dry-run"
stefunny deploy --dry-run
if aws stepfunctions list-state-machines --query 'stateMachines[].name' --output text | grep -qw stefunny-e2e; then
  fail "deploy --dry-run created the state machine"
fi

log "deploy (create)"
stefunny deploy --trigger-enabled

log "status"
stefunny status

log "diff after deploy shows no changes"
expect_exit 0 stefunny diff --exit-code

sm_arn=$(aws stepfunctions list-state-machines \
  --query "stateMachines[?name=='stefunny-e2e'].stateMachineArn | [0]" --output text)
[[ $sm_arn == arn:aws:states:* ]] || fail "state machine stefunny-e2e not found"

log "check the deployed resources with the AWS CLI"
aws stepfunctions describe-state-machine-alias --state-machine-alias-arn "$sm_arn:current" > /dev/null \
  || fail "alias 'current' not found"
[[ $(aws stepfunctions list-tags-for-resource --resource-arn "$sm_arn" \
  --query "tags[?key=='ManagedBy'].value | [0]" --output text) == stefunny ]] \
  || fail "state machine is missing the ManagedBy=stefunny tag"
aws scheduler get-schedule --name stefunny-e2e-hourly \
  --query '{State: State, Target: Target.Arn}' --output json
[[ $(aws scheduler get-schedule --name stefunny-e2e-hourly --query Target.Arn --output text) == "$sm_arn:current" ]] \
  || fail "schedule does not target the 'current' alias"
[[ $(aws events describe-rule --name stefunny-e2e-daily --query State --output text) == ENABLED ]] \
  || fail "event rule stefunny-e2e-daily is not ENABLED"
[[ $(aws events list-targets-by-rule --rule stefunny-e2e-daily --query 'Targets[0].Arn' --output text) == "$sm_arn:current" ]] \
  || fail "event rule does not target the 'current' alias"

log "execute"
output=$(stefunny execute --input input.json --dump-history)
echo "$output"
jq -e '.result.greeting == "hello" and .from == "stefunny-e2e"' <<<"$output" > /dev/null \
  || fail "unexpected execution output: $output"

log "change the definition: diff shows changes"
export E2E_GREETING=hello-v2
expect_exit 2 stefunny diff --exit-code

log "deploy (update)"
stefunny deploy
expect_exit 0 stefunny diff --exit-code
stefunny versions
versions=$(aws stepfunctions list-state-machine-versions --state-machine-arn "$sm_arn" \
  --query 'length(stateMachineVersions)' --output text)
[[ $versions -eq 2 ]] || fail "expected 2 versions after the second deploy, got $versions"
output=$(stefunny execute --input input.json --dump-history)
jq -e '.result.greeting == "hello-v2"' <<<"$output" > /dev/null \
  || fail "execution after update did not use the new definition: $output"

log "rollback"
stefunny rollback
unset E2E_GREETING
output=$(stefunny execute --input input.json --dump-history --qualifier current)
jq -e '.result.greeting == "hello"' <<<"$output" > /dev/null \
  || fail "alias 'current' does not point to the first version after rollback: $output"

log "deploy --trigger-disabled"
stefunny deploy --skip-state-machine --trigger-disabled
[[ $(aws scheduler get-schedule --name stefunny-e2e-hourly --query State --output text) == DISABLED ]] \
  || fail "schedule is not DISABLED"
[[ $(aws events describe-rule --name stefunny-e2e-daily --query State --output text) == DISABLED ]] \
  || fail "event rule is not DISABLED"

log "delete"
stefunny delete --force
if aws stepfunctions list-state-machines --query 'stateMachines[].name' --output text | grep -qw stefunny-e2e; then
  fail "state machine still exists after delete"
fi
expect_exit 254 aws scheduler get-schedule --name stefunny-e2e-hourly
expect_exit 254 aws events describe-rule --name stefunny-e2e-daily

log "PASS"
