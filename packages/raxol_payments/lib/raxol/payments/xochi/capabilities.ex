defmodule Raxol.Payments.Xochi.Capabilities do
  @moduledoc """
  Discovery client for the first-party Xochi Worker at `GET /api/capabilities`.
  It accepts bare solver documents and the Worker's `{source, capabilities}`
  envelope, including its `live`, `stale`, and `fallback` sources.

  Existing callers use the chain and token lists for legacy leg checks.
  The leg view still defaults absent VM types to EVM, omits unsupported VM
  families, and retains the static Assets fallback. Exact route discovery
  uses the versioned document's own endpoints and route rows, including
  endpoints whose VM the legacy leg view cannot validate. Only live
  documents can supply route eligibility.
  """

  alias Raxol.Payments.{Assets, EIP712}
  alias Raxol.Payments.Tron.Address
  alias Raxol.Payments.Xochi.Capabilities.{PrivateCache, Routes}

  @type vm_type :: :evm | :tvm | :svm
  @type role :: :origin | :destination

  @type chain :: %{
          chain_id: pos_integer(),
          chain_name: String.t(),
          vm_type: vm_type()
        }

  @type token :: %{
          symbol: String.t(),
          roles: [role()],
          addresses: %{optional(pos_integer()) => String.t()}
        }

  @typedoc "The origin of a discovered route."
  @type route_origin :: %{
          chain_id: pos_integer() | nil,
          asset_id: String.t() | nil,
          token: String.t()
        }

  @typedoc "A route advertised by a live Xochi capabilities document."
  @type route :: %{
          index: non_neg_integer(),
          origin: route_origin(),
          destination: route_destination(),
          privacy_modes: [String.t()],
          settlement: String.t() | nil,
          quote: String.t(),
          execute: boolean(),
          basis: :explicit | :legacy_implied
        }

  @typedoc "The destination of a discovered route. Chainless destinations have a nil chain ID."
  @type route_destination :: %{
          chain_id: pos_integer() | nil,
          asset_id: String.t() | nil,
          token: String.t(),
          kind: String.t()
        }

  @typedoc "The discovery verdict for the requested endpoints and privacy mode."
  @type route_outcome ::
          :firm_executable
          | :firm_not_executable
          | :preview_only
          | :listed_unquotable
          | :unavailable

  @type t :: %{
          source: :live | :fallback,
          chains: [chain()],
          tokens: [token()],
          deposit_attestation_version: String.t() | nil,
          spec_version: String.t() | nil,
          routes: [route()]
        }

  @table __MODULE__
  @restricted :capabilities_restricted
  @spec_header "x-xochi-spec"
  @anonymous_headers ~w(accept accept-encoding user-agent x-xochi-spec)
  @shared_vary ~w(authorization x-api-key x-xochi-spec)
  @shared_options ~w(base_url cache cache_dir retry redirect receive_timeout request_timeout)a
  @default_ttl_ms 300_000
  # Deliberately far shorter than the success TTL: this parks an OUTAGE, and
  # parking one for five minutes would keep serving the degrade long after the
  # worker came back.
  @default_failure_ttl_ms 30_000
  @vm_types %{"evm" => :evm, "tvm" => :tvm, "svm" => :svm}

  # Solana has no EVM-style id; Relay's pseudo-id convention (Tron already
  # rides 728126428 through the whole stack) keeps chain ids integers.
  @evm_hex_re ~r/\A0x[0-9a-fA-F]{40}\z/
  @solana_base58_re ~r/\A[1-9A-HJ-NP-Za-km-z]{32,44}\z/

  @doc """
  Fetch capabilities from the first-party worker at `/api/capabilities`.

  Pass `spec_version: "0.15"` to opt in to expanded route discovery. The
  query parameter is used by default. Server callers can use
  `negotiation: :header` with that opt-in. The response body's version
  governs route eligibility even when the worker serves 0.14.

  `config` requires `:base_url`. It accepts `:req_options` for Req options
  such as local test adapters. Discovery does not require credentials.
  """
  @spec fetch(map(), keyword()) :: {:ok, t()} | {:error, term()}
  def fetch(%{base_url: _} = config, opts \\ []) do
    with {:ok, req, negotiation, _key} <- prepare_fetch(config, opts) do
      case get_capabilities(req, negotiation) do
        {:ok, caps, _cacheable?} -> {:ok, caps}
        {:error, reason, _shareable?} -> {:error, reason}
      end
    end
  end

  defp prepare_fetch(config, opts) do
    alias Raxol.Payments.Req.Mandate
    alias Raxol.Payments.Xochi.Client

    with :ok <- Client.validate_route_mode(config, :read),
         {req, plugins} <- build_fetch_request(config, opts),
         {:ok, req, negotiation} <- negotiate(req, opts),
         {:ok, req} <- Client.prepare_initial(req, config.base_url, :read, true),
         :ok <- Mandate.validate_preflight_steps(req) do
      req = req |> Req.merge(cache: false) |> Mandate.omit_header()
      {:ok, req, negotiation, if(plugins == [], do: cache_key(req, negotiation))}
    end
  rescue
    _exception -> {:error, :request_preparation_failed}
  end

  defp build_fetch_request(config, opts) do
    req_options =
      Keyword.merge(Map.get(config, :req_options, []), Keyword.get(opts, :req_options, []))

    options = Keyword.merge([base_url: config.base_url, retry: false], req_options)
    plugins = Keyword.get(options, :plugins, Keyword.get(Req.default_options(), :plugins, []))

    {options
     |> Keyword.put(:plugins, plugins)
     |> Req.new()
     |> Req.merge(url: "/api/capabilities"), plugins}
  end

  defp negotiate(req, opts) do
    # Reserve the negotiation inputs so the request and its cache variant agree.
    params = Req.Request.get_option(req, :params, [])

    if Req.Request.get_header(req, @spec_header) == [] and
         Enum.all?(params, fn {key, _} -> to_string(key) != "spec_version" end) do
      case {Keyword.get(opts, :spec_version, "0.14"), Keyword.get(opts, :negotiation, :query)} do
        {"0.14", :query} ->
          {:ok, req, :default}

        {"0.15", :query} ->
          {:ok,
           Req.merge(req,
             url: "/api/capabilities?spec_version=0.15",
             redirect: false
           ), :query}

        {"0.15", :header} ->
          req = Req.Request.put_header(req, @spec_header, "0.15")
          {:ok, Req.merge(req, redirect: false), :header}

        _ ->
          {:error, :unsupported_capability_negotiation}
      end
    else
      {:error, :conflicting_capability_negotiation}
    end
  end

  defp get_capabilities(req, negotiation) do
    case Req.run(req, method: :get) do
      {request, %Req.Response{status: 200, body: body} = response} ->
        shareable? = shareable_response?(request, response)

        case parse_body(body, negotiation != :default) do
          {:ok, caps} -> {:ok, caps, shareable? and public_response?(response)}
          :error -> {:error, :unparseable_capabilities, shareable?}
        end

      {request, %Req.Response{status: status, body: body} = response} ->
        {:error, {:http, status, body}, shareable_response?(request, response)}

      {request, reason} ->
        {:error, reason, unrestricted?(request)}
    end
  end

  @doc """
  Parse a first-party envelope or a bare capability document offline.
  Pass `spec_version: "0.15"` to read expanded routes. Only live documents
  with a recognized body version can advertise route eligibility.
  """
  @spec parse(term(), keyword()) :: {:ok, t()} | :error
  def parse(body, opts \\ []), do: parse_body(body, Keyword.get(opts, :spec_version) == "0.15")

  defp parse_body(%{"source" => source, "capabilities" => matrix}, negotiated?) do
    parse_matrix(matrix, if(source == "live", do: :live, else: :fallback), negotiated?)
  end

  defp parse_body(%{} = matrix, negotiated?)
       when not is_map_key(matrix, "source") and not is_map_key(matrix, "capabilities"),
       do: parse_matrix(matrix, :live, negotiated?)

  defp parse_body(_body, _negotiated?), do: :error

  defp parse_matrix(
         %{"chains" => chains, "tokens" => tokens} = matrix,
         source,
         negotiated?
       )
       when is_list(chains) and is_list(tokens) do
    parsed_chains = Enum.flat_map(chains, &parse_chain/1)
    version = parse_version(matrix["spec_version"])

    cond do
      version == "0.15.0" and not negotiated? ->
        :error

      parsed_chains == [] and not negotiated? ->
        :error

      true ->
        {:ok,
         %{
           source: source,
           chains: parsed_chains,
           tokens: Enum.flat_map(tokens, &parse_token/1),
           spec_version: version,
           routes: if(source == :live, do: Routes.parse(matrix, negotiated?), else: []),
           deposit_attestation_version: parse_version(matrix["deposit_attestation_version"])
         }}
    end
  end

  defp parse_matrix(_body, _source, _negotiated?), do: :error

  @doc """
  Read discovery eligibility for the exact origin `{chain_id, asset_id}`,
  destination `{kind, chain_id, asset_id}`, and privacy mode. Use `nil` for
  the chain id of a chainless destination.

  A firm executable advertisement still requires a verified firm quote and
  an enabled transport. This function performs no quote or execute request.
  """
  @spec route_eligibility(
          t(),
          {pos_integer(), String.t()},
          {String.t(), pos_integer() | nil, String.t()},
          String.t()
        ) :: route_outcome()
  def route_eligibility(
        %{source: :live, spec_version: version, routes: routes},
        origin,
        destination,
        mode
      )
      when version in ["0.14.0", "0.15.0"] and is_list(routes) do
    Routes.lookup(routes, origin, destination, mode)
  end

  def route_eligibility(_caps, _origin, _destination, _mode), do: :unavailable

  @doc """
  Static fallback derived from `Raxol.Payments.Assets` -- the six EVM chains
  and the solver-fillable token set, direction-blind (both roles), exactly
  reproducing the pre-capabilities gate.
  """
  @spec fallback() :: t()
  def fallback do
    %{
      source: :fallback,
      chains:
        Enum.map(Assets.supported_chain_ids(), fn id ->
          %{chain_id: id, chain_name: Assets.chain_name(id), vm_type: :evm}
        end),
      tokens:
        Enum.map(Assets.evm_tokens(), fn {symbol, by_chain} ->
          %{symbol: symbol, roles: [:origin, :destination], addresses: by_chain}
        end),
      # No live matrix means no advertised attestation version, so a deposit
      # route is refused rather than verified against a field set the solver
      # never confirmed.
      deposit_attestation_version: nil,
      spec_version: nil,
      routes: []
    }
  end

  @doc """
  Read through the ETS cache for the endpoint and negotiation form.
  Options include `:spec_version` and `:negotiation` as in `fetch/2`,
  `:ttl_ms` (default #{@default_ttl_ms}), and
  `:failure_ttl_ms` (default #{@default_failure_ttl_ms}).

  Shared entries require anonymous default transport and an explicitly public
  success response. A shareable refresh failure parks for the shorter failure
  TTL. The default form can serve stale legacy legs or the static registry during that
  window. Route eligibility expires with the successful response. A
  failed 0.15 request, including an explicit opt-in with no worker
  configured, yields an empty discovery matrix.

  A default request whose response is not shared keeps a private copy for the
  same TTL. Only an identical request reads it: another base URL, credential,
  header or option gets its own. While a refresh fails, that copy is served
  without its routes and the failure parks for the failure TTL. Negotiated
  requests keep no private copy. A default request that fails with nothing
  held, and that the shared cache did not park, parks privately for the
  failure TTL.
  """
  @spec get(map() | nil, keyword()) :: t()
  def get(config, opts \\ [])

  def get(%{base_url: _} = config, opts) do
    case prepare_fetch(config, opts) do
      {:ok, req, :default, key} -> default_get(req, key, ttls(opts))
      {:ok, req, negotiation, nil} -> elem(uncached(req, negotiation), 1)
      {:ok, req, negotiation, key} -> elem(shared_get(key, req, negotiation, ttls(opts)), 1)
      {:error, _} -> unavailable(Keyword.get(opts, :spec_version) == "0.15")
    end
  end

  def get(_config, opts), do: unavailable(Keyword.get(opts, :spec_version) == "0.15")

  defp ttls(opts) do
    {Keyword.get(opts, :ttl_ms, @default_ttl_ms),
     Keyword.get(opts, :failure_ttl_ms, @default_failure_ttl_ms),
     System.monotonic_time(:millisecond)}
  end

  # The default form keeps a private copy of a response the shared cache must
  # not hold. Only the request that produced it can read that copy.
  defp default_get(req, key, ttls) do
    table = ensure_table()
    private = PrivateCache.key(req)
    {revision, held} = PrivateCache.fetch(table, private)
    slot = {table, private, revision}
    shared = {table, key, ttls}

    case PrivateCache.fresh(held, ttls) do
      {:ok, caps} ->
        caps

      {:parked, caps} ->
        serve_shared(shared, slot, fn -> caps end)

      :stale ->
        result = if key, do: shared_get(key, req, :default, ttls), else: uncached(req, :default)
        settle_private(result, PrivateCache.copy(held), slot, shared)
    end
  end

  # A shared entry newer than the private slot governs: the slot is retired so
  # its older copy cannot come back in the next outage.
  defp settle_private({outcome, caps}, _copy, slot, _shared)
       when outcome in [:shared, :public, :late] do
    PrivateCache.delete(slot)
    caps
  end

  defp settle_private({:private, caps}, _copy, slot, _shared) do
    PrivateCache.put(slot, :ok, caps)
    caps
  end

  defp settle_private({:superseded, _caps} = result, copy, slot, shared),
    do: serve_shared(shared, slot, fn -> hold(result, copy, slot) end)

  defp settle_private(result, copy, slot, _shared), do: hold(result, copy, slot)

  defp hold({outcome, _caps}, {:ok, caps}, slot)
       when outcome in [:failed, :unparked, :superseded] do
    caps = %{caps | routes: []}
    PrivateCache.put(slot, :failed, caps)
    caps
  end

  defp hold({:unparked, caps}, :none, slot) do
    PrivateCache.put(slot, :unavailable, caps)
    caps
  end

  defp hold({_outcome, caps}, _copy, _slot), do: caps

  defp serve_shared(shared, slot, otherwise) do
    case shared_document(shared) do
      {:ok, caps} ->
        PrivateCache.delete(slot)
        caps

      :none ->
        otherwise.()
    end
  end

  # A document stored after the request began is newer than anything the
  # request holds, whatever lifetime the caller asked for.
  defp shared_document({_table, nil, _ttls}), do: :none

  defp shared_document({table, key, {ttl, _failure_ttl, started}}) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(table, key) do
      [{^key, _revision, {:ok, caps, at}}] when at >= started or now - at < ttl -> {:ok, caps}
      _ -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp uncached(req, negotiation) do
    case get_capabilities(req, negotiation) do
      {:ok, caps, _cacheable?} ->
        {:private, caps}

      {:error, %Raxol.Payments.Req.Mandate.Refusal{}, _} ->
        {:refused, unavailable(negotiation != :default)}

      {:error, _reason, _shareable?} ->
        {:unparked, unavailable(negotiation != :default)}
    end
  end

  defp shared_get(key, req, negotiation, {ttl, failure_ttl, now}) do
    {table, revision, entry} = lookup(key)

    case entry do
      {:ok, caps, fetched_at} when now - fetched_at < ttl -> {:shared, caps}
      {:failed, caps, failed_at} when now - failed_at < failure_ttl -> {:failed, caps}
      stale -> refresh(req, negotiation, {table, key, revision}, stale)
    end
  end

  defp refresh(req, negotiation, snapshot, stale) do
    req =
      req
      |> Req.Request.prepend_response_steps(capabilities_policy: &observe_response/1)
      |> Req.Request.prepend_error_steps(capabilities_policy: &observe_error/1)

    case get_capabilities(req, negotiation) do
      {:ok, caps, true} ->
        if store(snapshot, :ok, caps), do: {:public, caps}, else: {:late, caps}

      {:ok, caps, false} ->
        if evict(snapshot) == 1, do: {:private, caps}, else: {:late, caps}

      {:error, reason, shareable?} ->
        failed_refresh(reason, shareable?, snapshot, stale, negotiation)
    end
  end

  defp failed_refresh(%Raxol.Payments.Req.Mandate.Refusal{}, true, snapshot, stale, form) do
    if stale == :miss, do: discard_miss(snapshot)
    {:refused, unavailable(form != :default)}
  end

  defp failed_refresh(%Raxol.Payments.Req.Mandate.Refusal{}, false, snapshot, _stale, form) do
    evict(snapshot)
    {:refused, unavailable(form != :default)}
  end

  defp failed_refresh(_reason, false, snapshot, _stale, form) do
    outcome = if evict(snapshot) == 1, do: :unparked, else: :superseded
    {outcome, unavailable(form != :default)}
  end

  defp failed_refresh(_reason, true, snapshot, stale, form) do
    caps = degrade(stale, form)

    if store(snapshot, :failed, caps),
      do: {:failed, caps},
      else: {:superseded, unavailable(form != :default)}
  end

  defp degrade({_state, caps, _at}, :default), do: %{caps | routes: []}
  defp degrade(_stale, negotiation), do: unavailable(negotiation != :default)

  defp unavailable(false), do: fallback()

  defp unavailable(true),
    do: %{fallback() | chains: [], tokens: []}

  defp cache_key(%{adapter: Req.Finch, body: nil, into: nil} = req, negotiation) do
    if Map.keys(req.headers) -- @anonymous_headers == [] and is_nil(req.url.userinfo) and
         Map.keys(req.options) -- @shared_options == [] do
      {req.url, negotiation}
    end
  end

  defp cache_key(_req, _negotiation), do: nil

  # Req runs these steps before retry, redirects and body processing. Private
  # request metadata survives those steps even if the response does not.
  defp observe_response({request, response}) do
    {restrict_unless(request, shareable_response?(request, response)), response}
  end

  # Finch can discard partially received headers on a transport/protocol
  # failure. Only connection failures known to precede a response are safe.
  defp observe_error({request, %Req.TransportError{reason: reason} = error} = result) do
    if reason in [:econnrefused, :nxdomain],
      do: result,
      else: {restrict_unless(request, false), error}
  end

  # Finch reports this before dispatch. Preserve any restriction a prior
  # attempt already put on the request.
  defp observe_error({_, %Req.HTTPError{protocol: :http2, reason: :pool_not_available}} = result),
    do: result

  defp observe_error({request, %Req.HTTPError{} = error}),
    do: {restrict_unless(request, false), error}

  defp observe_error(result), do: result

  defp restrict_unless(request, true), do: request
  defp restrict_unless(request, false), do: Req.Request.put_private(request, @restricted, true)

  defp shareable_response?(request, response) do
    vary = response |> Req.Response.get_header("vary") |> header_tokens()

    # Credential headers are always absent for shared requests. The negotiation
    # form covers X-Xochi-Spec, including its absence.
    unrestricted?(request) and response.status not in [301, 302, 303, 307, 308] and
      Enum.all?(vary, &(&1 in @shared_vary)) and
      Req.Response.get_header(response, "set-cookie") == [] and
      Enum.all?(cache_directives(response), &(&1 not in ~w(private no-cache no-store)))
  end

  defp unrestricted?(request) do
    not Req.Request.get_private(request, @restricted, false) and
      Req.Request.get_private(request, :req_redirect_count, 0) == 0
  end

  defp public_response?(response) do
    "public" in header_tokens(Req.Response.get_header(response, "cache-control"))
  end

  defp cache_directives(response) do
    response
    |> Req.Response.get_header("cache-control")
    |> header_tokens()
    |> Enum.map(&(&1 |> String.split("=", parts: 2) |> hd() |> String.trim()))
  end

  defp header_tokens(values) do
    values
    |> Enum.flat_map(&String.split(String.downcase(&1), ","))
    |> Enum.map(&String.trim/1)
  end

  @doc "Drop all cached variants and parked failures (tests / operator refresh)."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(ensure_table())
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Chain ids the solver currently offers."
  @spec chain_ids(t()) :: [pos_integer()]
  def chain_ids(%{chains: chains}), do: Enum.map(chains, & &1.chain_id)

  @doc """
  The deposit-attestation version tag the solver advertises (e.g.
  `"xochi-deposit-attestation:v3"`), or `nil` when the matrix does not publish
  one. Compared against `Raxol.Payments.Xochi.DepositAttestation.version/0`, so
  a field-set skew is named directly instead of surfacing as a failed recovery.
  """
  @spec deposit_attestation_version(t()) :: String.t() | nil
  def deposit_attestation_version(%{deposit_attestation_version: version}), do: version
  def deposit_attestation_version(_), do: nil

  @doc """
  VM family for a chain id; `nil` when the matrix does not list the chain.
  An unknown chain has no known address rules, so it is never assumed EVM.
  """
  @spec vm_type(t(), pos_integer() | String.t() | nil) :: vm_type() | nil
  def vm_type(%{chains: chains}, chain_id) do
    id = normalize_chain_id(chain_id)
    Enum.find_value(chains, fn c -> if c.chain_id == id, do: c.vm_type end)
  end

  @doc """
  True when `(chain_id, token_address)` is a solver-fillable corridor leg for
  `role`. A token qualifies when the matrix registers that address on that
  chain with the given role. Address comparison is case-insensitive for EVM
  legs and case-sensitive otherwise (base58 is case-significant).
  """
  @spec fillable?(t(), pos_integer() | String.t() | nil, String.t() | nil, role()) :: boolean()
  def fillable?(%{} = caps, chain_id, token_address, role)
      when is_binary(token_address) and token_address != "" do
    id = normalize_chain_id(chain_id)
    needle = normalize_address(caps, id, token_address)

    id in chain_ids(caps) and
      Enum.any?(caps.tokens, fn token ->
        role in token.roles and
          case Map.get(token.addresses, id) do
            nil -> false
            address -> normalize_address(caps, id, address) == needle
          end
      end)
  end

  def fillable?(_caps, _chain, _token, _role), do: false

  @doc """
  Structural address validity for a chain, dispatched on the chain's VM
  family: EVM -> `0x` + 40 hex; TVM -> full Base58Check verification via
  `Raxol.Payments.Tron.Address.valid?/1`; SVM -> base58, 32-44 chars. A chain
  the matrix does not list validates nothing (fails closed).
  """
  @spec valid_address?(t(), pos_integer() | String.t() | nil, String.t() | nil) :: boolean()
  def valid_address?(caps, chain_id, address) when is_binary(address) do
    case vm_type(caps, chain_id) do
      :evm -> Regex.match?(@evm_hex_re, address)
      :tvm -> Address.valid?(address)
      :svm -> Regex.match?(@solana_base58_re, address)
      nil -> false
    end
  end

  def valid_address?(_caps, _chain, _address), do: false

  defp parse_version(version) when is_binary(version) and version != "", do: version
  defp parse_version(_), do: nil

  defp parse_chain(%{"chain_id" => id} = chain) when is_integer(id) and id > 0 do
    case parse_vm_type(chain["vm_type"]) do
      {:ok, vm_type} ->
        [
          %{
            chain_id: id,
            chain_name: string_or(chain["chain_name"], "Chain #{id}"),
            vm_type: vm_type
          }
        ]

      :error ->
        []
    end
  end

  defp parse_chain(_), do: []

  # Absent means EVM. Matching is case/whitespace-insensitive so "EVM" does not
  # silently drop a live chain; a genuinely unknown family still drops it.
  defp parse_vm_type(nil), do: {:ok, :evm}

  defp parse_vm_type(vm_type) when is_binary(vm_type),
    do: Map.fetch(@vm_types, vm_type |> String.trim() |> String.downcase())

  defp parse_vm_type(_), do: :error

  defp parse_token(%{"symbol" => symbol} = token) when is_binary(symbol) and symbol != "" do
    [
      %{
        symbol: symbol,
        roles: parse_roles(token["roles"]),
        addresses: parse_addresses(token["addresses"])
      }
    ]
  end

  defp parse_token(_), do: []

  defp parse_roles(roles) when is_list(roles) do
    parsed =
      Enum.flat_map(roles, fn
        "origin" -> [:origin]
        "destination" -> [:destination]
        _ -> []
      end)

    if parsed == [], do: [:origin, :destination], else: Enum.uniq(parsed)
  end

  defp parse_roles(_), do: [:origin, :destination]

  defp parse_addresses(addresses) when is_map(addresses) do
    for {key, address} <- addresses,
        is_binary(address) and address != "",
        id = normalize_chain_id(key),
        is_integer(id),
        into: %{} do
      {id, address}
    end
  end

  defp parse_addresses(_), do: %{}

  # EVM addresses compare case-insensitively; base58 forms are case-sensitive.
  # Only a well-formed `0x` address is canonicalized, so a bare or padded one
  # never matches.
  defp normalize_address(caps, chain_id, address) do
    case vm_type(caps, chain_id) do
      :evm ->
        canonical_evm(address)

      _ ->
        address
    end
  end

  defp normalize_chain_id(id) when is_integer(id), do: id

  defp normalize_chain_id(id) when is_binary(id) do
    # Accept "8453", "eip155:8453" (CAIP-2), and integer-keyed JSON strings.
    id
    |> String.split(":")
    |> List.last()
    |> Integer.parse()
    |> case do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp normalize_chain_id(_), do: nil

  defp string_or(value, _default) when is_binary(value) and value != "", do: value
  defp string_or(_value, default), do: default

  defp lookup(key), do: lookup(ensure_table(), key)

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, revision, entry}] -> {table, revision, entry}
      [] -> reserve_miss(table, key)
    end
  rescue
    ArgumentError -> {table, nil, :miss}
  end

  # A miss needs an identity too. An empty table slot after an eviction must
  # never match an older refresh that started with an empty slot.
  defp reserve_miss(table, key) do
    revision = make_ref()

    if :ets.insert_new(table, {key, revision, :miss}) do
      {table, revision, :miss}
    else
      case :ets.lookup(table, key) do
        [{^key, current, entry}] -> {table, current, entry}
        [] -> {table, nil, :miss}
      end
    end
  end

  defp evict({table, key, revision}) do
    :ets.select_delete(table, [
      {{:"$1", revision, :_}, [{:"=:=", :"$1", {:const, key}}], [true]}
    ])
  rescue
    ArgumentError -> 0
  end

  defp discard_miss({table, key, revision}) do
    :ets.delete_object(table, {key, revision, :miss})
  rescue
    ArgumentError -> :ok
  end

  defp store({table, key, revision}, state, caps) do
    entry = {state, caps, System.monotonic_time(:millisecond)}
    # Parking an outage must still let an overlapping public refresh recover.
    next_revision = if state == :ok, do: make_ref(), else: revision

    :ets.select_replace(table, [
      {{:"$1", revision, :_}, [{:"=:=", :"$1", {:const, key}}],
       [{{:"$1", {:const, next_revision}, {:const, entry}}}]}
    ]) == 1
  rescue
    ArgumentError -> false
  end

  # Keep the table identity across the wire request. The named table can be
  # recreated by another caller after its lazy owner exits.
  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

        :ets.whereis(@table)

      table ->
        table
    end
  end

  defp canonical_evm(<<prefix::binary-size(2), hex::binary-size(40)>> = address)
       when prefix in ["0x", "0X"] do
    if Regex.match?(~r/\A[0-9a-fA-F]{40}\z/, hex),
      do: "0x" <> EIP712.normalize_address(address),
      else: address
  end

  defp canonical_evm(address), do: address
end
