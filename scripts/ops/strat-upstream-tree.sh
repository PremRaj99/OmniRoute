#!/usr/bin/env bash
set -euo pipefail

base=${1:?Pass the fork base commit}
upstream=${2:?Pass the original repository commit}

# The built-in Actions token may push application changes, but workflow updates
# require separate authorization. Keep the fork's existing workflow tree.
status=0
result=$(git merge-tree --write-tree --name-only --no-messages "$base" "$upstream") || status=$?
mapfile -t lines <<< "$result"
[[ ${lines[0]} =~ ^[0-9a-f]{40}$ ]]
if [[ $status -ne 0 ]]; then
  if [[ $status -ne 1 || ${#lines[@]} -lt 2 ]]; then
    printf '%s\n' "$result" >&2
    exit 1
  fi
  for conflict in "${lines[@]:1}"; do
    if [[ "$conflict" != .github/workflows/* ]]; then
      printf 'Upstream merge conflict: %s\n' "$conflict" >&2
      exit 1
    fi
  done
fi

# A temporary index leaves the working tree and the caller's index untouched.
index_dir=$(mktemp -d)
trap 'rm -rf -- "$index_dir"' EXIT
export GIT_INDEX_FILE="$index_dir/index"
git read-tree "${lines[0]}"
git restore --source="$base" --staged -- .github/workflows
tree=$(git write-tree)

# The sync itself and the VM updater must survive every upstream merge.
git diff --exit-code "$base" "$tree" -- \
  .github/workflows \
  scripts/ops/strat-upstream-tree.sh \
  scripts/ops/strat-gcp-update.sh \
  scripts/ops/strat-gcp-update.service \
  scripts/ops/strat-gcp-update.timer >&2
printf '%s\n' "$tree"
