# shellcheck shell=bash
# The steps both actions share: an OIDC token, the artifact role, the
# broker, and the transfer to or from S3. Sourced by upload-artifact.sh and
# download-artifact.sh.
#
# The role's credentials live in shell variables of this process only, and
# are passed to each `aws` call in its own environment: they are never
# exported, so nothing the job runs later inherits the artifact role.

set -euo pipefail

: "${INPUT_ROLE_ARN:?}" "${INPUT_FUNCTION_NAME:?}" "${INPUT_REGION:?}"

work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/artifact.XXXXXX")
trap 'rm -rf "$work"' EXIT

# die <message>: one error annotation, then exit 1. It writes to stderr, so
# that a die inside "$(...)" still shows; set -e then stops the step. The
# message is escaped as workflow commands require, so it stays one annotation.
die() {
  local msg=$*
  msg=${msg//'%'/'%25'}; msg=${msg//$'\r'/'%0D'}; msg=${msg//$'\n'/'%0A'}
  echo "::error title=${ACTION_TITLE:-artifact}::$msg" >&2
  exit 1
}

# token <audience>: a GitHub OIDC token for the audience.
token() {
  if [[ -z ${ACTIONS_ID_TOKEN_REQUEST_URL:-} || -z ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-} ]]; then
    die "this job can't request an OIDC token. Add 'permissions: id-token: write' to the job (or the workflow)."
  fi
  local body
  body=$(curl -sSf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$1") || die "the OIDC token request for audience $1 failed"
  jq -er .value <<<"$body" || die "the OIDC token response for audience $1 has no token"
}

# assume_role: trades a token for sts.amazonaws.com for the artifact role.
assume_role() {
  local sts_token creds
  sts_token=$(token sts.amazonaws.com)
  creds=$(env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE aws sts assume-role-with-web-identity --region "$INPUT_REGION" \
    --role-arn "$INPUT_ROLE_ARN" --role-session-name "run-${GITHUB_RUN_ID:-0}" \
    --web-identity-token "$sts_token" --query Credentials --output json 2>"$work/sts.err") ||
    die "could not assume $INPUT_ROLE_ARN: $(tr '\n' ' ' <"$work/sts.err")"
  if ! { access_key=$(jq -er .AccessKeyId <<<"$creds") &&
    secret_key=$(jq -er .SecretAccessKey <<<"$creds") &&
    session_token=$(jq -er .SessionToken <<<"$creds"); }; then
    die "STS gave no credentials for $INPUT_ROLE_ARN"
  fi
}

# with_role <command...>: runs the command with the artifact role's
# credentials. Each aws call drops any profile the job set: an empty one
# stops the CLI, and a named one could stand in for the role.
with_role() {
  env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE \
    AWS_ACCESS_KEY_ID="$access_key" AWS_SECRET_ACCESS_KEY="$secret_key" AWS_SESSION_TOKEN="$session_token" \
    "$@"
}

# broker <upload|download> <name> [size]: asks the broker for a presigned
# URL, and sets $response to its answer. A refusal ends the step with the
# broker's message.
broker() {
  local op=$1 name=$2 size=${3:-null} broker_token
  # The broker's audience is <stack>-artifacts; its function is <stack>-artifact-broker.
  broker_token=$(token "${INPUT_FUNCTION_NAME%-artifact-broker}-artifacts")
  jq -n --arg op "$op" --arg token "$broker_token" --arg name "$name" --argjson size "$size" \
    '{op: $op, token: $token, name: $name} + (if $size == null then {} else {size: $size} end)' >"$work/request.json"
  with_role aws lambda invoke --region "$INPUT_REGION" --function-name "$INPUT_FUNCTION_NAME" \
    --payload "fileb://$work/request.json" "$work/response.json" >"$work/invoke.json" 2>"$work/invoke.err" ||
    die "could not invoke $INPUT_FUNCTION_NAME: $(tr '\n' ' ' <"$work/invoke.err")"
  response=$(cat "$work/response.json")
  if jq -e '.FunctionError' "$work/invoke.json" >/dev/null; then
    die "the artifact broker failed: $(jq -r '.errorMessage // .' <<<"$response")"
  fi
  if jq -e '.error' <<<"$response" >/dev/null; then
    die "the artifact store refused ($(jq -r .error <<<"$response")): $(jq -r .message <<<"$response")"
  fi
  jq -e '.url' <<<"$response" >/dev/null || die "the artifact broker gave no URL: $response"
}

# transfer <out file> <curl args...>: one S3 request to the broker's URL,
# with S3's answer in <out file>. Any non-2xx ends the step, naming S3's
# error code. -g keeps curl from reading {} or [] in a path as a glob.
transfer() {
  local out=$1 status code; shift
  status=$(curl -sS -g -o "$out" -w '%{http_code}' "$@" "$(jq -r .url <<<"$response")") ||
    die "could not reach S3. The artifact store works only from the CI runners: run this job on them."
  [[ $status == 2* ]] && return 0
  code=$(sed -n 's:.*<Code>\(.*\)</Code>.*:\1:p' "$out" 2>/dev/null | head -n1)
  case $status in
    403) die "S3 refused the transfer (403 ${code:-Forbidden}). The artifact store works only from the CI runners, inside their VPC: run this job on them, not on a GitHub-hosted runner." ;;
    412) die "S3 refused the upload (412 ${code:-PreconditionFailed}): another job of this run attempt saved an artifact with this name first." ;;
    *)   die "S3 refused the transfer ($status ${code:-error})." ;;
  esac
}

# A zip holding this file at its root is a directory upload, which download
# unpacks; anything else is a single file, written as is.
# shellcheck disable=SC2034 # used by the actions that source this file
MARKER=.zeroae-artifact-directory
