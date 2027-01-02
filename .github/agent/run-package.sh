#!/usr/bin/env bash
# agent-run, job "implement", after Claude: package Claude's commits for the
# publish job. This runs on the runner Claude controlled, so nothing here is
# trusted: the publish job treats the result as data and validates it.
#
# Env: BRANCH, START_SHA, ISSUE + lib.sh requirements.
# Writes $RUNNER_TEMP/result/: result.bundle (Claude's commits on top of
# START_SHA, if any) or wrong-branch (the branch Claude left checked out).

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

out="$RUNNER_TEMP/result"
mkdir -p "$out"
: >"$out/packaged"

current=$(git rev-parse --abbrev-ref HEAD)
if [[ "$current" != "$BRANCH" ]]; then
  printf '%s' "$current" >"$out/wrong-branch"
  exit 0
fi

# Commit anything Claude left uncommitted.
git add -A
if ! git diff --cached --quiet; then
  git commit -q -m "chore(agent): uncommitted changes from agent run" -m "Refs #$ISSUE"
fi

if [[ "$(git rev-parse HEAD)" != "$START_SHA" ]]; then
  git bundle create -q "$out/result.bundle" "refs/heads/$BRANCH" "^$START_SHA"
fi
