defmodule Raxol.Payments.Xochi.Capabilities.Cache do
  @moduledoc """
  Cache policy for `Raxol.Payments.Xochi.Capabilities.get/2`: which answers
  are shared between callers, which are held for one request alone, how a
  failed refresh is parked and when an entry is evicted.

  ## Stale copies

  A copy held for a default request has no maximum stale age. Once its TTL
  has passed, a read outside a parked failure window is answered from a
  fresh shared entry when the request has one, which also retires the copy,
  and otherwise tries a refresh. For as long as those refreshes keep failing
  the copy is served again, without its routes. Only a successful refresh,
  a newer shared entry, an eviction or
  `Raxol.Payments.Xochi.Capabilities.reset/0` ends that, or the exit of the
  process that owns the table: the caller that finds no table creates it,
  and everything held goes with that process. The cache this replaces
  behaved the same way on a failure: it returned the last document it held
  on any refresh error, with no check on the document's age. A negotiated
  request is never served a stale document.

  ## What counts as a failed refresh

  Anything other than a 200 whose body parses: a transport error, any other
  status including a 401, and a 200 whose body is not a capability document.
  For a default request that includes a document whose `spec_version` is
  `0.15.0` and one that lists no usable chain. None is treated as a sign
  that the held copy is wrong.

  A failure keeps a copy in use only where that copy may still be held. A
  private copy is served through any of these failures. A shared entry is
  served stale only when the failing response could itself be shared; a
  failure marked `private`, `no-cache` or `no-store`, one that sets a cookie
  or varies on another header, a redirect, or a response cut off before it
  completes evicts the entry and yields the static registry. A request
  refused before it is sent also yields the static registry.
  """

  alias Raxol.Payments.Xochi.Capabilities
  alias Raxol.Payments.Xochi.Capabilities.PrivateCache

  @typep negotiation :: :default | :query | :header
  @typep ttls :: {integer(), integer(), integer()}
  @typep fetch ::
           (Req.Request.t(), negotiation() ->
              {:ok, Capabilities.t(), boolean()} | {:error, term(), boolean()})

  @table Capabilities
  @restricted :capabilities_restricted
  @anonymous_headers ~w(accept accept-encoding user-agent x-xochi-spec)
  @shared_vary ~w(authorization x-api-key x-xochi-spec)
  @shared_options ~w(base_url cache cache_dir retry redirect receive_timeout request_timeout)a

  @doc false
  @spec get(fetch(), Req.Request.t(), negotiation(), term(), ttls()) :: Capabilities.t()
  def get(fetch, req, :default, key, ttls), do: default_get(fetch, req, key, ttls)
  def get(fetch, req, negotiation, nil, _ttls), do: elem(uncached(fetch, req, negotiation), 1)

  def get(fetch, req, negotiation, key, ttls),
    do: elem(shared_get(fetch, key, req, negotiation, ttls), 1)

  @doc false
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(ensure_table())
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The default form keeps a private copy of a response the shared cache must
  # not hold. Only the request that produced it can read that copy.
  defp default_get(fetch, req, key, ttls) do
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
        result =
          if key,
            do: shared_get(fetch, key, req, :default, ttls),
            else: uncached(fetch, req, :default)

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

  defp uncached(fetch, req, negotiation) do
    case fetch.(req, negotiation) do
      {:ok, caps, _cacheable?} ->
        {:private, caps}

      {:error, %Raxol.Payments.Req.Mandate.Refusal{}, _} ->
        {:refused, unavailable(negotiation != :default)}

      {:error, _reason, _shareable?} ->
        {:unparked, unavailable(negotiation != :default)}
    end
  end

  defp shared_get(fetch, key, req, negotiation, {ttl, failure_ttl, now}) do
    {table, revision, entry} = lookup(key)

    case entry do
      {:ok, caps, fetched_at} when now - fetched_at < ttl -> {:shared, caps}
      {:failed, caps, failed_at} when now - failed_at < failure_ttl -> {:failed, caps}
      stale -> refresh(fetch, req, negotiation, {table, key, revision}, stale)
    end
  end

  defp refresh(fetch, req, negotiation, snapshot, stale) do
    req =
      req
      |> Req.Request.prepend_response_steps(capabilities_policy: &observe_response/1)
      |> Req.Request.prepend_error_steps(capabilities_policy: &observe_error/1)

    case fetch.(req, negotiation) do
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

  @doc false
  @spec unavailable(boolean()) :: Capabilities.t()
  def unavailable(false), do: Capabilities.fallback()

  def unavailable(true),
    do: %{Capabilities.fallback() | chains: [], tokens: []}

  @doc false
  @spec cache_key(Req.Request.t(), negotiation()) :: term()
  def cache_key(%{adapter: Req.Finch, body: nil, into: nil} = req, negotiation) do
    if Map.keys(req.headers) -- @anonymous_headers == [] and is_nil(req.url.userinfo) and
         Map.keys(req.options) -- @shared_options == [] do
      {req.url, negotiation}
    end
  end

  def cache_key(_req, _negotiation), do: nil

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

  @doc false
  @spec shareable_response?(Req.Request.t(), Req.Response.t()) :: boolean()
  def shareable_response?(request, response) do
    vary = response |> Req.Response.get_header("vary") |> header_tokens()

    # Credential headers are always absent for shared requests. The negotiation
    # form covers X-Xochi-Spec, including its absence.
    unrestricted?(request) and response.status not in [301, 302, 303, 307, 308] and
      Enum.all?(vary, &(&1 in @shared_vary)) and
      Req.Response.get_header(response, "set-cookie") == [] and
      Enum.all?(cache_directives(response), &(&1 not in ~w(private no-cache no-store)))
  end

  @doc false
  @spec unrestricted?(Req.Request.t()) :: boolean()
  def unrestricted?(request) do
    not Req.Request.get_private(request, @restricted, false) and
      Req.Request.get_private(request, :req_redirect_count, 0) == 0
  end

  @doc false
  @spec public_response?(Req.Response.t()) :: boolean()
  def public_response?(response) do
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
end
