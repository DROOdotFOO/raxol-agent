#!/usr/bin/env bash
# cli_latest_release_tag.sh -- print the highest published raxol-cli-v* tag.
#
#   scripts/cli_latest_release_tag.sh OWNER/REPO [CANDIDATE_TAG]
#
# Published means neither a draft nor a prerelease. CANDIDATE_TAG, when given,
# is counted as published too, so the release workflow can ask whether the
# release it is about to publish will be the highest. GitHub's Latest flag must
# name this tag: releases/latest/download/raxol-cli-manifest.json follows it.
# Needs gh, authenticated.
set -euo pipefail

TAG_PREFIX="raxol-cli-v"

die() { printf 'cli_latest_release_tag: %s\n' "$1" >&2; exit 1; }

published_tags() {
  local repository="$1"
  gh api "repos/$repository/releases" --paginate \
    --jq '.[] | select((.draft | not) and (.prerelease | not)) | .tag_name'
}

main() {
  [[ $# -ge 1 && $# -le 2 && -n "$1" ]] ||
    die "usage: cli_latest_release_tag.sh OWNER/REPO [CANDIDATE_TAG]"

  local repository="$1"
  local candidate="${2:-}"
  local tags
  tags="$(published_tags "$repository")"
  [[ -z "$candidate" ]] || tags="$(printf '%s\n%s\n' "$tags" "$candidate")"

  local highest
  highest="$(printf '%s\n' "$tags" |
    grep -E "^${TAG_PREFIX}[0-9]+\.[0-9]+\.[0-9]+$" |
    sed "s/^${TAG_PREFIX}//" |
    sort -t. -k1,1n -k2,2n -k3,3n |
    tail -n 1)" || die "no published ${TAG_PREFIX}* release"

  [[ -n "$highest" ]] || die "no published ${TAG_PREFIX}* release"
  printf '%s%s\n' "$TAG_PREFIX" "$highest"
}

main "$@"
