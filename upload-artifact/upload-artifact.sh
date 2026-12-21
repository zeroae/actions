#!/usr/bin/env bash
# Uploads one file or one directory to the CI runners' artifact store.
# Inputs: INPUT_NAME, INPUT_PATH, INPUT_ROLE_ARN, INPUT_FUNCTION_NAME, INPUT_REGION.
ACTION_TITLE=upload-artifact
# shellcheck source=lib/artifact.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/artifact.sh"

MAX_SIZE=$((5 * 1024 * 1024 * 1024)) # 5 GiB: one PUT, no multipart

name=${INPUT_NAME:?} path=${INPUT_PATH:?}
# A path starting with - would read as an option, or as stdin or $OLDPWD.
if [[ $path == -* ]]; then path=./$path; fi

if [[ -d $path ]]; then
  # -H: a symlink to a directory is followed, like the -d test above.
  [[ -n $(find -H "$path" -mindepth 1 ! -type d -print -quit) ]] || die "directory $path holds no files"
  [[ ! -e $path/$MARKER && ! -L $path/$MARKER ]] || die "$path/$MARKER: that name is reserved for marking a directory upload"
  file=$work/artifact.zip
  touch "$work/$MARKER"
  (cd "$path" && zip -qr "$file" .) || die "could not zip $path"
  (cd "$work" && zip -q "$file" "$MARKER") || die "could not zip $path"
elif [[ -f $path ]]; then
  base=$(basename "$path")
  [[ $base == "$name" ]] ||
    die "the file $path would come back as $name. Name the artifact '$base', or upload its directory."
  file=$path
else
  die "path $path matches no file or directory"
fi

# -L: a symlink's size is its target's, which is what curl sends.
size=$(stat -L -c %s "$file") || die "could not read the size of $path"
((size <= MAX_SIZE)) || die "$path is $size bytes; the artifact store takes at most 5 GiB ($MAX_SIZE bytes)"

assume_role
broker upload "$name" "$size"

mapfile -t headers < <(jq -r '.headers // {} | to_entries[] | "-H", "\(.key): \(.value)"' <<<"$response")
transfer "$work/s3-error.xml" -X PUT -T "$file" "${headers[@]}"

key=$(jq -r .key <<<"$response")
echo "Saved $path as $key ($size bytes)"
{ echo "key=$key"; echo "size=$size"; } >>"$GITHUB_OUTPUT"
