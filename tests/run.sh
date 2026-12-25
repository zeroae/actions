#!/usr/bin/env bash
# Runs each action's script end to end, as its action.yml step does, with the
# fake aws and curl from tests/fakes first on PATH. Asserts only what a
# workflow author sees: outputs, files on disk, the exit status and the log.
#
#   tests/run.sh            all tests
#   tests/run.sh upload     tests whose name contains "upload"
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FILTER=${1:-}
passed=0 failed=0

# A fresh job: a workspace, the runner's files, and a token endpoint.
setup() {
  T=$(mktemp -d) SERVER=
  export FAKE_DIR=$T/fake FAKE_LOG=$T/fake/log
  mkdir -p "$FAKE_DIR" "$T/workspace" "$T/temp"
  : >"$FAKE_LOG"
  export GITHUB_WORKSPACE=$T/workspace RUNNER_TEMP=$T/temp
  export GITHUB_OUTPUT=$T/output GITHUB_ENV=$T/env GITHUB_RUN_ID=456
  : >"$GITHUB_OUTPUT"; : >"$GITHUB_ENV"
  export ACTIONS_ID_TOKEN_REQUEST_URL='https://token.example/?api-version=2.0'
  export ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token
  export INPUT_ROLE_ARN=arn:aws:iam::111122223333:role/PowerUserPB-test-artifact
  export INPUT_FUNCTION_NAME=test-artifact-broker INPUT_REGION=eu-west-1
  unset LIMIT FAKE_BROKER_RESPONSE FAKE_STS_ERROR FAKE_S3_STATUS FAKE_S3_BODY FAKE_ATTEMPT INPUT_NAME INPUT_PATH
  cd "$GITHUB_WORKSPACE" || exit 1
}

# run <action>: runs the action's script; sets STATUS and LOG. After $LIMIT
# seconds it is stopped, with the status 124.
run() {
  LOG=$(PATH="$ROOT/tests/fakes:$PATH" timeout "${LIMIT:-300}" bash "$ROOT/$1/$1.sh" 2>&1)
  STATUS=$?
}

# token_server <answer...>: the job's token endpoint is now a real server that
# gives these answers in turn, and then the last one again.
token_server() {
  local port='' tries=0
  : >"$T/requests"
  python3 "$ROOT/tests/token-server.py" "$@" >>"$T/requests" &
  SERVER=$!
  until port=$(sed -n 's/^port //p' "$T/requests") && [[ -n $port ]]; do
    ((++tries < 100)) || { LOG='' fail "the token server did not start"; return; }
    sleep 0.1
  done
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$port/?api-version=2.0"
  export no_proxy=127.0.0.1
}

output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }

# shellcheck disable=SC2001 # prefixes every line
fail() { echo "    $*"; echo "    --- log:"; sed 's/^/    | /' <<<"$LOG"; return 1; }
expect_status() { [[ $STATUS == "$1" ]] || fail "exit status $STATUS, expected $1"; }
expect_log() { grep -qF -- "$1" <<<"$LOG" || fail "log lacks: $1"; }
expect_eq() { [[ $1 == "$2" ]] || fail "got '$1', expected '$2'"; }

# ---- upload ----------------------------------------------------------------

test_upload_a_file() {
  printf 'binary' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0 || return
  expect_eq "$(cat "$FAKE_DIR/s3")" binary || return
  expect_eq "$(output key)" 123/456/1/app || return
  expect_eq "$(output size)" 6
}

test_upload_a_directory_reports_the_zip_size() {
  mkdir dist && printf 'hello' >dist/a.txt
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact
  expect_status 0 || return
  expect_eq "$(output key)" 123/456/1/dist || return
  expect_eq "$(output size)" "$(stat -c %s "$FAKE_DIR/s3")" || return
  expect_eq "$(jq .size "$FAKE_DIR/request.json")" "$(output size)"
}

test_upload_sends_the_signed_headers_with_the_put() {
  printf 'binary' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0 || return
  grep -q "If-None-Match:\\\\ \\\\\*" "$FAKE_LOG" || fail "PUT lacks If-None-Match: *" || return
  grep -q "Content-Length:\\\\ 6" "$FAKE_LOG" || fail "PUT lacks Content-Length: 6"
}

test_upload_of_a_missing_path_fails() {
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact
  expect_status 1 || return
  expect_log "::error title=upload-artifact::path dist matches no file or directory" || return
  [[ ! -s $FAKE_LOG ]] || fail "it called out before failing"
}

test_upload_of_an_empty_directory_fails() {
  mkdir dist
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact
  expect_status 1 || return
  expect_log "directory dist holds no files"
}

test_upload_of_a_file_over_5_gib_fails_before_any_call() {
  truncate -s $((5 * 1024 * 1024 * 1024 + 1)) big
  INPUT_NAME=big INPUT_PATH=big run upload-artifact
  expect_status 1 || return
  expect_log "big is 5368709121 bytes; the artifact store takes at most 5 GiB" || return
  [[ ! -s $FAKE_LOG ]] || fail "it called out before failing"
}

test_upload_of_a_file_named_other_than_the_artifact_fails() {
  mkdir out && printf 'x' >out/app
  INPUT_NAME=bin INPUT_PATH=out/app run upload-artifact
  expect_status 1 || return
  expect_log "the file out/app would come back as bin. Name the artifact 'app', or upload its directory."
}

test_upload_without_id_token_permission_names_the_permission() {
  printf 'x' >app
  unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 1 || return
  expect_log "Add 'permissions: id-token: write' to the job"
}

test_upload_shows_each_broker_refusal_in_one_line() {
  printf 'x' >app
  local code
  for code in bad_name too_large exists not_found bad_token wrong_org public_repo; do
    : >"$GITHUB_OUTPUT"
    FAKE_BROKER_RESPONSE="{\"error\":\"$code\",\"message\":\"why $code\"}" INPUT_NAME=app INPUT_PATH=app run upload-artifact
    expect_status 1 || return
    expect_log "::error title=upload-artifact::the artifact store refused ($code): why $code" || return
    expect_eq "$(grep -c '::error' <<<"$LOG")" 1 || return
    expect_eq "$(output key)" ""  || return
  done
}

test_upload_outside_the_vpc_says_ci_runners_only() {
  printf 'x' >app
  export FAKE_S3_STATUS=403 FAKE_S3_BODY='<?xml version="1.0"?><Error><Code>AccessDenied</Code><Message>Access Denied</Message></Error>'
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 1 || return
  expect_log "S3 refused the transfer (403 AccessDenied). The artifact store works only from the CI runners"
}

test_upload_that_loses_a_race_says_so() {
  printf 'x' >app
  export FAKE_S3_STATUS=412 FAKE_S3_BODY='<Error><Code>PreconditionFailed</Code></Error>'
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 1 || return
  expect_log "412 PreconditionFailed): another job of this run attempt saved an artifact with this name first"
}

test_upload_asks_again_when_the_token_service_fails() {
  printf 'binary' >app
  token_server 503 200 half 200 || return
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0 || return
  expect_eq "$(cat "$FAKE_DIR/s3")" binary || return
  expect_eq "$(jq -r .token "$FAKE_DIR/request.json")" token-for-test-artifacts || return
  expect_eq "$(cut -d' ' -f1 "$T/requests" | tr '\n' ' ')" "port 503 200 half 200 "
}

test_upload_gives_up_within_two_minutes_when_the_token_service_never_answers() {
  printf 'binary' >app
  token_server hang || return
  LIMIT=120 INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 1 || return
  expect_log "::error title=upload-artifact::the OIDC token request for audience sts.amazonaws.com failed"
}

test_upload_uses_the_overridden_role_function_and_region() {
  printf 'x' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0 || return
  grep -q -- "--role-arn arn:aws:iam::111122223333:role/PowerUserPB-test-artifact" "$FAKE_LOG" || fail "role not used" || return
  grep -q -- "--function-name test-artifact-broker" "$FAKE_LOG" || fail "function not used" || return
  grep -q -- "audience=test-artifacts" "$FAKE_LOG" || fail "broker audience not derived" || return
  grep -q -- "--region eu-west-1" "$FAKE_LOG" || fail "region not used"
}

test_upload_keeps_the_credentials_out_of_the_job() {
  printf 'x' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0 || return
  grep -q 'lambda invoke' "$FAKE_LOG" && grep -q 'AWS_ACCESS_KEY_ID=ASIAFAKE' "$FAKE_LOG" || fail "broker not called with the role" || return
  ! grep -q AWS "$GITHUB_ENV" || fail "credentials exported to the job" || return
  ! grep -q 'ASIAFAKE\|secret\|session' <<<"$LOG$(cat "$GITHUB_OUTPUT")" || fail "credentials printed"
}

test_upload_from_a_job_with_an_empty_aws_profile_works() {
  printf 'x' >app
  AWS_PROFILE='' AWS_DEFAULT_PROFILE='' INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0
}

test_upload_of_a_symlinked_file_sends_the_target() {
  head -c 5000 /dev/zero >real && ln -s real app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0 || return
  expect_eq "$(output size)" 5000 || return
  expect_eq "$(stat -c %s "$FAKE_DIR/s3")" 5000
}

test_upload_of_a_path_with_glob_characters_works() {
  mkdir 'out{1}' && printf 'x' >'out{1}/app'
  INPUT_NAME=app INPUT_PATH='out{1}/app' run upload-artifact
  expect_status 0
}

test_upload_of_a_directory_holding_the_marker_name_fails() {
  mkdir dist && printf 'x' >dist/.zeroae-artifact-directory
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact
  expect_status 1 || return
  expect_log "dist/.zeroae-artifact-directory: that name is reserved"
}

test_upload_that_cannot_assume_the_role_says_why() {
  printf 'x' >app
  export FAKE_STS_ERROR='An error occurred (AccessDenied) when calling the AssumeRoleWithWebIdentity operation: Not authorized'
  INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 1 || return
  expect_log "::error title=upload-artifact::could not assume arn:aws:iam::111122223333:role/PowerUserPB-test-artifact: An error occurred (AccessDenied)"
}

test_upload_from_a_job_with_its_own_aws_endpoint_works() {
  printf 'x' >app
  AWS_ENDPOINT_URL=http://localhost:4566 INPUT_NAME=app INPUT_PATH=app run upload-artifact
  expect_status 0
}

test_upload_of_a_symlinked_directory_sends_its_files() {
  mkdir -p build/out && printf a >build/out/a.txt && ln -s build/out dist
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact
  expect_status 0 || return
  expect_eq "$(unzip -Z1 "$FAKE_DIR/s3" | LC_ALL=C sort | tr '\n' ' ')" ".zeroae-artifact-directory a.txt "
}

test_upload_of_a_directory_holding_a_dangling_marker_link_fails() {
  mkdir dist && printf a >dist/a.txt && ln -s nowhere dist/.zeroae-artifact-directory
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact
  expect_status 1 || return
  expect_log "that name is reserved"
}

test_upload_of_a_file_named_dash_sends_the_file() {
  printf 'dash' >./-
  INPUT_NAME=- INPUT_PATH=- run upload-artifact </dev/null
  expect_status 0 || return
  expect_eq "$(output size)" 4 || return
  expect_eq "$(cat "$FAKE_DIR/s3")" dash
}

test_upload_of_paths_starting_with_a_dash_sends_them() {
  printf 'v' >./-v && mkdir ./-x && printf a >./-x/a.txt
  INPUT_NAME=-v INPUT_PATH=-v run upload-artifact
  expect_status 0 || return
  expect_eq "$(cat "$FAKE_DIR/s3")" v || return
  INPUT_NAME=dash-dir INPUT_PATH=-x run upload-artifact
  expect_status 0 || return
  expect_eq "$(unzip -Z1 "$FAKE_DIR/s3" | LC_ALL=C sort | tr '\n' ' ')" ".zeroae-artifact-directory a.txt "
}

# ---- download --------------------------------------------------------------

test_download_a_file_into_the_workspace() {
  printf 'binary' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact; expect_status 0 || return
  rm app
  INPUT_NAME=app run download-artifact
  expect_status 0 || return
  expect_eq "$(cat app)" binary || return
  expect_eq "$(output path)" "$GITHUB_WORKSPACE" || return
  expect_eq "$(output attempt)" 1
}

test_download_a_directory_round_trips_its_relative_paths() {
  mkdir -p dist/sub && printf a >dist/a.txt && printf b >dist/sub/b.txt && printf h >dist/.hidden
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact; expect_status 0 || return
  INPUT_NAME=dist INPUT_PATH=out run download-artifact
  expect_status 0 || return
  expect_eq "$(cd out && find . -type f | LC_ALL=C sort | tr '\n' ' ')" "./.hidden ./a.txt ./sub/b.txt " || return
  expect_eq "$(cat out/sub/b.txt)" b || return
  expect_eq "$(output path)" "$GITHUB_WORKSPACE/out"
}

test_download_reports_the_attempt_the_broker_picked() {
  printf 'x' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact; expect_status 0 || return
  FAKE_ATTEMPT=2 INPUT_NAME=app INPUT_PATH=got run download-artifact
  expect_status 0 || return
  expect_eq "$(cat got/app)" x || return
  expect_eq "$(output attempt)" 2
}

test_download_of_a_missing_name_shows_the_refusal() {
  export FAKE_BROKER_RESPONSE='{"error":"not_found","message":"no artifact named app in attempts 1 to 2 of this run"}'
  INPUT_NAME=app run download-artifact
  expect_status 1 || return
  expect_log "::error title=download-artifact::the artifact store refused (not_found): no artifact named app in attempts 1 to 2 of this run"
}

test_download_of_a_file_over_a_directory_of_its_name_fails() {
  printf 'x' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact; expect_status 0 || return
  rm app && mkdir app
  INPUT_NAME=app run download-artifact
  expect_status 1 || return
  expect_log "::error title=download-artifact::$GITHUB_WORKSPACE/app is a directory" || return
  expect_eq "$(ls app)" ""
}

test_download_into_a_path_that_is_a_file_fails_with_an_error() {
  printf 'x' >app
  INPUT_NAME=app INPUT_PATH=app run upload-artifact; expect_status 0 || return
  INPUT_NAME=app INPUT_PATH=app run download-artifact
  expect_status 1 || return
  expect_log "::error title=download-artifact::could not create the directory app"
}

test_download_into_a_path_starting_with_a_dash() {
  mkdir dist && printf a >dist/a.txt
  INPUT_NAME=dist INPUT_PATH=dist run upload-artifact; expect_status 0 || return
  INPUT_NAME=dist INPUT_PATH=-x run download-artifact
  expect_status 0 || return
  expect_eq "$(cat ./-x/a.txt)" a || return
  expect_eq "$(output path)" "$GITHUB_WORKSPACE/-x"
}

# ---- runner ----------------------------------------------------------------

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  [[ -n $FILTER && $t != *"$FILTER"* ]] && continue
  setup
  if $t; then echo "ok   $t"; ((passed++)); else echo "FAIL $t"; ((failed++)); fi
  if [[ -n $SERVER ]]; then kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; fi
  rm -rf "$T"
done
echo "$passed passed, $failed failed"
((failed == 0))
