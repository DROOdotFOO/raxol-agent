defmodule Raxol.Payments.Ramp.Peer.Indexer do
  @moduledoc "Public Peer GraphQL reader with shared Retry-After cooldown and no automatic retries."
  use GenServer
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @query_timeout 15_000

  def query(server, query, variables) do
    deadline = System.monotonic_time(:millisecond) + @query_timeout
    GenServer.call(server, {:query, query, variables, deadline}, @query_timeout)
  catch
    :exit, {:timeout, _} -> {:error, :indexer_unavailable}
  end

  @impl true
  def init(opts), do: {:ok, %{options: opts, blocked_until: nil}}

  @impl true
  def handle_call({:query, query, variables, deadline}, _, state) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      remaining <= 0 ->
        {:reply, {:error, :indexer_unavailable}, state}

      state.blocked_until && clock(state.options) < state.blocked_until ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        {reply, blocked} = fetch(state.options, query, variables, remaining)
        {:reply, reply, %{state | blocked_until: blocked}}
    end
  end

  defp clock(opts),
    do: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end).()

  defp wall_clock(opts),
    do: Keyword.get(opts, :now, fn -> System.system_time(:millisecond) end).()

  defp fetch(opts, query, variables, remaining) do
    request =
      Keyword.merge(Keyword.get(opts, :req_options, []),
        url: "https://indexer.zkp2p.xyz/v1/graphql",
        method: :post,
        json: %{query: query, variables: variables},
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: min(10_000, remaining),
        connect_options: [timeout: min(5_000, remaining)]
      )

    case Req.request(request) do
      {:ok, %{status: 429} = response} ->
        wait = retry_delay(Req.Response.get_header(response, "retry-after"), wall_clock(opts))
        {{:error, :rate_limited}, clock(opts) + wait}

      {:ok, %{status: 200, body: body}} when is_binary(body) and byte_size(body) <= 262_144 ->
        decode(body)

      _ ->
        {{:error, :indexer_unavailable}, nil}
    end
  rescue
    _ -> {{:error, :indexer_unavailable}, nil}
  catch
    _, _ -> {{:error, :indexer_unavailable}, nil}
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{"data" => data} = envelope} when is_map(data) ->
        if Map.has_key?(envelope, "errors"),
          do: {{:error, :indexer_unavailable}, nil},
          else: {{:ok, data}, nil}

      _ ->
        {{:error, :indexer_unavailable}, nil}
    end
  end

  defp retry_delay([value], now) when byte_size(value) <= 128 do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 ->
        max(1000, seconds * 1000)

      _ ->
        case Req.Utils.parse_http_date(value) do
          {:ok, date} -> max(1000, DateTime.to_unix(date, :millisecond) - now)
          _ -> 30_000
        end
    end
  end

  defp retry_delay(_, _), do: 30_000
end
