#!/usr/bin/env bash
# npm_lag_retry.sh -- run an npm command, retrying only while registry lag can
# explain its failure.
#
#   scripts/npm_lag_retry.sh [--timeout SECONDS] [--interval SECONDS]
#                            [--expect VALUE] -- COMMAND [ARG...]
#
# A version the registry has just accepted can still answer 404 for a while:
# its tarball, its attestations, or the version itself. So COMMAND is retried
# while it fails with `npm error code E404` or `npm error code ETARGET`, or
# while it succeeds with empty output when --expect is given, logging the
# reason on each try. Anything else fails at once, with COMMAND's output and
# exit status: a signature that does not verify, a wrong --expect value, a
# network or auth error. After --timeout (default 900) it fails closed.
#
# On success COMMAND's stdout and stderr are passed through.
set -euo pipefail

TIMEOUT=900
INTERVAL=10
EXPECT=""
EXPECT_SET=0

die() { printf 'npm_lag_retry: %s\n' "$1" >&2; exit 64; }

positive_integer() {
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "$1 must be a positive integer"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --timeout)
      [[ $# -ge 2 ]] || die "--timeout requires a value"
      positive_integer --timeout "$2"; TIMEOUT="$2"; shift 2
      ;;
    --interval)
      [[ $# -ge 2 ]] || die "--interval requires a value"
      positive_integer --interval "$2"; INTERVAL="$2"; shift 2
      ;;
    --expect)
      [[ $# -ge 2 && -n "$2" ]] || die "--expect requires a value"
      EXPECT="$2"; EXPECT_SET=1; shift 2
      ;;
    --) shift; break ;;
    *) die "unknown option $1 (put the command after --)" ;;
  esac
done
[[ $# -gt 0 ]] || die "usage: npm_lag_retry.sh [--timeout S] [--interval S] [--expect VALUE] -- COMMAND..."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
out="$work/stdout"
err="$work/stderr"

# The first line naming the npm error code and the 404 line after it, e.g.
# "E404: 404 Not Found - GET https://registry.npmjs.org/-/npm/v1/attestations/...".
lag_reason() {
  local code
  code="$(cat "$out" "$err" |
    grep -m 1 -E -o '^npm (error|ERR!) code (E404|ETARGET)$' |
    awk '{print $NF}')" || return 1
  [[ -n "$code" ]] || return 1
  local detail
  detail="$(cat "$out" "$err" |
    grep -m 1 -E '^npm (error|ERR!) (404|notarget) [^ ]' |
    sed -E 's/^npm (error|ERR!) //')" || detail="(no detail)"
  printf '%s: %s' "$code" "$detail"
}

show_output() {
  cat "$out"
  cat "$err" >&2
}

deadline=$((SECONDS + TIMEOUT))
attempt=1
while :; do
  status=0
  "$@" >"$out" 2>"$err" || status=$?

  if [[ "$status" -eq 0 ]]; then
    value="$(tr -d '\r' <"$out" | sed -e '/^[[:space:]]*$/d')"
    if [[ "$EXPECT_SET" -eq 0 || "$value" == "$EXPECT" ]]; then
      show_output
      exit 0
    fi
    if [[ -n "$value" ]]; then
      show_output
      printf 'npm_lag_retry: expected %s, got %s\n' "$EXPECT" "$value" >&2
      exit 1
    fi
    reason="empty answer, expected $EXPECT"
  elif ! reason="$(lag_reason)"; then
    show_output
    printf 'npm_lag_retry: failed with status %s, not a registry lag error\n' "$status" >&2
    exit "$status"
  fi

  if (( SECONDS + INTERVAL > deadline )); then
    show_output
    printf 'npm_lag_retry: still failing after %ss (%s tries): %s\n' \
      "$TIMEOUT" "$attempt" "$reason" >&2
    exit 1
  fi

  printf 'npm_lag_retry: try %s: %s; retrying in %ss\n' "$attempt" "$reason" "$INTERVAL" >&2
  sleep "$INTERVAL"
  attempt=$((attempt + 1))
done
