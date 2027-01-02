defmodule RaxolWeb3.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/DROOdotFOO/raxol-agent"
  @source_ref "v#{@version}"

  def project do
    [
      app: :raxol_web3,
      version: @version,
      elixir: "~> 1.17 or ~> 1.18 or ~> 1.19 or ~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      docs: docs(),
      name: "RaxolWeb3",
      source_url: @source_url
    ]
  end

  # `:ssl` is declared rather than inherited. This package exists to open TLS
  # connections, and `:ssl` must be started before the first
  # `Mint.HTTP.connect/4`; leaving it to whatever else happened to start it is
  # how a release fails on its first outbound call rather than at boot.
  #
  # The supervision tree starts automatically because the rate-limit and
  # circuit-breaker tables have to exist before the first outbound call, and a
  # consumer that has to remember to start them is a consumer whose limiter
  # silently degrades to per-process (ADR-0038 decision 5).
  def application do
    [
      extra_applications: [:logger, :ssl],
      mod: {Raxol.Web3.Supervisor, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # No `req`, and no `finch`. ADR-0038 decision 3 dials Mint directly with a
  # vetted address tuple and the hostname carried separately, which Req refuses
  # to express (it raises on `:finch` together with `:connect_options`) and
  # which a Finch pool cannot key correctly, since its key is the URL host.
  # Mint is declared rather than inherited through some other package's `req`:
  # depending directly on a transitive dependency is a version trap.
  #
  # `:castore` follows the `raxol_cli` precedent. It is an OPTIONAL dependency
  # of Mint, so it lands in a lockfile but is never compiled into a release;
  # Mint's `add_cacerts/1` then falls back to `CAStore.file_path()` only when
  # `:public_key.cacerts_get()` raises, and a packaged binary without it has no
  # trust store at all and fails on the first HTTPS connect.
  defp deps do
    [
      runtime_dep(:raxol_core, "~> 2.8", "packages/raxol_core"),
      # Required, not optional. ADR-0033 decision 2: `Raxol.MCP.CircuitBreaker`
      # is what the router's failover is built on, so making it conditional
      # ships a build whose dead backends are retried on every call. Its own
      # runtime dependencies are `raxol_core` and `jason`, so it costs one
      # package.
      runtime_dep(:raxol_mcp, "~> 2.9 and >= 2.9.2", "packages/raxol_mcp"),
      # Floor: CVE-2026-144982 (partial_chain skips the hostname check),
      # CVE-2026-140329 (HTTP/2 CONTINUATION memory) and five medium
      # advisories, fixed in 1.12.0; CVE-2026-155482 (unbounded
      # content-length), fixed in 1.12.2.
      {:mint, "~> 1.12 and >= 1.12.2"},
      # Only mint pulls hpax in; optional so the entry bounds the version
      # without adding a dependency. Floor: CVE-2026-129527, CVE-2026-139970
      # and CVE-2026-144493 (HPACK table handling), fixed in 1.1.1.
      {:hpax, "~> 1.1 and >= 1.1.1", optional: true},
      {:castore, "~> 1.0"},
      # ADR-0040 decision 3: FX figures are parsed with `floats: :decimals`, so
      # a float never reaches a money path. Declared rather than inherited
      # through jason, where it is optional.
      # Floor: CVE-2026-97853 (`Decimal.round/3`), fixed in 3.1.2. Not 3.2.0:
      # CVE-2026-137152 (`Decimal.parse/1` on a long run of fraction zeros) is
      # in that release only, fixed in 3.2.1.
      {:decimal, "~> 3.1.2 or ~> 3.2 and >= 3.2.1"},

      # Dev/test only
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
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
  # else, whether or not the directory exists.
  defp hex_package? do
    System.get_env("HEX_BUILD") != nil or File.exists?("hex_metadata.config")
  end

  defp description do
    """
    Indexer-agnostic web3 read layer: the guarded outbound client every chain
    backend dials through. Pre-alpha.
    """
  end

  defp docs do
    [
      main: "readme",
      source_url: @source_url,
      source_ref: @source_ref,
      # The package lives under packages/raxol_web3 in its repository.
      source_url_pattern:
        "#{@source_url}/blob/#{@source_ref}/packages/raxol_web3/%{path}#L%{line}",
      extras: ["README.md"]
    ]
  end
end
