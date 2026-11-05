#!/usr/bin/env bash
# Product Loop regression — the GitHub Action's work (action.yml runs this).
#
# Starts a CI run (POST /ci/runs), polls it (GET /ci/runs/:id) until every test
# has a result, then writes the job summary, posts or updates one PR comment,
# and exits non-zero when the suite failed — which is what turns the check red
# and, with a branch rule, blocks the merge.
#
# Runs anywhere with bash, curl and jq. Outside GitHub it skips the PR comment
# and prints the summary, so it can be tried locally:
#   PL_API_URL=http://localhost:8989 PL_TOKEN=pl_… PL_APP=demoapp ./run.sh
set -euo pipefail

api="${PL_API_URL:?api-url is required}"; api="${api%/}"
: "${PL_TOKEN:?token is required}" "${PL_APP:?app is required}"
timeout_min="${PL_TIMEOUT_MINUTES:-30}"
poll_s="${PL_POLL_SECONDS:-15}"
repo="${GITHUB_REPOSITORY:-}"
pr="${PL_PR:-}"
summary_file="${GITHUB_STEP_SUMMARY:-/dev/stdout}"

call() { # METHOD PATH [BODY] → response body; non-2xx fails with the server's message
  local out code
  out=$(mktemp)
  code=$(curl -sS -o "$out" -w '%{http_code}' -X "$1" "$api$2" \
    -H "Authorization: Bearer $PL_TOKEN" -H "content-type: application/json" ${3:+-d "$3"}) || code=000
  if [[ "$code" != 2* ]]; then
    echo "::error::Product Loop $1 $2 → HTTP $code: $(jq -r '.error // .' "$out" 2>/dev/null || cat "$out")" >&2
    rm -f "$out"; return 1
  fi
  cat "$out"; rm -f "$out"
}

body=$(jq -n --arg app "$PL_APP" --arg tests "${PL_TESTS:-}" --arg repo "$repo" \
  --arg sha "${PL_SHA:-${GITHUB_SHA:-}}" --arg ref "${GITHUB_REF:-}" --arg pr "$pr" '
  {app: $app, repo: $repo, sha: $sha, ref: $ref}
  + (if $pr == "" then {} else {pr: ($pr | tonumber)} end)
  + (if $tests == "" then {} else {tests: ($tests | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))} end)')

result=$(call POST /ci/runs "$body")
id=$(jq -r .id <<<"$result")
echo "Product Loop run $id: $(jq -r .message <<<"$result")"
[[ -n "${GITHUB_OUTPUT:-}" ]] && echo "run-id=$id" >>"$GITHUB_OUTPUT"

deadline=$(( $(date +%s) + timeout_min * 60 ))
timed_out=false
while [[ "$(jq -r .state <<<"$result")" != "finished" ]]; do
  if (( $(date +%s) >= deadline )); then timed_out=true; break; fi
  sleep "$poll_s"
  # A blip while polling shouldn't fail the job; the next poll retries.
  next=$(call GET "/ci/runs/$id") && result="$next" || true
  echo "  $(jq -r '"\(.counts.passed) passed · \(.counts.failed) failed · \(.counts.blocked) blocked · \(.counts.pending) to go"' <<<"$result")"
done

verdict=$(jq -r '.verdict // "blocked"' <<<"$result")
$timed_out && verdict="blocked"
[[ -n "${GITHUB_OUTPUT:-}" ]] && echo "verdict=$verdict" >>"$GITHUB_OUTPUT"

case "$verdict" in
  pass) headline="✅ Passed" ;;
  fail) headline="❌ Failed" ;;
  *) headline="⚠️ Blocked" ;;
esac
reason=$(jq -r '.reason // ""' <<<"$result")
$timed_out && reason="still running after ${timeout_min} minutes — see the Regression page"
marker="<!-- product-loop:${PL_APP} -->"
report=$(jq -r --arg marker "$marker" --arg headline "$headline" --arg reason "$reason" \
  --arg sha "${PL_SHA:-${GITHUB_SHA:-}}" '
  def cell: tostring | gsub("\\|"; "\\|") | gsub("[\r\n]+"; " ");
  def icon: {passed: "✅", failed: "❌", blocked: "⚠️", skipped: "⏭️", not_run: "⚠️", pending: "⏳"}[.] // "•";
  [ $marker,
    "### Product Loop · \(.app) — \($headline)",
    "\($reason)\(if $sha != "" then " · commit `\($sha[0:7])`" else "" end)",
    "",
    "**\(.counts.passed)** passed · **\(.counts.failed)** failed · **\(.counts.blocked + .counts.notRun)** couldn’t be judged · \(.counts.skipped) skipped",
    (if (.skippedForApproval | length) > 0 then "\n\(.skippedForApproval | length) test(s) left out: they need a person’s approval first." else empty end),
    (if (.tests | length) > 0 then
      "\n| | Test | Details |\n|---|---|---|\n" +
      ([ .tests | sort_by({failed: 0, blocked: 1, not_run: 2, pending: 3, skipped: 4, passed: 5}[.outcome] // 9)[]
         | "| \(.outcome | icon) | \(.name | cell) | \((if .selfReported then "_self-reported_ " else "" end) + (.reason // "") | cell) |" ] | join("\n"))
     else empty end)
  ] | join("\n")' <<<"$result")

printf '%s\n' "$report" >>"$summary_file"

if [[ "${PL_COMMENT:-true}" == "true" && -n "$pr" && -n "$repo" && -n "${GH_TOKEN:-}" ]]; then
  # One comment per app, updated on every push rather than piling up.
  existing=$(gh api "repos/$repo/issues/$pr/comments" --paginate \
    --jq ".[] | select(.body | startswith(\"$marker\")) | .id" 2>/dev/null | head -1 || true)
  if [[ -n "$existing" ]]; then
    gh api -X PATCH "repos/$repo/issues/comments/$existing" -f body="$report" >/dev/null \
      || echo "::warning::Couldn't update the PR comment (the workflow needs 'pull-requests: write')."
  else
    gh api "repos/$repo/issues/$pr/comments" -f body="$report" >/dev/null \
      || echo "::warning::Couldn't comment on the PR (the workflow needs 'pull-requests: write')."
  fi
fi

if [[ "$verdict" == "fail" ]]; then
  echo "::error::Product Loop: $reason"; exit 1
fi
if [[ "$verdict" == "blocked" ]]; then
  if [[ "${PL_FAIL_ON_BLOCKED:-false}" == "true" ]]; then echo "::error::Product Loop: $reason"; exit 1; fi
  echo "::warning::Product Loop: $reason"
fi
