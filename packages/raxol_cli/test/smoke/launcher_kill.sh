#!/usr/bin/env bash
# Release smoke: a client that kills only the launcher's pid, as Python's
# Popen.terminate() does, must not leave the VM running. Burrito's launcher
# forwards no signal, so the VM notices its new parent (ParentWatch) and stops.
# Usage: launcher_kill.sh <binary> <args...>   e.g. ... run sleep.exs, ... mcp
set -euo pipefail

binary="$1"
shift

work="$(mktemp -d)"
fifo="$work/stdin"
mkfifo "$fifo"
export HOME="$work/home"
mkdir "$HOME"

# Hold stdin open, so the VM sees no end of input.
sleep 120 > "$fifo" &
holder=$!
trap 'kill "$holder" 2> /dev/null || true' EXIT

"$binary" "$@" < "$fifo" > "$work/out" 2> "$work/err" &
launcher=$!

# The launcher's child that runs the BEAM (beam.smp; other children, such as
# a short-lived helper while the payload unpacks, do not count).
beam_child() {
  local pid comm
  if command -v pgrep > /dev/null; then
    for pid in $(pgrep -P "$1" || true); do
      comm="$(ps -o comm= -p "$pid" 2> /dev/null || true)"
      if [[ "$comm" == *beam* ]]; then printf '%s\n' "$pid"; fi
    done
  else
    for stat in /proc/[0-9]*/stat; do
      read -r pid comm _ ppid _ 2> /dev/null < "$stat" || continue
      if [[ "$ppid" == "$1" && "$comm" == *beam* ]]; then printf '%s\n' "$pid"; fi
    done
  fi
}

vm=""
for _ in $(seq 1 60); do
  vm="$(beam_child "$launcher" | head -n 1)"
  [[ -n "$vm" ]] && break
  sleep 1
done
if [[ -z "$vm" ]]; then
  echo "launcher_kill: no VM under launcher $launcher; its stderr:" >&2
  cat "$work/err" >&2
  exit 1
fi
# Let the command start: ParentWatch reads the parent once it is running.
sleep 5

if ! kill -TERM "$launcher" 2> /dev/null; then
  echo "launcher_kill: launcher $launcher exited by itself; its stderr:" >&2
  cat "$work/err" >&2
  exit 1
fi
for second in $(seq 1 20); do
  sleep 1
  if ! kill -0 "$vm" 2> /dev/null; then
    printf 'launcher_kill: VM %s stopped %ss after launcher %s was killed\n' "$vm" "$second" "$launcher"
    exit 0
  fi
done

printf 'launcher_kill: VM %s still running 20s after launcher %s was killed\n' "$vm" "$launcher" >&2
kill -KILL "$vm"
exit 1
