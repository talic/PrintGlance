#!/bin/bash
# A GitHub draft asset can be replaced. Match it to the tagged build before unpacking it.
set -euo pipefail
tag=$1
zip=$2
repo=talic/PrintGlance

fail() {
    echo "Cannot verify $tag. $1" >&2
    exit 1
}

[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Expected vX.Y.Z."
sha=$(git rev-parse --verify HEAD)
remote=$(gh api "repos/$repo/commits/refs/tags/$tag" --jq .sha)
[[ "$remote" == "$sha" ]] || fail "Check out the commit tagged on GitHub."

run=$(gh run list --repo "$repo" --workflow release.yml --event push --status success \
    --branch "$tag" --commit "$sha" --limit 2 --json databaseId --jq '.[].databaseId')
[[ "$run" =~ ^[0-9]+$ ]] || fail "Expected one successful Release run for the tag and commit."

# gh prefixes each log line with the job, step and timestamp. Step names can be UNKNOWN STEP.
# Match only the emitted line, never the shell command shown in the log.
record=$(gh run view "$run" --repo "$repo" --log | awk -F '\t' '
    $1 == "app" && NF == 3 {
        sub(/^[^ ]+ /, "", $3)
        if ($3 ~ /^PRINTGLANCE_ZIP_V1 /) print $3
    }')
digest=$(shasum -a 256 "$zip")
[[ "$record" == "PRINTGLANCE_ZIP_V1 $tag $sha $run ${digest%% *}" ]] ||
    fail "The draft zip does not match a unique build record in Release run $run."
echo "Verified $tag against Release run $run at $sha."
