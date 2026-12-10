#!/usr/bin/env bash
# Decide whether a workflow's scarce-runner jobs (macOS, Windows) run, and print run=true or run=false.
#
#   scope.sh <event> <ref> <default-branch> <base-sha>
#
# The merge queue tests the exact commit that lands, so:
#   pull_request            runs unless every changed file is one those jobs never read (INERT)
#   push to default branch  skips when every job named in CHECKS already passed on this commit, as it has for one the
#                           merge queue landed, and the cache key's inputs are unchanged; a commit that bypassed the
#                           queue runs, and so does one whose run has a new cache to save. With CHECKS empty it runs.
#   anything else (the merge queue, a manual run, another branch) always runs
# A base that cannot be diffed, or a check-run lookup that fails, runs the jobs. Reads the changed files from git, so
# HEAD must be checked out and <base-sha> fetched. The push rule reads GITHUB_REPOSITORY, GITHUB_SHA and GH_TOKEN.
set -euo pipefail

event="${1:?event}"
ref="${2:?ref}"
default_branch="${3:?default branch}"
base="${4:-}"

# Files the jobs never read.
inert="${INERT:?}"
# A change to the workflow or a local action can change the jobs themselves.
gating="${GATING:?}"
# Inputs of the cache key in the kotlin-toolchain-setup action.
cache_key='(^|/)(kotlin|project\.yaml|module\.yaml|[^/]*\.module-template\.yaml|libs\.versions\.toml|plugin\.yaml)$'

emit() {
  echo "run=$1"
  echo "scoped jobs: run=$1 ($2)" >&2
  exit 0
}

case "$event" in
  pull_request) ;;
  push)
    [ "$ref" = "refs/heads/$default_branch" ] || emit true "push to $ref"
    [ -n "${CHECKS//[[:space:]]/}" ] || emit true "push, and no checks to look up"
    ;;
  *) emit true "$event" ;;
esac

if [ -z "$base" ] || [ "$base" = 0000000000000000000000000000000000000000 ] || ! git cat-file -e "$base^{commit}" 2>/dev/null; then
  emit true "no base to diff against"
fi
# --no-renames lists a moved file under both paths, so moving code into docs/ does not read as a docs change.
# quotePath off keeps a non-ASCII path unquoted, so the patterns still match it.
changed="$(git -c core.quotePath=false diff --name-only --no-renames "$base" HEAD)"
[ -n "$changed" ] || emit true "no changed files"

has() { grep -Eq "$1" <<<"$changed"; }

# A passed run of each job on this exact commit. A skipped one does not count, or a push would vouch for itself.
tested() {
  local check name passed
  while IFS= read -r check; do
    [ -n "${check//[[:space:]]/}" ] || continue
    name=$(jq -rn --arg n "$check" '$n | @uri') || return 1
    passed=$(gh api "repos/${GITHUB_REPOSITORY:?}/commits/${GITHUB_SHA:?}/check-runs?check_name=$name&status=completed&per_page=100" \
      --jq '[.check_runs[] | select(.conclusion == "success" and .app.slug == "github-actions")] | length' 2>/dev/null) || return 1
    [ "$passed" -gt 0 ] 2>/dev/null || return 1
  done <<<"$CHECKS"
}

case "$event" in
  pull_request)
    read_by_jobs="$(grep -Ev "$inert" <<<"$changed" || true)"
    if [ -n "$read_by_jobs" ] || has "$gating"; then
      emit true "the pull request changes files the jobs read"
    fi
    emit false "the merge queue runs them"
    ;;
  push)
    if has "$cache_key" || has "$gating"; then
      emit true "the cache key or the workflow changed"
    fi
    if tested; then
      emit false "the jobs passed on this commit"
    fi
    emit true "the jobs have not all passed on this commit"
    ;;
esac
