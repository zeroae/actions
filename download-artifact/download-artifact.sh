#!/usr/bin/env bash
# Downloads one artifact of this run from the CI runners' artifact store:
# a directory is unpacked into path, a single file is written to path/<name>.
# Inputs: INPUT_NAME, INPUT_PATH, INPUT_ROLE_ARN, INPUT_FUNCTION_NAME, INPUT_REGION.
ACTION_TITLE=download-artifact
# shellcheck source=lib/artifact.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/artifact.sh"

name=${INPUT_NAME:?}
path=${INPUT_PATH:-${GITHUB_WORKSPACE:-.}}

assume_role
# shellcheck disable=SC2016 # $token and $name are jq variables
broker '{op: "download", token: $token, name: $name}' --arg name "$name"
transfer -X GET

mkdir -p "$path"
path=$(cd "$path" && pwd)
if unzip -Z1 "$work/s3.out" "$MARKER" >/dev/null 2>&1; then
  unzip -oq "$work/s3.out" -x "$MARKER" -d "$path" || die "could not unzip $name into $path"
else
  mv "$work/s3.out" "$path/$name"
fi

key=$(jq -r .key "$work/response.json")
attempt=$(jq -r .attempt "$work/response.json")
echo "Fetched $key into $path"
{ echo "path=$path"; echo "attempt=$attempt"; } >>"$GITHUB_OUTPUT"
