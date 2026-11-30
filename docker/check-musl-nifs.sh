#!/bin/sh
# Fails the Linux build when a NIF in the assembled release could not load on
# Burrito's musl ERTS. Usage: check-musl-nifs.sh <release lib dir>
#
#   * No shared object in the release may list libgcc_s as NEEDED: Burrito's
#     payload has none, and a glibc host's cannot load under musl.
#   * The two Rust NIFs (ex_keccak, ex_secp256k1) must need musl's libc.so and
#     nothing else, must leave no unwinder, libgcc or glibc-only symbol
#     undefined, and must carry no symbol table or debug info.
set -eu

lib="$1"
status=0

fail() {
  printf 'check-musl-nifs: %s\n' "$1" >&2
  status=1
}

for so in $(find "$lib" -name '*.so' -type f | sort); do
  if readelf -d "$so" | grep -q 'NEEDED.*\[libgcc_s'; then
    fail "$so lists libgcc_s as NEEDED"
  fi
done

rust_nifs="$(find "$lib"/ex_keccak-*/priv/native "$lib"/ex_secp256k1-*/priv/native -name '*.so' -type f | sort)"
[ "$(printf '%s\n' "$rust_nifs" | grep -c .)" -eq 2 ] || fail "expected the two Rust NIFs, found: $rust_nifs"

for so in $rust_nifs; do
  needed="$(readelf -d "$so" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | tr '\n' ' ')"
  [ "$needed" = "libc.so " ] || fail "$so needs [$needed], expected only libc.so"

  undefined="$(readelf --dyn-syms -W "$so" | awk '$7 == "UND" { print $8 }' |
    grep -E '^(_Unwind_|__aarch64_|__gcc_|_dl_find_object|gnu_get_libc|__res_init|__libc_)' || true)"
  [ -z "$undefined" ] || fail "$so leaves undefined: $(printf '%s' "$undefined" | tr '\n' ' ')"

  if readelf -S -W "$so" | grep -qE ' \.(symtab|debug_[a-z_]+) '; then
    fail "$so still carries a symbol table or debug info"
  fi

  printf 'check-musl-nifs: %s: NEEDED %s, %s bytes\n' "$so" "$needed" "$(wc -c < "$so" | tr -d ' ')"
done

exit "$status"
