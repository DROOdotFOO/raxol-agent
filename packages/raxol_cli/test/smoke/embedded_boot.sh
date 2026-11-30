#!/usr/bin/env bash
# Boots the packaged binary's release in real embedded mode, then runs
# `raxol <args>` in it. Usage: embedded_boot.sh <binary> <args...>
#
# Burrito's launcher passes "-mode embedded" as one argument, which the VM
# ignores, so the binary runs in interactive mode and loads each module on
# first use. In embedded mode the boot loads every module, and every NIF's
# on_load runs before any command. This reproduces the launcher's command line
# with the mode as two arguments, so a NIF that cannot load stops boot here.
set -euo pipefail

binary="$1"
shift

home="$(mktemp -d)"
export HOME="$home"
"$binary" --version > /dev/null

shopt -s nullglob
roots=("$home"/.local/share/.burrito/*_erts-* "$home/Library/Application Support/.burrito/"*_erts-*)
[[ ${#roots[@]} -eq 1 ]] || { printf 'embedded_boot: expected one payload, found %s\n' "${#roots[@]}" >&2; exit 1; }
root="${roots[0]}"
erts=("$root"/erts-*)
releases=("$root"/releases/*/start.boot)
[[ ${#erts[@]} -eq 1 && ${#releases[@]} -eq 1 ]] || { echo "embedded_boot: unexpected payload layout" >&2; exit 1; }
rel_dir="$(dirname "${releases[0]}")"

export RELEASE_ROOT="$root" RELEASE_SYS_CONFIG="$rel_dir/sys" __BURRITO=1 __BURRITO_BIN_PATH="$binary"
export ROOTDIR="$root" BINDIR="${erts[0]}/bin" EMU=beam PROGNAME=erl
export LD_LIBRARY_PATH="/lib/x86_64-linux-gnu:/usr/lib/x86_64-linux-gnu:/lib:/usr/lib"

exec "${erts[0]}/bin/erlexec" -elixir ansi_enabled true -noshell -s elixir start_cli \
  -mode embedded -setcookie "$(cat "$root/releases/COOKIE")" \
  -boot "$rel_dir/start" -boot_var RELEASE_LIB "$root/lib" \
  -args_file "$rel_dir/vm.args" -config "$rel_dir/sys" -extra "$@"
