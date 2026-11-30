#!/usr/bin/env bash
# Checks the base-image pins of a release Dockerfile and prints its ELIXIR_IMAGE.
# Usage: check_image_pins.sh <Dockerfile>
#
#   * Every `ARG *_IMAGE=` default carries a digest (`<tag>@sha256:<64 hex>`),
#     so a moved tag cannot change what a release is built from.
#   * ELIXIR_IMAGE's tag is `elixir:<the elixir pin in mise.toml>`, so the
#     image and the toolchain pin cannot drift apart unnoticed.
set -euo pipefail

usage() {
  echo "usage: $0 DOCKERFILE" >&2
  exit 64
}

[[ $# -eq 1 ]] || usage
dockerfile="$1"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  echo "::error file=$dockerfile::$1" >&2
  exit 1
}

images="$(sed -n 's/^ARG \([A-Z_]*_IMAGE\)=\(.*\)$/\1 \2/p' "$dockerfile")"
[[ -n "$images" ]] || fail "no ARG *_IMAGE= default"

while read -r name image; do
  [[ "$image" =~ ^[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]] ||
    fail "$name=$image is not pinned by digest (<tag>@sha256:<digest>)"
done <<< "$images"

elixir="$(sed -n 's/^elixir = "\(.*\)"$/\1/p' "$repo_root/mise.toml")"
[[ -n "$elixir" ]] || fail "no elixir pin in mise.toml"

elixir_image="$(awk '$1 == "ELIXIR_IMAGE" { print $2 }' <<< "$images")"
[[ -n "$elixir_image" ]] || fail "no ELIXIR_IMAGE default"
[[ "${elixir_image%@*}" == "elixir:$elixir" ]] ||
  fail "ELIXIR_IMAGE is ${elixir_image%@*}, but mise.toml pins elixir $elixir"

printf '%s\n' "$elixir_image"
