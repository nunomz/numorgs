#!/usr/bin/env bash
# Shared helpers for the agent pipeline (agent-*.yml). Sourced, not executed.
#
# Expects: GITHUB_REPOSITORY, and GH_TOKEN for gh calls. Telegram is optional:
# without TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID, notify() only logs.

set -euo pipefail

AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$AGENT_DIR/config.json"
REPO="${GITHUB_REPOSITORY:?}"
REPO_NAME="${REPO#*/}"
AGENT_BOT="nunomz-agent[bot]" # the App that writes for the pipeline
SERVER_URL="${GITHUB_SERVER_URL:-https://github.com}"

# Every gh call goes through here: GitHub sometimes answers with a passing error,
# and one of those once lost an issue. Only those are retried, never a refusal.
# Not for commands that read standard input: a second try would read nothing.
# Starting a workflow is retried only if GitHub cannot have received the request.
gh() {
  local try rc out err passing='HTTP 5[0-9][0-9]|timeout|timed out|connection (reset|refused)|error connecting|unexpected EOF|TLS handshake'
  [[ "$1 ${2:-}" == "workflow run" ]] && passing='connection refused|error connecting|no such host'
  err=$(mktemp)
  for try in 1 2 3; do
    rc=0
    out=$(command gh "$@" 2>"$err") || rc=$?
    if [[ $rc -eq 0 || $try -eq 3 ]] ||
      ! grep -qiE "$passing" "$err"; then
      break
    fi
    echo "gh failed (try $try), retrying: $(head -c 200 "$err")" >&2
    sleep $((try * 5))
  done
  cat "$err" >&2; rm -f "$err"
  [[ -z "$out" ]] || printf '%s\n' "$out"
  return "$rc"
}

cfg() { jq -r "$1" "$CONFIG"; }

issue_url() { echo "$SERVER_URL/$REPO/issues/$1"; }
pr_url() { echo "$SERVER_URL/$REPO/pull/$1"; }
run_url() { echo "$SERVER_URL/$REPO/actions/runs/${GITHUB_RUN_ID:-0}"; }

# notify "text" — Telegram message prefixed with the repo name. Never fails the job.
notify() {
  local text="[$REPO_NAME] $1"
  echo "notify: $text"
  if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
    echo "::warning::Telegram secrets not set; notification only logged."
    return 0
  fi
  # Telegram caps messages at 4096 characters.
  text="${text:0:4000}"
  curl -sS --fail-with-body --max-time 20 -o /dev/null \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${text}" \
    --data-urlencode "disable_web_page_preview=true" \
    || echo "::warning::Telegram notification failed."
}

add_labels() { # number label...
  local n=$1; shift
  local args=()
  for l in "$@"; do args+=(--add-label "$l"); done
  gh issue edit "$n" -R "$REPO" "${args[@]}" >/dev/null
}

remove_labels() { # number label... (ignores labels that are not present)
  local n=$1; shift
  local present
  present=$(gh issue view "$n" -R "$REPO" --json labels --jq '.labels[].name')
  for l in "$@"; do
    if grep -qxF "$l" <<<"$present"; then
      gh issue edit "$n" -R "$REPO" --remove-label "$l" >/dev/null
    fi
  done
}

has_label() { # number label
  gh issue view "$1" -R "$REPO" --json labels --jq '.labels[].name' | grep -qxF "$2"
}

comment() { # number body (issues and PRs share the comments API)
  gh issue comment "$1" -R "$REPO" --body "$2" >/dev/null
}

# Number of the open agent PR for a branch, or empty. A stranger's fork can use the
# same branch name, so those do not count.
pr_for_branch() {
  gh pr list -R "$REPO" --head "$1" --state open --json number,isCrossRepository \
    --jq '[.[] | select(.isCrossRepository == false)][0].number // empty'
}

# The issue an agent branch belongs to: agent/issue-42 -> 42.
issue_from_branch() {
  sed -n 's#^agent/issue-\([0-9][0-9]*\)$#\1#p' <<<"$1"
}

# git fetch for checkouts made with persist-credentials: false (private repos).
# Uses GH_TOKEN for this one command only; nothing is stored in .git/config.
git_fetch() { # refspec...
  local auth
  auth=$(printf 'x-access-token:%s' "${GH_TOKEN:?}" | base64 -w0)
  git -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $auth" \
    fetch -q --no-tags origin "$@"
}

dispatch_run() { # issue mode [pr] [reason]
  gh workflow run agent-run.yml -R "$REPO" --ref "$(cfg .base_branch)" \
    -f issue="$1" -f mode="$2" -f pr="${3:-}" -f reason="${4:-}"
}
