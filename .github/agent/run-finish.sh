#!/usr/bin/env bash
# agent-run, job "publish": the only place that writes to GitHub on Claude's
# behalf. Claude runs in the separate implement job with a read-only token.
#
# Everything from the implement job is untrusted, its job outputs included: START_SHA,
# CLAUDE_CONCLUSION, STRUCTURED and RESULT_DIR. Where to push is worked out here.
#
# Env: ISSUE and MODE (from the dispatch), START_SHA, CLAUDE_CONCLUSION,
#      STRUCTURED (Claude's JSON result), RESULT_DIR (the implement job's
#      packaged result), GH_TOKEN (GitHub App token)
#      + lib.sh requirements.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ "$ISSUE" =~ ^[0-9]+$ ]] || { echo "::error::Bad issue number"; exit 1; }
[[ "${START_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || START_SHA=none
base=$(cfg .base_branch)
BRANCH="agent/issue-$ISSUE"
PR=$(pr_for_branch "$BRANCH")
out() { [[ -n "${STRUCTURED:-}" ]] && jq -r "$1 // empty" <<<"$STRUCTURED" 2>/dev/null || true; }

outcome=$(out .outcome)
summary=$(out .summary)
if [[ "${CLAUDE_CONCLUSION:-}" != success || -z "$outcome" ]]; then
  outcome=error
fi

fail() { # message
  remove_labels "$ISSUE" agent:working
  add_labels "$ISSUE" agent:failed
  comment "$ISSUE" "🤖 **Agent stopped.** $1

[Run log]($(run_url)) · Re-apply the \`agent\` label to retry."
  notify "❌ Agent stopped on #$ISSUE: $1
$(issue_url "$ISSUE")"
  exit 0
}

case "$outcome" in
  needs_info)
    questions=$(jq -r '(.questions // [])[] | "1. " + .' <<<"$STRUCTURED")
    remove_labels "$ISSUE" agent:working
    add_labels "$ISSUE" agent:needs-info
    comment "$ISSUE" "🤖 **I need some input before I continue.**

$summary

$questions

_Reply in a comment on this issue and I'll pick it back up automatically._"
    notify "❓ Claude has questions on #$ISSUE:

$questions

Answer here: $(issue_url "$ISSUE")"
    exit 0
    ;;
  blocked)
    fail "Claude reported it is blocked:

$summary"
    ;;
  error)
    fail "The Claude run failed or returned no result (conclusion: ${CLAUDE_CONCLUSION:-unknown})."
    ;;
  done) ;;
  *)
    fail "Unknown outcome '$outcome'."
    ;;
esac

# --- outcome: done -----------------------------------------------------------

# This job runs on a fresh runner from a checkout of the base branch. Claude's
# commits arrive as a git bundle (data, never executed) from the implement job.
# They are fetched into a private ref and pushed from there; the working tree is
# never switched to them, so no file Claude wrote is ever on disk here.

if [[ -f "$RESULT_DIR/wrong-branch" ]]; then
  fail "Claude left the repository on branch '$(head -c 200 "$RESULT_DIR/wrong-branch")' instead of '$BRANCH'."
fi
if [[ ! -s "$RESULT_DIR/result.bundle" ]]; then
  fail "Claude reported done but produced no commits.

$summary"
fi

git() { command git -c core.hooksPath=/dev/null "$@"; }

# The bundle's prerequisite is START_SHA: on an existing PR that is the branch head.
[[ -n "$PR" ]] && git_fetch "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"
git cat-file -e "$START_SHA^{commit}" 2>/dev/null \
  || fail "The starting commit $START_SHA is no longer available."
git fetch -q --no-tags "$RESULT_DIR/result.bundle" "+refs/heads/$BRANCH:refs/agent/result" \
  || fail "Claude's commits could not be read from the run's result bundle."
result=$(git rev-parse refs/agent/result)
git merge-base --is-ancestor "$START_SHA" "$result" \
  || fail "Claude's commits do not build on $START_SHA (history was rewritten)."

if [[ "$result" == "$START_SHA" ]]; then
  fail "Claude reported done but produced no commits.

$summary"
fi
if [[ -z "$PR" ]] && git diff --quiet "origin/$base" "$result"; then
  fail "Claude's commits leave the branch identical to $base.

$summary"
fi

remote="https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git"
if [[ -n "$PR" ]]; then
  git push -q "$remote" "$result:refs/heads/$BRANCH" \
    || fail "Pushing to $BRANCH failed (the branch moved during the run, or Claude touched .github/workflows, which the agent app cannot push)."
else
  # A fresh branch replaces any leftover branch of the same name without an open PR.
  git push -q --force "$remote" "$result:refs/heads/$BRANCH" \
    || fail "Pushing $BRANCH failed (the agent app cannot push changes to .github/workflows)."
fi

verification=$(out .verification)
remove_labels "$ISSUE" agent:working

if [[ -z "$PR" ]]; then
  title=$(out .pr_title)
  [[ -n "$title" ]] || title="Fix #$ISSUE"
  body="$summary

### Verification
${verification:-_Not reported._}

Closes #$ISSUE

---
🤖 Opened by the agent pipeline: Claude implements, Codex reviews, \`agent-gate\` merges when CI and review pass and the change is inside the auto-merge scope. Comment \`@claude …\` to request changes, \`/review\` to re-run Codex, or add \`agent:hold\` to stop auto-merge."
  PR=$(gh pr create -R "$REPO" --base "$base" --head "$BRANCH" --title "$title" --body "$body" | sed -n 's#.*/pull/\([0-9]*\)$#\1#p') || PR=""
  # GitHub may have created it even though the answer was an error.
  [[ -n "$PR" ]] || PR=$(pr_for_branch "$BRANCH")
  [[ -n "$PR" ]] || fail "The commits are on \`$BRANCH\`, but GitHub refused to open the pull request."
  notify "📬 PR #$PR opened for #$ISSUE: $title
$(pr_url "$PR")"
else
  remove_labels "$PR" agent:needs-human
  comment "$PR" "🤖 **Pushed an update** ($MODE).

$summary

### Verification
${verification:-_Not reported._}"
  notify "🔁 Claude pushed an update to PR #$PR
$(pr_url "$PR")"
fi
