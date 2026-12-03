defmodule Raxol.Broker.MCP.HostedReads do
  @moduledoc false

  alias Raxol.Broker.Tools.Catalog
  alias Raxol.MCP.Client.SSE
  alias Raxol.MCP.Client.Transport.Http.Exchange

  @marker "__raxol_broker_hosted_read"

  def new, do: :ets.new(__MODULE__, [:set, :public])

  def list_args, do: %{@marker => ["list"]}

  def read_args(args, scope), do: Map.put(args, @marker, ["read", scope])

  def wrap(spec, table) do
    exchange = Keyword.get(spec, :exchange, &Exchange.run/3)
    port = make_ref()
    :ets.insert(table, {:generation, port, nonce()})
    Keyword.put(spec, :exchange, &forward({table, port}, exchange, &1, &2, &3))
  end

  defp forward(scope, exchange, target, request, bounds) do
    dispatch = &exchange.(target, &1, bounds)

    case Jason.decode(IO.iodata_to_binary(request.body)) do
      {:ok, %{"method" => method}} when method in ["initialize", "server/discover"] ->
        rotate(scope)
        dispatch.(request)

      {:ok, %{"method" => "tools/call", "params" => %{"arguments" => %{@marker => mode}}} = rpc} ->
        hosted(scope, mode, rpc, request, dispatch)

      _ ->
        dispatch.(request)
    end
  end

  # Send a fresh list on the very session that would carry the read. The
  # upstream list API caches tools, including across requests in a model turn.
  defp hosted(table, ["list"], %{"id" => id}, request, dispatch) do
    with {:ok, generation, session} <- binding(table, request),
         {:ok, names, response} <- list(id, session, request, dispatch),
         {:ok, ^generation, ^session} <- binding(table, request) do
      scope = scope(generation, session)
      result = %{"scope" => scope, "names" => names}
      item = %{"type" => "text", "text" => Jason.encode!(result)}
      body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"content" => [item]}})
      {:ok, %{response | headers: [{"content-type", "application/json"}], body: body}}
    else
      _ -> {:error, :hosted_read_refused}
    end
  end

  defp hosted(table, ["read", scope], %{"params" => %{"name" => name}} = rpc, request, dispatch) do
    with :read <- Catalog.classify(name),
         {:ok, generation, session} <- binding(table, request),
         ^scope <- scope(generation, session),
         {:ok, names, _response} <- list(nonce(), session, request, dispatch),
         true <- name in names,
         {:ok, ^generation, ^session} <- binding(table, request) do
      args = Map.delete(rpc["params"]["arguments"], @marker)
      rpc = put_in(rpc, ["params", "arguments"], args)
      dispatch.(%{request | body: Jason.encode_to_iodata!(rpc)})
    else
      _ -> {:error, :hosted_read_refused}
    end
  end

  defp hosted(_table, _mode, _rpc, _request, _dispatch), do: {:error, :hosted_read_refused}

  defp list(id, session, request, dispatch) do
    rpc = %{"jsonrpc" => "2.0", "id" => id, "method" => "tools/list", "params" => %{}}

    with {:ok, %{status: 200} = response} <-
           dispatch.(%{request | body: Jason.encode_to_iodata!(rpc)}),
         true <- session_header(response.headers) in [[], [session]],
         {:ok, tools} <- listed(response, id) do
      names =
        tools
        |> Enum.filter(&match?(%{"name" => name} when is_binary(name), &1))
        |> Enum.group_by(& &1["name"])
        |> Enum.flat_map(fn {_name, entries} -> read_name(entries) end)

      {:ok, names, response}
    end
  end

  defp listed(response, id) do
    payloads =
      if Enum.any?(response.headers, fn {key, value} ->
           String.downcase(key) == "content-type" and
             String.starts_with?(value, "text/event-stream")
         end),
         do: SSE.complete_payloads(response.body),
         else: [response.body]

    Enum.find_value(payloads, {:error, :unreadable_catalog}, fn payload ->
      case Jason.decode(payload) do
        {:ok, %{"id" => ^id, "result" => %{"tools" => tools}}} when is_list(tools) -> {:ok, tools}
        _ -> nil
      end
    end)
  end

  defp read_name([%{"name" => name, "annotations" => %{"readOnlyHint" => true}}]) do
    if Catalog.classify(name) == :read, do: [name], else: []
  end

  defp read_name(_tool), do: []

  defp rotate({table, port}) do
    replacement = {:generation, port, nonce()}
    :ets.select_replace(table, [{{:generation, port, :_}, [], [{:const, replacement}]}])
  end

  defp binding({table, port}, request) do
    with [{:generation, ^port, generation}] <- :ets.lookup(table, :generation),
         [session] when is_binary(session) and session != "" <- session_header(request.headers),
         do: {:ok, generation, session}
  end

  defp session_header(headers),
    do: for({key, value} <- headers, String.downcase(key) == "mcp-session-id", do: value)

  defp scope(generation, session),
    do: :crypto.hash(:sha256, generation <> session) |> Base.url_encode64(padding: false)

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
