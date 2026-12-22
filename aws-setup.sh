#!/usr/bin/env bash
#
# Creates (-c) and destroys (-d) every AWS resource the crypto-values lambda needs.
# -c is idempotent: it creates what is missing and brings what exists in line with
# the settings below, so it is safe to re-run after changing them.
# Lambda code updates go through `make update-aws-lambda`.

set -eu -o pipefail

export AWS_PAGER=""
export AWS_REGION="eu-north-1"

FUNCTION_NAME="crypto-values"
ROLE_NAME="crypto-values-role"
RULE_NAME="${FUNCTION_NAME}_scheduled"
TARGET_ID="${RULE_NAME}-lambda"
PERMISSION_ID="${FUNCTION_NAME}-permissions"
SCHEDULE="rate(6 minutes)"
RUNTIME="provided.al2023"
HANDLER="bootstrap"
TIMEOUT_SECONDS=600
LOG_GROUP="/aws/lambda/${FUNCTION_NAME}"
LOG_RETENTION_DAYS=30
ZIP_FILE="target/lambda/lambda-handler/bootstrap.zip"
ENV_FILE=".env.aws.json"
BASIC_EXECUTION_POLICY="arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"

TRUST_POLICY='{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "lambda.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}'

die() {
  echo "error: $*" >&2
  exit 1
}

retry() {
  local -r -i max_attempts="$1"; shift
  local -i attempt_num=1
  until "$@"; do
    if ((attempt_num == max_attempts)); then
      return 1
    fi
    echo "Attempt $attempt_num failed, trying again in $attempt_num seconds..."
    sleep $((attempt_num++))
  done
}

is_not_found() {
  grep -qE 'ResourceNotFoundException|NoSuchEntity' <<<"$1"
}

# Succeeds if the AWS command succeeds, fails if it reports a missing resource,
# and aborts on any other error so that auth or network problems are not
# mistaken for a missing resource.
resource_exists() {
  local output
  if output=$("$@" 2>&1 >/dev/null); then
    return 0
  fi
  if is_not_found "$output"; then
    return 1
  fi
  die "$output"
}

ignore_missing() {
  local output
  if output=$("$@" 2>&1); then
    return 0
  fi
  if is_not_found "$output"; then
    return 0
  fi
  die "$output"
}

lambda_environment() {
  [[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found"
  jq -c '{Variables: .}' "$ENV_FILE"
}

ensure_role() {
  if resource_exists aws iam get-role --role-name "$ROLE_NAME"; then
    aws iam update-assume-role-policy --role-name "$ROLE_NAME" \
      --policy-document "$TRUST_POLICY"
  else
    aws iam create-role --role-name "$ROLE_NAME" \
      --assume-role-policy-document "$TRUST_POLICY" >/dev/null
  fi
  aws iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn "$BASIC_EXECUTION_POLICY"
  echo "role ready: $ROLE_NAME"
}

ensure_log_group() {
  local existing
  existing=$(aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
    --query "logGroups[?logGroupName=='${LOG_GROUP}'].logGroupName" --output text)
  if [[ -z "$existing" ]]; then
    aws logs create-log-group --log-group-name "$LOG_GROUP"
  fi
  aws logs put-retention-policy --log-group-name "$LOG_GROUP" \
    --retention-in-days "$LOG_RETENTION_DAYS"
  echo "log group ready: $LOG_GROUP (${LOG_RETENTION_DAYS}d retention)"
}

ensure_function() {
  local role_arn environment
  role_arn=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text)
  environment=$(lambda_environment)

  if resource_exists aws lambda get-function --function-name "$FUNCTION_NAME"; then
    aws lambda update-function-configuration --function-name "$FUNCTION_NAME" \
      --runtime "$RUNTIME" \
      --role "$role_arn" \
      --handler "$HANDLER" \
      --environment "$environment" \
      --timeout "$TIMEOUT_SECONDS" >/dev/null
    aws lambda wait function-updated-v2 --function-name "$FUNCTION_NAME"
  else
    [[ -f "$ZIP_FILE" ]] || die "$ZIP_FILE not found, run 'make build-aws-lambda' first"
    # a new role takes a while to propagate and `aws iam wait role-exists`
    # does not cover that, so retry the create
    retry 5 aws lambda create-function --function-name "$FUNCTION_NAME" \
      --runtime "$RUNTIME" \
      --role "$role_arn" \
      --handler "$HANDLER" \
      --environment "$environment" \
      --timeout "$TIMEOUT_SECONDS" \
      --zip-file "fileb://$ZIP_FILE" >/dev/null
    aws lambda wait function-active-v2 --function-name "$FUNCTION_NAME"
  fi
  echo "function ready: $FUNCTION_NAME ($RUNTIME)"
}

has_invoke_permission() {
  resource_exists aws lambda get-policy --function-name "$FUNCTION_NAME" || return 1
  aws lambda get-policy --function-name "$FUNCTION_NAME" --query Policy --output text \
    | jq -e --arg sid "$PERMISSION_ID" '.Statement[] | select(.Sid == $sid)' >/dev/null
}

ensure_schedule() {
  local rule_arn function_arn
  rule_arn=$(aws events put-rule --name "$RULE_NAME" \
    --schedule-expression "$SCHEDULE" --state ENABLED \
    --query RuleArn --output text)
  function_arn=$(aws lambda get-function-configuration --function-name "$FUNCTION_NAME" \
    --query FunctionArn --output text)

  aws events put-targets --rule "$RULE_NAME" \
    --targets "$(jq -nc --arg id "$TARGET_ID" --arg arn "$function_arn" \
      '[{Id: $id, Arn: $arn, Input: "{}"}]')" >/dev/null

  if has_invoke_permission; then
    aws lambda remove-permission --function-name "$FUNCTION_NAME" \
      --statement-id "$PERMISSION_ID"
  fi
  aws lambda add-permission --function-name "$FUNCTION_NAME" \
    --principal events.amazonaws.com --source-arn "$rule_arn" \
    --action lambda:InvokeFunction --statement-id "$PERMISSION_ID" >/dev/null
  echo "schedule ready: $RULE_NAME ($SCHEDULE)"
}

create_aws_resources() {
  ensure_role
  ensure_log_group
  ensure_function
  ensure_schedule
}

destroy_aws_resources() {
  if resource_exists aws events describe-rule --name "$RULE_NAME"; then
    aws events remove-targets --rule "$RULE_NAME" --ids "$TARGET_ID" >/dev/null
    aws events delete-rule --name "$RULE_NAME"
  fi
  ignore_missing aws lambda delete-function --function-name "$FUNCTION_NAME"
  ignore_missing aws logs delete-log-group --log-group-name "$LOG_GROUP"
  ignore_missing aws iam detach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn "$BASIC_EXECUTION_POLICY"
  ignore_missing aws iam delete-role --role-name "$ROLE_NAME"
  echo "destroyed: $RULE_NAME, $FUNCTION_NAME, $LOG_GROUP, $ROLE_NAME"
}

usage() {
  echo "Usage: $0 [-d] [-c]" >&2
  echo "  -c  create or update all AWS resources" >&2
  echo "  -d  destroy all AWS resources" >&2
  echo "  -dc recreate from scratch" >&2
  exit 1
}

[[ $# -gt 0 ]] || usage

while getopts ":dc" opt; do
  case ${opt} in
    d) destroy_aws_resources ;;
    c) create_aws_resources ;;
    \?) echo "Invalid option: -$OPTARG" >&2; usage ;;
  esac
done
