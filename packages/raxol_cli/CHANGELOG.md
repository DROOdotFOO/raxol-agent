# Changelog

## Unreleased

Built on raxol 2.9.2: the lock moves `raxol`, `raxol_core`, `raxol_mcp` and
`raxol_terminal` to 2.9.2, and `raxol_liveview`, `raxol_plugin` and
`raxol_sensor` to 2.9.0, which `raxol` 2.9.2 requires. `raxol mcp` reads
stdin in pieces and refuses a line over 8_000_000 bytes with one JSON-RPC
error (`"id": null`, code -32600, "Request line too large") and a warning on
stderr, then answers the next line; it used to hold the whole line in memory
however long it was. On macOS every `raxol mcp` start now also logs one
`[error]` on stderr, "... stealing control of fd=0 from resource
prim_tty:tty", when the transport takes stdin over from the runtime's tty
reader; raxol_mcp documents it as expected, and stdout is untouched.

## 0.4.1 - 2026-11-29

The binary runs only its own payload. It used to unpack its payload once per
version and run whatever it found there afterwards, so a rebuilt binary with
an unchanged version ran an earlier build's code, and a file changed or
removed after unpacking ran as found or crashed. The unpack directory is now
named after a digest of the payload, so each build unpacks its own, and
before every start the binary checks each unpacked file's size and XXH3-64
against the manifest it carries. A mismatch is reported on stderr and the
payload is unpacked again; a binary whose own payload does not match its
manifest exits 1 without starting. The check spreads the files over up to
eight threads and adds about 10 ms to a start on Linux arm64 and about 50 ms
on an Apple-silicon Mac. XXH3 catches stale and accidentally changed files;
it is not a defence against someone who can write to the unpack directory.

Starts can overlap. Two first starts at once used to unpack into the same
directory, and could fail (`vm.args` missing) or hang; on macOS a hung VM
could not be killed. A start now takes a lock while it checks and unpacks,
unpacks into a sibling directory and renames it into place, and lets the lock
go before the VM starts, so a second start waits for the first unpack and
then runs the complete directory. While its VM runs, a start holds its
directory in use: other starts remove directories of older versions and of
other builds of this version only when no VM runs from them, and move a
mismatched directory that is in use aside instead of rewriting it. A start
that unpacks says so in one stderr line (`raxol: unpacking 0.4.1 for its
first start (a few seconds)`; `raxol maintenance directory` prints where), and
a start that waits for another start's unpack says
`raxol: waiting for another raxol start to finish unpacking`; a warm start
prints nothing, and stdout is untouched. These lines append to stderr even
when it is a file; Burrito's own logger wrote each line at the start of the
file, over the one before.

## 0.4.0 - 2026-11-28

The binary ships `raxol_payments`, for `raxol run` scripts. It is loaded and
never started: no command starts it, `raxol mcp` lists no new tool, and no
agent the binary can start gains an action. Its two NIFs, `ex_keccak` and
`ex_secp256k1`, are compiled from source for the Linux builds, whose runtime
runs on musl, and stay precompiled on macOS and Windows.

`raxol run <script.exs> [args...]` evaluates one Elixir script inside the
binary, like `mix run --no-start`: the arguments after the path are the
script's `System.argv/0`, stdout and stdin are its own, and it exits with the
script's status (0 when it finishes, 1 when it fails, 64 for a usage error).

`raxol mcp`, like `raxol acp`, now stops within about five seconds when
its launcher is killed on its own (Python's `Popen.terminate()`, or any
client that signals a pid rather than a process group). Burrito's launcher
forwards no signal, and the VM used to keep running, reparented to pid 1.
`raxol run` scripts stop the same way.

The release boot now starts only kernel, stdlib, elixir, compiler, logger and
`raxol_cli`; the rest of the release is loaded. Every command but `raxol run`
starts the same applications as before, so they behave as they did. A script
under `raxol run` starts what it needs, so settings it makes first (such as
`:raxol` `:startup_mode`) take effect.

`raxol update` behaves as before. The `Raxol.CLI.Updater` library API changed:

- The updater no longer runs processes. `Raxol.CLI.Updater` and
  `Raxol.CLI.Updater.State.UpdaterServer` were GenServers that nothing
  started; both are gone, along with `start_link/1`.
- Settings are a `Raxol.CLI.Updater.State` struct (`auto_check`,
  `check_interval`, `last_check`, `download_path`, `backup_path`) read and
  written per call. `get_update_settings/1`, `set_update_settings/2` and
  `set_auto_check/2` take `:settings_path`; other keys in an existing
  `~/.raxol/update_settings.json` are ignored.
- Removed: `get_update_history/0`, `clear_update_history/0`,
  `get_update_progress/0`, `get_update_error/0`, `clear_update_error/0`,
  `get_update_log/0`, `clear_update_log/0`, `get_update_stats/0`,
  `clear_update_stats/0` and `handle_no_update/2`. Nothing recorded history,
  progress, errors, a log or stats, so they only ever returned defaults.
- `cancel_update/0` sent an exit signal the update ignored. In its place,
  `start_update/1` runs an update in a task the caller owns, with
  `await_update/2` and `cancel_update/1`.
- An update's scratch directory under the system temp dir is now created
  fresh with an unguessable name and mode `0700`. It was a predictable name
  created with `mkdir -p`, so on a shared `/tmp` another user could create
  it first and replace a verified download before it was installed.

`raxol new --help` and `raxol new -h` print the command's usage and exit 0,
wherever the flag appears (`raxol new my_app --help` creates nothing). A
flag in first position used to be refused as `invalid app name`.

## 0.3.0 - 2026-11-15

First release from `DROOdotFOO/raxol-agent`.

- Releases, the `raxol-cli-channel` manifest and `raxol update` now use
  `DROOdotFOO/raxol-agent`. The updater installs only binaries attested by
  that repository's `.github/workflows/release-raxol-cli.yml`. Releases up to
  0.2.10 stay on `DROOdotFOO/raxol`.
- A CLI at 0.2.10 or older cannot update itself to a release from
  `DROOdotFOO/raxol-agent`: its `raxol update` never reads this repository.
  Once `https://raxol.io/install` serves these releases, reinstall with
  `curl -fsSL https://raxol.io/install | bash`.
