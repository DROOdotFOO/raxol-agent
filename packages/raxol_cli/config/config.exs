import Config

import_config "../../../scripts/otp_floor.exs"

# The CLI's stdout is the user interface (command output, TUI). Keep framework
# info/debug logs off it; surface warnings and errors only.
config :logger, level: :warning

# Logs go to stderr for every subcommand: on `raxol mcp` stdout is the JSON-RPC
# wire, and `logger_std_h` bound to standard_io writes to `user` directly, past
# any group leader. Build time, so it lands in sys.config before :logger starts.
# (The wire's encoding is set in rel/vm.args.eex: Mix refuses :kernel config.)
config :logger, :default_handler, config: [type: :standard_error]

# raxol_payments' two NIFs, ex_keccak and ex_secp256k1, are precompiled for
# glibc on Linux, and Burrito's Linux ERTS runs on musl, where they cannot load.
# The Linux release builds compile both from source for musl instead:
# docker/Dockerfile.raxol-cli sets RUSTLER_BUILD=1 (which both read) and
# RAXOL_NIF_TARGET, the Rust target Rustler builds them for. Anywhere else
# this is unset and they stay precompiled.
if target = System.get_env("RAXOL_NIF_TARGET") do
  config :ex_keccak, ExKeccak, target: target
  config :ex_secp256k1, ExSecp256k1.Impl, target: target
end
