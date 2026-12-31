#!/bin/bash
# Exercise the signing preflight with a local zip and a stand-in for the GitHub CLI.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf 'draft bytes' > "$work/app.zip"
tag=v1.2.3
sha=$(git rev-parse --verify HEAD)
digest=$(shasum -a 256 "$work/app.zip" | cut -d ' ' -f 1)
export tag sha digest

cat > "$work/gh" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "$1 $2" in
    "api repos/talic/PrintGlance/commits/refs/tags/$tag")
        if [[ "$scenario" == moved ]]; then echo other; else echo "$sha"; fi ;;
    "run list")
        [[ "$*" == *"--repo talic/PrintGlance --workflow release.yml --event push --status success --branch $tag --commit $sha "* ]]
        [[ "$scenario" != missing ]] || exit 0
        echo 42
        if [[ "$scenario" == ambiguous ]]; then echo 43; fi ;;
    "run view")
        [[ "$*" == "run view 42 --repo talic/PrintGlance --log" ]]
        run=42
        case "$scenario" in
            wrong_commit) sha=other ;;
            wrong_tag) tag=v1.2.4 ;;
            wrong_run) run=43 ;;
            wrong_bytes) digest=other ;;
            expired) exit 1 ;;
        esac
        printf 'app\tUNKNOWN STEP\t2026-01-01T00:00:00Z printf PRINTGLANCE_ZIP_V1 ...\n'
        [[ "$scenario" != no_record ]] || exit 0
        printf 'app\tUNKNOWN STEP\t2026-01-01T00:00:01Z PRINTGLANCE_ZIP_V1 %s %s %s %s\n' "$tag" "$sha" "$run" "$digest"
        if [[ "$scenario" == duplicate ]]; then printf 'app\tStep\ttime PRINTGLANCE_ZIP_V1 duplicate\n'; fi ;;
    *) exit 1 ;;
esac
MOCK
chmod +x "$work/gh"
export PATH="$work:$PATH"
scenario=valid /bin/bash scripts/verify-draft.sh "$tag" "$work/app.zip"
for scenario in moved missing ambiguous wrong_commit wrong_tag wrong_run wrong_bytes expired no_record duplicate; do
    if scenario="$scenario" /bin/bash scripts/verify-draft.sh "$tag" "$work/app.zip" 2>/dev/null; then
        echo "Unexpectedly accepted $scenario" >&2
        exit 1
    fi
done
