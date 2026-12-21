#!/usr/bin/env bash
# Downloads one artifact of this run from the CI runners' artifact store:
# a directory is unpacked into path, a single file is written to path/<name>.
# Inputs: INPUT_NAME, INPUT_PATH, INPUT_ROLE_ARN, INPUT_FUNCTION_NAME, INPUT_REGION.
ACTION_TITLE=download-artifact
# shellcheck source=lib/artifact.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/artifact.sh"

name=${INPUT_NAME:?}
path=${INPUT_PATH:-${GITHUB_WORKSPACE:-.}}
# A path starting with - would read as an option, or as $OLDPWD to cd.
if [[ $path == -* ]]; then path=./$path; fi

command -v unzip >/dev/null || die "download-artifact needs unzip on the runner"
mkdir -p "$path" 2>/dev/null || die "could not create the directory $path"
path=$(cd "$path" && pwd) || die "could not enter the directory $path"

assume_role
broker download "$name"
object=$work/object
transfer "$object" -X GET

if unzip -Z1 "$object" "$MARKER" >/dev/null 2>&1; then
  unzip -oq "$object" -x "$MARKER" -d "$path" || die "could not unzip $name into $path"
else
  [[ ! -d $path/$name ]] || die "$path/$name is a directory; the artifact $name is a single file"
  mv -T "$object" "$path/$name" || die "could not write $path/$name"
fi

key=$(jq -r .key <<<"$response")
attempt=$(jq -r .attempt <<<"$response")
echo "Fetched $key into $path"
{ echo "path=$path"; echo "attempt=$attempt"; } >>"$GITHUB_OUTPUT"
