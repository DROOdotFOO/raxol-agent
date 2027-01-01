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
         {:ok, tools} <- listed(response, id),
         {:ok, entries} <- unique_tools(tools) do
      {:ok, Enum.flat_map(entries, &read_name/1), response}
    end
  end

  defp unique_tools(tools) do
    names = for %{"name" => name} <- tools, is_binary(name) and name != "", do: name

    if length(names) == length(tools) and MapSet.size(MapSet.new(names)) == length(names),
      do: {:ok, tools},
      else: {:error, :unreadable_catalog}
  end

  defp listed(response, id) do
    payloads =
      if Enum.any?(response.headers, fn {key, value} ->
           String.downcase(key) == "content-type" and
             String.starts_with?(value, "text/event-stream")
         end),
         do: SSE.complete_payloads(response.body),
         else: [response.body]

    with {:ok, envelope} <- Enum.reduce_while(payloads, {:ok, nil}, &collect(&1, &2, id)),
         %{"result" => %{"tools" => tools} = result} <- envelope,
         true <- is_list(tools) and is_nil(result["nextCursor"]) and is_nil(result["next_cursor"]) do
      {:ok, tools}
    else
      _ -> {:error, :unreadable_catalog}
    end
  end

  defp collect(payload, {:ok, previous}, id) do
    case decode_unique(payload) do
      {:ok, %{"jsonrpc" => "2.0", "id" => ^id, "result" => _} = envelope}
      when is_nil(previous) and not is_map_key(envelope, "error") and
             not is_map_key(envelope, "method") ->
        {:cont, {:ok, envelope}}

      {:ok, %{"jsonrpc" => "2.0", "method" => method} = notification}
      when is_binary(method) and not is_map_key(notification, "id") and
             not is_map_key(notification, "error") and not is_map_key(notification, "result") ->
        {:cont, {:ok, previous}}

      _ ->
        {:halt, {:error, :unreadable_catalog}}
    end
  end

  # Jason's ordinary map decoder keeps the last duplicate property.
  defp decode_unique(payload) do
    with {:ok, ordered} <- Jason.decode(payload, objects: :ordered_objects),
         true <- unique_json?(ordered),
         do: Jason.decode(payload)
  end

  defp unique_json?(%Jason.OrderedObject{values: fields}) do
    keys = MapSet.new(fields, &elem(&1, 0))

    MapSet.size(keys) == length(fields) and
      Enum.all?(fields, fn {_key, value} -> unique_json?(value) end)
  end

  defp unique_json?(items) when is_list(items), do: Enum.all?(items, &unique_json?/1)
  defp unique_json?(_scalar), do: true

  defp read_name(%{"name" => name, "annotations" => %{"readOnlyHint" => true}}) do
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
