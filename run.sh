#!/usr/bin/env bash
# TestAutomate regression — the GitHub Action's work (action.yml runs this).
#
# Starts a CI run (POST /ci/runs), polls it (GET /ci/runs/:id) until every test
# has a result, then writes the job summary, posts or updates one PR comment,
# and exits non-zero when the suite failed — which is what turns the check red
# and, with a branch rule, blocks the merge.
#
# Blast radius (TA_MODE=impact): the PR's changed files are sent along with the
# repo's .testautomate/surfaces.yml, and the server runs only the tests those
# changes can affect — against the PR's preview deploy when TA_PREVIEW_URL is
# set. TA_DRY_RUN=true only asks which tests would run (POST /ci/impact).
#
# Runs anywhere with bash, curl and jq. Outside GitHub it skips the PR comment
# and prints the summary, so it can be tried locally:
#   TA_API_URL=http://localhost:8989 TA_TOKEN=pl_… TA_APP=demoapp ./run.sh
#   TA_MODE=impact TA_CHANGES_FILE=files.json ... ./run.sh   # files.json: GitHub's PR files list
set -euo pipefail

api="${TA_API_URL:?api-url is required}"; api="${api%/}"
: "${TA_TOKEN:?token is required}" "${TA_APP:?app is required}"
timeout_min="${TA_TIMEOUT_MINUTES:-30}"
poll_s="${TA_POLL_SECONDS:-15}"
repo="${GITHUB_REPOSITORY:-}"
pr="${TA_PR:-}"
sha="${TA_SHA:-${GITHUB_SHA:-}}"
mode="${TA_MODE:-full}"
summary_file="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
max_files=300
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

out() { [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "$1" >>"$GITHUB_OUTPUT" || true; }

call() { # METHOD PATH [BODY-FILE] → response body; non-2xx fails with the server's message
  local res="$work/res" code
  code=$(curl -sS -o "$res" -w '%{http_code}' -X "$1" "$api$2" \
    -H "Authorization: Bearer $TA_TOKEN" -H "content-type: application/json" ${3:+--data-binary "@$3"}) || code=000
  if [[ "$code" != 2* ]]; then
    echo "::error::TestAutomate $1 $2 → HTTP $code: $(jq -r '.error // .' "$res" 2>/dev/null || cat "$res" 2>/dev/null || echo "no response from $api")" >&2
    return 1
  fi
  cat "$res"
}

case "$mode" in full|impact) ;; *) echo "::error::mode must be full or impact (got \"$mode\")"; exit 1 ;; esac

# ─── blast radius: what changed ──────────────────────────────────────
# The changed files as GitHub lists them ({filename, status, patch,
# previous_filename}), patches trimmed. Empty output = couldn't tell.
changed_files() {
  local raw="$work/files.json"
  if [[ -n "${TA_CHANGES_FILE:-}" ]]; then
    cp "$TA_CHANGES_FILE" "$raw"
  elif [[ -n "$pr" && -n "$repo" ]]; then
    gh api "repos/$repo/pulls/$pr/files?per_page=100" --paginate --jq '.[]' >"$raw.lines" 2>/dev/null || return 0
    jq -s '.' "$raw.lines" >"$raw"
  elif [[ -n "$repo" && -n "${GITHUB_EVENT_PATH:-}" && -f "$GITHUB_EVENT_PATH" ]]; then
    # A push: compare with the commit before it.
    local before
    before=$(jq -r '.before // ""' "$GITHUB_EVENT_PATH")
    [[ -z "$before" || "$before" =~ ^0+$ ]] && return 0
    gh api "repos/$repo/compare/$before...$sha" --jq '.files' >"$raw" 2>/dev/null || return 0
  else
    return 0
  fi
  jq --argjson max "$max_files" '
    (if type == "array" then . else (.files // []) end) as $all
    | { files: [ $all[:($max + 1)][] | {filename, status, previous_filename, patch: ((.patch // "")[0:2000])} ],
        truncated: (($all | length) > $max) }' "$raw"
}

# Kept in files, not shell arguments: a diff can be far bigger than the
# 128 KB a single argument may be.
echo "null" >"$work/changes.json"
: >"$work/surfaces.yml"
if [[ "$mode" == "impact" ]]; then
  changed_files >"$work/changes.json" || true
  if [[ ! -s "$work/changes.json" ]]; then
    echo "::warning::Couldn't list the changed files (no pull request or push range) — running the whole suite."
    mode="full"
    echo "null" >"$work/changes.json"
  else
    echo "Changed files: $(jq -r '"\(.files | length)\(if .truncated then " (more than '"$max_files"')" else "" end)"' "$work/changes.json")"
  fi
  sf="${TA_SURFACES_FILE:-.testautomate/surfaces.yml}"
  if [[ -f "$sf" ]]; then
    cp "$sf" "$work/surfaces.yml"
    echo "Surface map: $sf"
  else
    echo "No $sf — every changed file is mapped by TestAutomate's model."
  fi
fi

jq -n --arg app "$TA_APP" --arg tests "${TA_TESTS:-}" --arg repo "$repo" \
  --arg sha "$sha" --arg ref "${GITHUB_REF:-}" --arg pr "$pr" --arg mode "$mode" \
  --arg preview "${TA_PREVIEW_URL:-}" --arg fallback "${TA_FALLBACK:-}" \
  --rawfile surfaces "$work/surfaces.yml" --slurpfile changesf "$work/changes.json" '
  $changesf[0] as $changes
  | {app: $app, repo: $repo, sha: $sha, ref: $ref, mode: $mode}
  + (if $pr == "" then {} else {pr: ($pr | tonumber)} end)
  + (if $tests == "" then {} else {tests: ($tests | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))} end)
  + (if $preview == "" then {} else {baseUrl: $preview} end)
  + (if $mode == "impact" then {changes: $changes}
       + (if $surfaces == "" then {} else {surfaceMap: $surfaces} end)
       + (if $fallback == "" then {} else {fallback: $fallback} end)
     else {} end)' >"$work/body.json"

# How the "why" of a test reads in the report.
why_jq='
  def cell: tostring | gsub("\\|"; "\\|") | gsub("[\r\n]+"; " ");
  def why: if (.why // []) == [] then ""
    else [ .why[] | if .link == "always_run" then "always runs"
                    elif .link == "fallback" then "fallback"
                    else "\(.surface) ← \((.files // [])[0] // "")\(if (.files // []) | length > 1 then " +\((.files | length) - 1)" else "" end)" end ]
         | unique | join("; ") end;'

# ─── dry run: which tests would run ──────────────────────────────────
if [[ "${TA_DRY_RUN:-false}" == "true" ]]; then
  if [[ "$mode" != "impact" ]]; then echo "::error::dry-run needs mode: impact"; exit 1; fi
  plan=$(call POST /ci/impact "$work/body.json")
  out "selected-tests=$(jq -r '[.impact.selected[].id] | join(",")' <<<"$plan")"
  jq -r "$why_jq"'
    .impact as $i
    | [ "### TestAutomate · \(.app) — blast radius (dry run)",
        $i.reason,
        (if ($i.surfaces | length) > 0 then "\n**Surfaces:** " + ([$i.surfaces[] | "\(.name) (\(.mapping)\(if .mapping == "llm" then ", \(.confidence * 100 | floor)%" else "" end))"] | join(" · ")) else empty end),
        (if ($i.unmapped | length) > 0 then "\n**Unmapped:** " + ($i.unmapped | map("`\(.)`") | join(", ")) else empty end),
        (if ($i.selected | length) > 0 then "\n| Test | Why |\n|---|---|\n" + ([ $i.selected[] | "| \(.name | cell) | \(why | cell) |" ] | join("\n")) else empty end)
      ] | join("\n")' <<<"$plan" >>"$summary_file"
  exit 0
fi

# ─── run ─────────────────────────────────────────────────────────────
result=$(call POST /ci/runs "$work/body.json")
id=$(jq -r .id <<<"$result")
echo "TestAutomate run $id: $(jq -r .message <<<"$result")"
out "run-id=$id"
out "selected-tests=$(jq -r '[.tests[]?.id] | join(",")' <<<"$result")"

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
out "verdict=$verdict"

case "$verdict" in
  pass) headline="✅ Passed" ;;
  fail) headline="❌ Failed" ;;
  *) headline="⚠️ Blocked" ;;
esac
reason=$(jq -r '.reason // ""' <<<"$result")
$timed_out && reason="still running after ${timeout_min} minutes — see the Regression page"
marker="<!-- testautomate:${TA_APP} -->"
report=$(jq -r --arg marker "$marker" --arg headline "$headline" --arg reason "$reason" --arg sha "$sha" "$why_jq"'
  def icon: {passed: "✅", failed: "❌", blocked: "⚠️", skipped: "⏭️", not_run: "⚠️", pending: "⏳"}[.] // "•";
  def evidence: if .evidenceUrl then "[evidence](\(.evidenceUrl))" else "" end;
  (.impact // null) as $i
  | [ $marker,
    "### TestAutomate · \(.app) — \($headline)",
    "\($reason)\(if $sha != "" then " · commit `\($sha[0:7])`" else "" end)\(if .baseUrl then " · on \(.baseUrl)" else "" end)",
    "",
    "**\(.counts.passed)** passed · **\(.counts.failed)** failed · **\(.counts.blocked + .counts.notRun)** couldn’t be judged · \(.counts.skipped) skipped",
    (if $i then
      "\n**Blast radius:** \($i.reason)"
      + (if ($i.surfaces | length) > 0 then "\n\n" + ([ $i.surfaces[] | "- **\(.name)** ← \(.files[0:3] | map("`\(.)`") | join(", "))\(if (.files | length) > 3 then " +\((.files | length) - 3) more" else "" end) _(\(if .mapping == "llm" then "AI, \(.confidence * 100 | floor)%" else .mapping end))_\(if .tests == 0 then " — ⚠️ no test covers this" else "" end)" ] | join("\n")) else "" end)
      + (if ($i.unmapped | length) > 0 then "\n\nCouldn’t map: " + ($i.unmapped[0:10] | map("`\(.)`") | join(", ")) + (if ($i.unmapped | length) > 10 then " +\(($i.unmapped | length) - 10) more" else "" end) else "" end)
     else empty end),
    (if (.skippedForApproval | length) > 0 then "\n\(.skippedForApproval | length) test(s) left out: they need a person’s approval first." else empty end),
    (if (.tests | length) > 0 then
      "\n| | Test | Details |\(if $i then " Why |" else "" end) Evidence |\n|---|---|---|\(if $i then "---|" else "" end)---|\n" +
      ([ .tests | sort_by({failed: 0, blocked: 1, not_run: 2, pending: 3, skipped: 4, passed: 5}[.outcome] // 9)[]
         | "| \(.outcome | icon) | \(.name | cell) | \((if .selfReported then "_self-reported_ " else "" end) + (.reason // "") | cell) |\(if $i then " \(why | cell) |" else "" end) \(evidence) |" ] | join("\n"))
     else empty end)
  ] | join("\n")' <<<"$result")

printf '%s\n' "$report" >>"$summary_file"

if [[ "${TA_COMMENT:-true}" == "true" && -n "$pr" && -n "$repo" && -n "${GH_TOKEN:-}" ]]; then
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
  echo "::error::TestAutomate: $reason"; exit 1
fi
if [[ "$verdict" == "blocked" ]]; then
  if [[ "${TA_FAIL_ON_BLOCKED:-false}" == "true" ]]; then echo "::error::TestAutomate: $reason"; exit 1; fi
  echo "::warning::TestAutomate: $reason"
fi
