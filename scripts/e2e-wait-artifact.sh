#!/usr/bin/env bash
# e2e-wait-artifact.sh <artifact> <folder> <other job>: wait for another job of
# this workflow run to upload an artifact, then unpack it as <folder>, which
# appears only once complete. Gives up when that job ends without it.
# Needs GH_TOKEN with `actions: read`.
set -euo pipefail

NAME=$1 INTO=$2 PEER=$3
API="$GITHUB_API_URL/repos/$GITHUB_REPOSITORY"
# On standard input, so that the token is in no process list.
get() { curl -fsSL --retry 3 -K - "$@" <<< "header = \"Authorization: Bearer $GH_TOKEN\""; }

url="" over=0
until [ -n "$url" ]; do
    [ "$over" = 0 ] || { echo "::error::$PEER ended without sending $NAME"; exit 1; }
    # Asked before looking, so that one sent just before the end is not missed.
    ended="$(get "$API/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=100" \
        | jq -r --arg job "$PEER" '.jobs[] | select(.name | startswith($job)) | .status' | tr -d '\r')" || ended=""
    [ "$ended" != completed ] || over=1
    url="$(get "$API/actions/runs/$GITHUB_RUN_ID/artifacts?name=$NAME" \
        | jq -r '.artifacts[0].archive_download_url // empty' | tr -d '\r')" || url=""
    [ -n "$url" ] || sleep 5
done
rm -rf "$INTO" "$INTO.part"
mkdir -p "$INTO.part"
get "$url" -o "$INTO.zip"
if command -v unzip > /dev/null; then
    unzip -q "$INTO.zip" -d "$INTO.part"
else # Git Bash has none, but Windows' own tar reads zip files.
    "$(cygpath "$SYSTEMROOT")/System32/tar.exe" -xf "$INTO.zip" -C "$INTO.part"
fi
mv "$INTO.part" "$INTO"
