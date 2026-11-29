defmodule RaxolCli.MixProject do
  use Mix.Project

  @version "0.4.1"
  @source_url "https://github.com/DROOdotFOO/raxol-agent"

  def project do
    [
      app: :raxol_cli,
      version: @version,
      elixir: "~> 1.17 or ~> 1.18 or ~> 1.19 or ~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      # test/smoke holds scripts the release smoke runs through `raxol run`.
      test_ignore_filters: [&String.starts_with?(&1, "test/smoke/")],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases(),
      description: description(),
      package: package(),
      name: "RaxolCli",
      source_url: @source_url
    ]
  end

  # Started by the release boot, before any command runs: what
  # `mix run --no-start` has started too (with kernel, stdlib, elixir and
  # compiler, which Mix adds).
  @boot_apps [:logger]

  # Loaded by the release boot, not started. `Raxol.CLI.Application` starts
  # them for every command except `raxol run`, whose script starts what it
  # needs. Listed explicitly, and optional, so `raxol_cli` itself can start
  # without them; a new runtime dependency belongs here too. `raxol update`
  # fetches releases with :httpc over :ssl and verifies their Sigstore
  # provenance with :public_key and :crypto, and a release only bundles
  # applications reachable from its own: no dependency pulls :inets in.
  @command_apps [
    :sasl,
    :inets,
    :ssl,
    :public_key,
    :crypto,
    :burrito,
    :req,
    :castore,
    :raxol,
    :raxol_agent,
    :raxol_agent_client_protocol
  ]

  # Shipped and loaded, never started by a command: a script under
  # `raxol run` starts it when it needs it (`Raxol.Payments.Checkpoint`).
  @library_apps [:raxol_payments]

  def application do
    app = [
      applications: @boot_apps ++ Enum.map(@command_apps ++ @library_apps, &{&1, :optional}),
      env: [command_apps: @command_apps]
    ]

    # Self-run the CLI outside :test only; in :test the modules are a passive
    # dependency and the suite drives the dispatcher directly.
    if Mix.env() != :test do
      Keyword.put(app, :mod, {Raxol.CLI.Application, []})
    else
      app
    end
  end

  # The `raxol` command. Burrito wraps the release into a self-contained
  # executable per target; the `@raxol/cli` npm package (npm/) ships those binaries.
  # Build one target with `BURRITO_TARGET=<name> MIX_ENV=prod mix release`.
  defp releases do
    # The Hex package ships no rel/, and a consumer never builds this release.
    payload_manifest = Path.join(__DIR__, "rel/burrito_payload_manifest.exs")
    if File.exists?(payload_manifest), do: Code.require_file(payload_manifest)

    [
      raxol_cli: [
        include_executables_for: [:unix, :windows],
        # Boot starts kernel, stdlib, elixir, compiler, logger and raxol_cli.
        # Everything else is loaded only (sasl too, which Mix would start);
        # `Raxol.CLI.Application` starts the command apps. Mix refuses a
        # :permanent app over a :load one unless told.
        applications: Enum.map(@command_apps ++ @library_apps, &{&1, :load}),
        skip_mode_validation_for: [:raxol_cli],
        steps: [:assemble, &patch_burrito_launcher/1, &Burrito.wrap/1],
        burrito: [
          targets: burrito_targets(),
          # Embeds the payload manifest the patched wrapper checks.
          extra_steps: [build: [pre: [RaxolCli.BurritoPayloadManifest]]]
        ]
      ]
    ]
  end

  # Burrito 1.6.0 spawns the BEAM with stdout on a pipe so its launcher can
  # notice a downstream consumer going away (`raxol help | head -5`). That costs
  # the child its terminal, and two separate gates then read as "no terminal":
  # `:io.getopts()` (which vetoed `raxol playground` outright)
  # and `:prim_tty.isatty(:stdout)` behind
  # `Raxol.Terminal.TerminalUtils.has_terminal_device?/0` (which made the driver
  # skip raw mode and the alternate screen, so the TUI drew but ignored every
  # keystroke). Inheriting a stdout that is already a tty loses nothing: the
  # EPIPE this guards against needs a downstream consumer holding the far end,
  # which is exactly the not-a-tty case.
  #
  # Upstream exposes no option for this, so patch the dependency on the way to
  # wrapping it. `mix deps.get` restores the original and this runs again, which
  # is what makes the fix survive a clean checkout. raxol carries its own
  # defence for the same failure (see `has_terminal_device?/0`); this half fixes
  # the cause rather than tolerating it. Remove once burrito ships the fix.
  @burrito_patches [
    {"    if (builtin.os.tag != .windows) {\n" <>
       "        child = try std.process.spawn(io, .{\n" <>
       "            .argv = final_args,\n" <>
       "            .environ_map = env_map,\n" <>
       "            .stdout = .pipe,\n" <>
       "        });",
     "    const stdout_is_tty = Io.File.stdout().isTty(io) catch false;\n\n" <>
       "    if (builtin.os.tag != .windows and !stdout_is_tty) {\n" <>
       "        child = try std.process.spawn(io, .{\n" <>
       "            .argv = final_args,\n" <>
       "            .environ_map = env_map,\n" <>
       "            .stdout = .pipe,\n" <>
       "        });"},
    # Keyed on the copy thread rather than the OS: with an inherited tty there
    # is no thread to join, and `copy_thread.?` would panic on that path.
    {"    const term = if (builtin.os.tag != .windows)\n",
     "    const term = if (copy_thread != null)\n"}
  ]

  # A rebuilt binary with an unchanged version used to run whatever payload an
  # earlier build had unpacked: Burrito names the unpack directory after the
  # release, ERTS and app versions only, and runs what it finds there. A
  # payload file changed or removed after unpacking ran as found, or crashed.
  # And Burrito takes no lock, so two first starts unpacked into one folder at
  # once and could fail, run a half-written folder or wedge a running VM.
  #
  # `RaxolCli.BurritoPayloadManifest` (rel/burrito_payload_manifest.exs), a
  # Burrito build step, embeds a manifest of every payload file's XXH3-64 and
  # size, and the manifest's SHA-256 digest (rel/burrito/raxol_payload.zig).
  # These patches make the wrapper name the unpack directory after that digest,
  # so each build unpacks its own payload, and replace Burrito's install and
  # cleanup with rel/burrito/raxol_install.zig: under a lock, check the unpacked
  # files against the manifest on every start, unpack into a sibling folder and
  # rename it into place, and remove only folders no running VM holds.
  @burrito_wrapper_patches [
    {"const MetaStruct = metadata.MetaStruct;\n",
     "const MetaStruct = metadata.MetaStruct;\n\n" <>
       "// raxol: the payload manifest and its install (packages/raxol_cli/rel/burrito/).\n" <>
       "const raxol_payload = @import(\"raxol_payload.zig\");\n" <>
       "const raxol_install = @import(\"raxol_install.zig\");\n"},
    {"        \"{s}_erts-{s}_{s}\",\n" <>
       "        .{ build_options.RELEASE_NAME, meta.erts_version, meta.app_version },\n",
     "        \"{s}_erts-{s}_{s}-{s}\",\n" <>
       "        .{ build_options.RELEASE_NAME, meta.erts_version, meta.app_version, raxol_payload.DIR_TAG },\n"},
    {~S"""
         // Ensure the destination directory is created
         try Io.Dir.cwd().createDirPath(io, install_dir);

         // If the metadata file exists, don't install again
         var needs_install: bool = false;
         Io.Dir.cwd().access(io, metadata_path, .{}) catch |err| {
             if (err == error.FileNotFound) {
                 needs_install = true;
             } else {
                 log.err("We failed to open the destination directory with an unexpected error: {t}", .{err});
                 return;
             }
         };

         log.debug("Passing args string: {any}", .{args_trimmed});

         // Execute plugin code
         plugin.burrito_plugin_entry(install_dir, RELEASE_METADATA_JSON);

         // If we need an install, install the payload onto the target machine
         if (needs_install or wants_clean_install) {
             // If running a clean install (probably a debug build)
             // delete existing install directory if it's present to prevent a MacOS SIP issue
             // when "replacing" a mach-o in place
             if (wants_clean_install and !needs_install) {
                 try Io.Dir.cwd().deleteTree(io, install_dir);
                 try Io.Dir.cwd().createDirPath(io, install_dir);
             }

             try do_payload_install(io, arena, install_dir, metadata_path);
         } else {
             log.debug("Skipping archive unpacking, this machine already has the app installed!", .{});
         }

         // Clean up older versions
         const base_install_path = try get_base_install_dir(io, environ, arena);
         try maint.do_clean_old_versions(io, base_install_path, install_dir);
     """,
     ~S"""
         // raxol: unpack, check and clean up under a lock, and keep this folder
         // marked in use while the VM runs (packages/raxol_cli/rel/burrito/raxol_install.zig).
         log.debug("Passing args string: {any}", .{args_trimmed});
         plugin.burrito_plugin_entry(install_dir, RELEASE_METADATA_JSON);
         const base_install_path = try get_base_install_dir(io, environ, arena);
         const in_use = try raxol_install.prepare(io, arena, base_install_path, install_dir, build_options.RELEASE_NAME, meta.app_version, wants_clean_install, do_payload_install);
         defer in_use.close(io);
     """}
  ]

  @doc false
  # Public only so the patches can be exercised without a full release build.
  def patch_burrito_launcher(release) do
    patch_burrito_source("erlang_launcher.zig", @burrito_patches, &burrito_patch_error/1)
    patch_burrito_source("wrapper.zig", @burrito_wrapper_patches, &burrito_wrapper_patch_error/1)

    release
  end

  defp patch_burrito_source(file, patches, error) do
    path = Path.join([Mix.Project.deps_path(), "burrito", "src", file])
    original = File.read!(path)

    patched =
      Enum.reduce(patches, original, fn patch, source ->
        case apply_burrito_patch(patch, source) do
          {:ok, patched} -> patched
          :error -> Mix.raise(error.(path))
        end
      end)

    if patched != original, do: File.write!(path, patched)
  end

  @doc false
  # Public only so the line-ending handling can be tested.
  #
  # A Windows checkout gives this file CRLF line endings, and with them the
  # heredoc patches; Burrito's sources, from Hex, keep LF.
  def apply_burrito_patch({from, to}, source) do
    from = String.replace(from, "\r\n", "\n")
    to = String.replace(to, "\r\n", "\n")

    cond do
      String.contains?(source, to) -> {:ok, source}
      String.contains?(source, from) -> {:ok, String.replace(source, from, to, global: false)}
      true -> :error
    end
  end

  # Fail the build rather than ship a binary whose TUI cannot be typed into.
  defp burrito_patch_error(path) do
    """
    Could not apply the burrito stdout fix to #{path}.

    Neither the original source nor the patched form was found, so burrito's
    launcher has changed and this patch no longer describes it. Re-derive it
    against the new source before releasing: without it the packaged `raxol
    playground` refuses to start, and lifting only that veto
    leaves a TUI that renders and ignores the keyboard.
    """
  end

  # Fail the build rather than ship a binary that runs a stale payload.
  defp burrito_wrapper_patch_error(path) do
    """
    Could not apply the payload check to #{path}.

    Neither the original source nor the patched form was found, so burrito's
    wrapper has changed and this patch no longer describes it. Re-derive it
    against the new source before releasing: without it a rebuilt binary of an
    unchanged version runs the payload an earlier build unpacked, a changed
    unpacked payload runs unnoticed, and overlapping first starts can fail or
    hang.
    """
  end

  # `skip_nifs: true`: each target is built natively (CI builds the arch it runs
  # on), so the termbox NIF from `mix release` assemble already matches the target.
  # Windows carries no NIF to skip or ship: `raxol_terminal`'s mix.exs drops
  # `:elixir_make` entirely on `{:win32, _}` and the driver falls back to the
  # pure-Elixir `IOTerminal`, which is the path the windows-2022 CI leg already
  # exercises. So the target is a native build like the others, minus the C.
  defp burrito_targets do
    [
      linux: [os: :linux, cpu: :x86_64, skip_nifs: true],
      linux_arm: [os: :linux, cpu: :aarch64, skip_nifs: true],
      macos: [os: :darwin, cpu: :aarch64, skip_nifs: true],
      windows: [os: :windows, cpu: :x86_64, skip_nifs: true]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Main raxol for the terminal runtime + the Playground app; raxol_agent for
      # the `acp` and `mcp` agent surfaces. raxol_agent pulls main raxol transitively, but
      # the direct dep documents the CLI's reliance on Raxol.start_link/Playground.
      runtime_dep(:raxol, "~> 2.8", "."),
      raxol_dep(:raxol_agent, "~> 3.0", "../raxol_agent"),
      # Payments for `raxol run` scripts: loaded, not started (@library_apps).
      # Its two NIFs, ex_keccak and ex_secp256k1, come precompiled on macOS
      # and Windows; the Linux builds compile them from source for Burrito's
      # musl runtime (docker/Dockerfile.raxol-cli, config/config.exs).
      raxol_dep(:raxol_payments, "~> 0.4", "../raxol_payments"),
      # Builds those two NIFs from source when RUSTLER_BUILD=1. Build-only.
      {:rustler, "~> 0.36", runtime: false},

      # Packaging + argv access. Runtime (not build-only) here: the CLI reads the
      # wrapped argv via `Burrito.Util.Args` at startup, so the module must ship
      # in the release.
      {:burrito, "~> 1.6"},

      # The HTTP client behind every remote provider. raxol_agent declares it
      # optional, and optional deps do not propagate, so without this line the
      # packaged binary's LLM path works only by accident -- burrito happens to
      # pull req in today, and Backend.HTTP would return :req_not_available the
      # day it stops.
      {:req, "~> 0.5"},

      # The CA trust store, and the reason `req` alone is not enough. castore is
      # an OPTIONAL dep of mint, so it lands in the lock but is never compiled
      # into the release -- the packaged binary then has no trust store and
      # Mint raises "default CA trust store not available" on the FIRST HTTPS
      # connect, i.e. every remote LLM call. Declaring it here is what ships it.
      # Host OS certs are not a substitute: something must still load them
      # (`:public_key.cacerts_load/0`), and a self-contained binary that
      # promises no Erlang install should not depend on the host's cert bundle
      # existing at all.
      {:castore, "~> 1.0"},
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ] ++ acp_dep()
  end

  # `raxol acp` serves a Raxol agent over the Agent Client Protocol, and
  # `Raxol.Agent.ClientProtocol.StdioAgent` is compile-gated on this package's
  # presence -- without it the packaged binary would ship the subcommand but not
  # the surface behind it. raxol_agent requires the same package; this edge
  # documents what the CLI distributes. Same forms as raxol_agent: the Hex
  # requirement under HEX_BUILD, the sibling directory otherwise.
  defp acp_dep do
    path = "../raxol_agent_client_protocol"

    if hex_package?() do
      [{:raxol_agent_client_protocol, "~> 0.2.0"}]
    else
      [{:raxol_agent_client_protocol, path: path, override: true}]
    end
  end

  defp raxol_dep(name, version, path) do
    if hex_package?() do
      {name, version}
    else
      {name, version, [path: path, override: true]}
    end
  end

  # A runtime package: its Hex release, or a checkout of the runtime
  # repository when RAXOL_PATH names one (absolute, or relative to this
  # repository's root).
  defp runtime_dep(name, version, subdir, opts \\ []) do
    checkout = System.get_env("RAXOL_PATH", "")

    if hex_package?() or checkout == "" do
      {name, version, opts}
    else
      root = Path.expand(checkout, Path.expand("../..", __DIR__))
      {name, version, [path: Path.expand(subdir, root), override: true] ++ opts}
    end
  end

  # Hex form for a publish (HEX_BUILD=1) and inside a Hex install, which Hex
  # marks by unpacking hex_metadata.config beside mix.exs; a path dep anywhere
  # else, whether or not the directory exists. Dependabot resolves a bump in a
  # sandbox holding only mix.exs and mix.lock, and reading that absence as a
  # Hex install locked the siblings as Hex packages, which
  # scripts/check_lock_path_shadows.exs rejects. The directory check also made
  # `../..` a path dep inside a consumer's deps/: a parent always exists.
  defp hex_package? do
    System.get_env("HEX_BUILD") != nil or File.exists?("hex_metadata.config")
  end

  defp description do
    """
    The `raxol` command: the Raxol toolkit and agent servers in your
    terminal, shipped as a self-contained binary via an npm wrapper.
    """
  end

  defp package do
    [
      name: "raxol_cli",
      # The trusted root is read at compile time, so the package cannot
      # compile without it.
      files: ~w(lib priv/sigstore/trusted_root.json .formatter.exs mix.exs README.md LICENSE.md),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      maintainers: ["Raxol Team"]
    ]
  end
end
