#!/usr/bin/env bash
# Nightly report (last job of .github/workflows/nightly.yml): collect the
# summary.md of every job, write the run summary and, if anything failed,
# open an issue labelled "nightly" (or comment on the open one).
# usage: scripts/ci/report.sh <dir with the downloaded ci-* artifacts>
# env:   RESULTS (toJSON(needs)), RUN_URL, GH_TOKEN
set -uo pipefail
DIR=${1:?dir}
day=$(date -u +%Y-%m-%d)
body=$(mktemp)
{
  echo "Nightly run $day: $RUN_URL"
  echo
  # jobs that ended without a summary (build failure, timeout, cancelled)
  echo "$RESULTS" | python3 -c '
import json, sys
bad = [k + ": " + v["result"] for k, v in json.load(sys.stdin).items() if v["result"] != "success"]
print("Jobs not successful: " + (", ".join(bad) if bad else "none"))'
  echo
  for f in "$DIR"/*/*/summary.md; do
    [ -f "$f" ] || continue
    echo "### $(basename "$(dirname "$f")")"
    cat "$f"
    echo
  done
  cat <<'EOF'
### Reproduce
Logs, failing programs and their `.cmd` files are in the run's `ci-*`
artifacts.  Locally: `scripts/ci/run.sh <job> <args>` with
`SEED_BASE=<seed from the summary>`, or the repro command of the failing
seed (`build/ci/<job>/fuzz/fail/*.cmd`, `build/ci/<job>/stress/fail.txt`).
EOF
} > "$body"
cat "$body" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

failed=0
grep -q ':x:' "$body" && failed=1
grep -q '^Jobs not successful: none' "$body" || failed=1
if [ $failed = 0 ]; then echo "nightly clean"; exit 0; fi

gh label create nightly --color B60205 --description "nightly verification failure" 2>/dev/null || true
open=$(gh issue list --label nightly --state open --json number --jq '.[0].number')
if [ -n "$open" ]; then
  gh issue comment "$open" --body-file "$body"
else
  gh issue create --label nightly --title "Nightly verification failure ($day)" --body-file "$body"
fi
exit 1
