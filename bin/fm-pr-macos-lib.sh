#!/usr/bin/env bash
# Shared repository and head identity for fm-pr-macos.sh and fm-pr-merge.sh.
# Callers supply a parsed GitHub host/path and a validated full commit SHA.

fm_pr_macos_repo() {
  printf '%s\n' "$1/$2" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

fm_pr_macos_record() {
  printf '%s/pr-macos/%s/%s\n' "$1" "$2" "$3"
}

# Validate the entire list before deciding coverage, including entries after
# a match. Use the same URL and Enterprise host rules as the merge command.
fm_pr_macos_coverage() {
  local config=$1 repo=$2 entries entry normalized covered=false
  if [ ! -e "$config" ] && [ ! -L "$config" ]; then
    printf 'false\n'
    return
  fi
  if [ ! -f "$config" ] || [ ! -r "$config" ] ||
    ! entries=$(jq -Rrs 'if length > 0 and (contains("\u0000") | not)
      then sub("\n$"; "") else error("empty or invalid list") end' "$config"); then
    echo "error: config/pr-macos must be a readable, nonempty repository list" >&2
    return 1
  fi
  while IFS= read -r entry; do
    if ! (fm_pr_url_parse "https://$entry/pull/1" && [ "$FM_PR_PROVIDER" = github ]); then
      echo "error: malformed config/pr-macos entry '$entry' (expected host/owner/repo)" >&2
      return 1
    fi
    normalized=$(fm_pr_macos_repo "${entry%%/*}" "${entry#*/}") || return 1
    if [ "$normalized" = "$repo" ]; then covered=true; fi
  done <<< "$entries"
  printf '%s\n' "$covered"
}
