#!/usr/bin/env bash
# agent-gate: decides what happens to an agent PR once its checks settle.
#
#   all checks green + Codex approved + inside auto-merge scope -> squash-merge
#   all green but outside scope / on hold                       -> ping the owner
#   something failed, fix rounds left                           -> dispatch a Claude fix round
#   Codex rejected it                                           -> the same, without waiting for CI
#   a job never ran or lost its runner                          -> not a code failure: report it once and wait
#   something failed, no rounds left                            -> ping the owner
#
# Free private repos have no branch protection, so this script *is* the merge
# policy. Claude and Codex never hold a token that can merge.
#
# Env: BRANCH (agent/issue-N) or PR, HEAD_SHA (optional: the SHA that triggered
#      this run), GH_TOKEN (GitHub App token), READ_TOKEN (the job's GITHUB_TOKEN,
#      for check runs) + lib.sh requirements.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [[ -z "${PR:-}" ]]; then
  PR=$(pr_for_branch "$BRANCH")
  [[ -n "$PR" ]] || { echo "No open PR for $BRANCH."; exit 0; }
fi

# GitHub computes mergeability lazily; give it a moment after a push.
for _ in 1 2 3 4 5 6; do
  pr_json=$(gh pr view "$PR" -R "$REPO" --json number,title,headRefName,headRefOid,isDraft,labels,mergeable,additions,deletions,changedFiles,state,isCrossRepository)
  [[ "$(jq -r .mergeable <<<"$pr_json")" != UNKNOWN ]] && break
  sleep 5
done
[[ "$(jq -r .state <<<"$pr_json")" == OPEN ]] || { echo "PR #$PR is not open."; exit 0; }
# Agent PRs are always same-repo branches. A fork can name its branch agent/... too.
[[ "$(jq -r .isCrossRepository <<<"$pr_json")" == false ]] || { echo "PR #$PR comes from a fork; ignoring."; exit 0; }
sha=$(jq -r .headRefOid <<<"$pr_json")
branch=$(jq -r .headRefName <<<"$pr_json")
title=$(jq -r .title <<<"$pr_json")
issue=$(issue_from_branch "$branch")
[[ -n "$issue" ]] || { echo "PR #$PR is not an agent PR."; exit 0; }

if [[ -n "${HEAD_SHA:-}" && "$HEAD_SHA" != "$sha" ]]; then
  echo "Run was for $HEAD_SHA but the PR head is now $sha; a newer run will decide."; exit 0
fi

marker="<!-- agent-gate:$sha -->"
# Only what this gate wrote itself counts: its App's comments that begin with a marker.
# Anyone can comment on a public repo, and the App also posts text written by Claude.
comments=$(gh api "repos/$REPO/issues/$PR/comments" --paginate --jq \
  '.[] | select(.user.login == "'"$AGENT_BOT"'" and (.body | startswith("<!-- agent-gate"))) | .body | split("\n")[0:2] | join(" ") | gsub("\r"; "")')
if grep -qF "$marker" <<<"$comments"; then
  echo "Already decided for $sha."; exit 0
fi

# --- collect results for the head commit ---------------------------------------

# The App has no Checks permission; the job's read-only GITHUB_TOKEN does.
checks=$(GH_TOKEN="${READ_TOKEN:-$GH_TOKEN}" gh api "repos/$REPO/commits/$sha/check-runs?per_page=100" --paginate \
  --jq '.check_runs[] | select(.app.slug == "github-actions") | {id, name, status, conclusion, url: .html_url}' | jq -s .)
# The pipeline's own jobs are not results (the Codex verdict is a commit status).
checks=$(jq '[.[] | select(.name != "gate" and .name != "codex-review")]' <<<"$checks")

review=$(gh api "repos/$REPO/commits/$sha/statuses" --jq '[.[] | select(.context == "agent/codex-review")][0] // empty')
review_state=""
[[ -n "$review" ]] && review_state=$(jq -r '.state // empty' <<<"$review")
# A rejection already decides the outcome: the checks still to come (Unity builds
# wait for the night) cannot change it.
rejected=""
if [[ "$review_state" == failure ]]; then rejected=1; fi

pending=$(jq -r '[.[] | select(.status != "completed")] | length' <<<"$checks")
if [[ "$pending" -gt 0 && -z "$rejected" ]]; then
  echo "$pending check(s) still running; waiting."; exit 0
fi

missing=()
while IFS= read -r req; do
  [[ -z "$req" ]] && continue
  # Skipped is not passed: a build is skipped when the test job before it was lost.
  jq -e --arg n "$req" 'any(.[]; .name == $n and .conclusion != "skipped" and .conclusion != "neutral")' <<<"$checks" >/dev/null || missing+=("$req")
done < <(cfg '.required_checks[]')
if [[ ${#missing[@]} -gt 0 && -z "$rejected" ]]; then
  echo "Required check(s) not reported yet: ${missing[*]}; waiting."; exit 0
fi

# Jobs that never ran or lost their runner say nothing about the code.
infra=$(jq '[.[] | select(.conclusion == "cancelled" or .conclusion == "startup_failure" or .conclusion == "stale")]' <<<"$checks")
while IFS= read -r id; do
  [[ -z "$id" ]] && continue
  notes=$(GH_TOKEN="${READ_TOKEN:-$GH_TOKEN}" gh api "repos/$REPO/check-runs/$id/annotations" --jq '.[].message') || notes=""
  if grep -qiE 'lost communication|job was not started|was not acquired|received a shutdown signal' <<<"$notes"; then
    infra=$(jq --argjson id "$id" --argjson all "$checks" '. + [$all[] | select(.id == $id)]' <<<"$infra")
  fi
done < <(jq -r '.[] | select(.conclusion == "failure") | .id' <<<"$checks")
checks=$(jq --argjson infra "$infra" '. - $infra' <<<"$checks")

failed=$(jq -r '.[] | select(.status == "completed" and .conclusion != "success" and .conclusion != "skipped" and .conclusion != "neutral") | "- ❌ [\(.name)](\(.url)): \(.conclusion)"' <<<"$checks")

case "$review_state" in
  "" | pending)
    echo "Codex review not finished for $sha; waiting."; exit 0 ;;
  error)
    # Its own marker, so that a repeated review can still lead to a merge.
    error_marker="<!-- agent-gate-error:$sha -->"
    if grep -qF "$error_marker" <<<"$comments"; then echo "Still waiting for a review that runs."; exit 0; fi
    comment "$PR" "$error_marker
🤖 **Codex review could not run** for $sha, so this PR will not auto-merge. Comment \`/review\` to retry, or review it yourself."
    add_labels "$PR" agent:needs-human
    notify "⚠️ Codex review failed to run on PR #$PR (auth expired?). Needs you:
$(pr_url "$PR")"
    exit 0 ;;
  failure)
    failed+=$'\n'"- ❌ Codex requested changes (see the review comment above)" ;;
esac

mergeable=$(jq -r .mergeable <<<"$pr_json")
if [[ "$mergeable" == CONFLICTING ]]; then
  failed+=$'\n'"- ❌ Merge conflict with \`$(cfg .base_branch)\`: merge the base branch into this branch and resolve the conflicts (no force-push, no rebase)"
fi
failed=$(sed '/^$/d' <<<"$failed")

# --- a job did not really run: wait for its re-run -------------------------------

if [[ -z "$failed" && "$infra" != "[]" ]]; then
  infra_marker="<!-- agent-gate-infra:$sha -->"
  if grep -qF "$infra_marker" <<<"$comments"; then
    echo "Still waiting for a re-run of jobs that did not run."; exit 0
  fi
  names=$(jq -r '.[] | "- [\(.name)](\(.url)): \(.conclusion)"' <<<"$infra")
  comment "$PR" "$infra_marker
🤖 **These jobs did not run to the end, and it was not because of the code.** No fix round was used. I decide once they have been re-run:

$names"
  notify "⚠️ PR #$PR: jobs were cancelled or lost their runner, waiting for a re-run:
$names
$(pr_url "$PR")"
  exit 0
fi

# --- something failed: fix round or hand off -----------------------------------

if [[ -n "$failed" ]]; then
  max=$(cfg .max_auto_fix_rounds)
  rounds=$(grep -cF '<!-- agent-fix-round -->' <<<"$comments" || true)
  if [[ "$rounds" -lt "$max" ]]; then
    round=$((rounds + 1))
    add_labels "$issue" agent:working
    dispatch_run "$issue" fix "$PR" "Auto-fix round $round/$max. These failed on $sha:
$failed
Read the failing logs (gh run view <run-id> --log-failed) and the latest Codex review comment on the PR, then fix the causes."
    # Only now: a round that could not start must be tried again.
    comment "$PR" "$marker
<!-- agent-fix-round -->
🤖 **Auto-fix round $round/$max** for $sha:

$failed"
    notify "🔁 PR #$PR failed checks, auto-fix round $round/$max:
$failed
$(pr_url "$PR")"
  else
    comment "$PR" "$marker
🤖 **Still failing after $max auto-fix rounds.** Over to you:

$failed

Comment \`@claude …\` with guidance to try again."
    add_labels "$PR" agent:needs-human
    notify "🙋 PR #$PR still failing after $max fix rounds. Needs you:
$failed
$(pr_url "$PR")"
  fi
  exit 0
fi

# --- all green: merge or hand off ----------------------------------------------

reasons=()
[[ "$(cfg .automerge.enabled)" == true ]] || reasons+=("auto-merge is disabled for this repo")
[[ "$(jq -r .isDraft <<<"$pr_json")" == false ]] || reasons+=("the PR is a draft")
if jq -e '.labels | any(.name == "agent:hold")' <<<"$pr_json" >/dev/null; then reasons+=("it has the agent:hold label"); fi
[[ "$mergeable" == MERGEABLE ]] || reasons+=("GitHub reports mergeable=$mergeable")

lines=$(jq -r '.additions + .deletions' <<<"$pr_json")
files=$(jq -r .changedFiles <<<"$pr_json")
[[ "$lines" -le "$(cfg .automerge.max_changed_lines)" ]] || reasons+=("$lines changed lines (limit $(cfg .automerge.max_changed_lines))")
[[ "$files" -le "$(cfg .automerge.max_changed_files)" ]] || reasons+=("$files changed files (limit $(cfg .automerge.max_changed_files))")

# (Explicit if/fi: a trailing failed `&&` would make the loop, and with
# `set -e` the whole script, exit non-zero when nothing matches.)
# A rename counts for both names.
paths=$(gh api "repos/$REPO/pulls/$PR/files?per_page=100" --paginate --jq '.[] | .filename, (.previous_filename // empty)')
blocked=$(while IFS= read -r f; do
  while IFS= read -r re; do
    if [[ -n "$re" ]] && grep -qE -- "$re" <<<"$f"; then echo "$f"; break; fi
  done < <(cfg '.automerge.blocked_paths[]')
done <<<"$paths")
[[ -z "$blocked" ]] || reasons+=("it touches protected paths: $(paste -sd, <<<"$blocked")")

if [[ ${#reasons[@]} -eq 0 ]]; then
  if gh pr merge "$PR" -R "$REPO" --squash --delete-branch --match-head-commit "$sha"; then
    comment "$PR" "$marker
🤖 **Auto-merged**: CI green, Codex approved, inside the auto-merge scope."
    notify "✅ Merged PR #$PR: $title (closes #$issue)
$(pr_url "$PR")"
    exit 0
  fi
  reasons+=("the merge call failed (see the gate log)")
fi

why=$(printf -- '- %s\n' "${reasons[@]}")
comment "$PR" "$marker
🤖 **Ready for your review.** CI is green and Codex approved, but I did not auto-merge because:

$why"
add_labels "$PR" agent:needs-human
notify "👀 PR #$PR ready for your merge: $title
Not auto-merged because:
$why
$(pr_url "$PR")"
