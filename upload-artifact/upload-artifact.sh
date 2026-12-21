#!/usr/bin/env bash
# Uploads one file or one directory to the CI runners' artifact store.
# Inputs: INPUT_NAME, INPUT_PATH, INPUT_ROLE_ARN, INPUT_FUNCTION_NAME, INPUT_REGION.
ACTION_TITLE=upload-artifact
# shellcheck source=lib/artifact.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/artifact.sh"

MAX_SIZE=$((5 * 1024 * 1024 * 1024)) # 5 GiB: one PUT, no multipart

name=${INPUT_NAME:?} path=${INPUT_PATH:?}

if [[ -d $path ]]; then
  [[ -n $(find "$path" -mindepth 1 ! -type d -print -quit) ]] || die "directory $path holds no files"
  file=$work/artifact.zip
  touch "$work/$MARKER"
  (cd "$path" && zip -qr "$file" .) || die "could not zip $path"
  (cd "$work" && zip -q "$file" "$MARKER")
elif [[ -f $path ]]; then
  base=$(basename "$path")
  [[ $base == "$name" ]] ||
    die "the file $path would come back as $name. Name the artifact '$base', or upload its directory."
  file=$path
else
  die "path $path matches no file or directory"
fi

size=$(stat -c %s "$file")
((size <= MAX_SIZE)) || die "$path is $size bytes; the artifact store takes at most 5 GiB ($MAX_SIZE bytes)"

assume_role
# shellcheck disable=SC2016 # $token and $name are jq variables
broker '{op: "upload", token: $token, name: $name, size: $size}' --arg name "$name" --argjson size "$size"

mapfile -t headers < <(jq -r '.headers // {} | to_entries[] | "-H", "\(.key): \(.value)"' "$work/response.json")
transfer -X PUT -T "$file" "${headers[@]}"

key=$(jq -r .key "$work/response.json")
echo "Saved $path as $key ($size bytes)"
{ echo "key=$key"; echo "size=$size"; } >>"$GITHUB_OUTPUT"
