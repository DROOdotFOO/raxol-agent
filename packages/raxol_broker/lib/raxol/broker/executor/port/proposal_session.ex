defmodule Raxol.Broker.Executor.Port.ProposalSession do
  @moduledoc false

  alias Raxol.Broker.AgentTurn.Lease
  alias Raxol.Broker.Executor.Port.LeasedExchange
  alias Raxol.Broker.MCP.Fake
  alias Raxol.MCP.Client.Transport.Http.Exchange

  # Consumed inside the HTTP exchange wrapper, before serializing to the peer.
  @marker "__raxol_broker_proposal_session"

  def new, do: :ets.new(__MODULE__, [:set, :public])

  def token, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  def review_args(args, nil), do: args
  def review_args(args, token), do: Map.put(args, @marker, ["review", token, nil])

  def place_args(args, nil, _deadline), do: args
  def place_args(args, token, deadline), do: Map.put(args, @marker, ["place", token, deadline])

  def bind_lease(_table, _token, nil), do: :ok

  def bind_lease(table, token, lease) do
    :ets.select_replace(table, [
      {{:review, token, :"$1", nil}, [], [{{:review, token, :"$1", {:const, lease}}}]}
    ])
  end

  def wrap(spec, table) do
    exchange = Keyword.get(spec, :exchange)
    fake? = Fake.session?(spec[:url], spec)
    port = make_ref()
    :ets.insert(table, {:connection, port, make_ref()})
    Keyword.put(spec, :exchange, &exchange_request(table, port, {exchange, fake?}, &1, &2, &3))
  end

  defp exchange_request(table, port, exchange, target, request, bounds) do
    send_request = fn lease, request, check_session ->
      dispatch(exchange, target, request, bounds, lease, check_session)
    end

    case Jason.decode(IO.iodata_to_binary(request.body)) do
      {:ok, %{"method" => method}} when method in ["initialize", "server/discover"] ->
        rotate(table, port)
        send_request.(nil, request, nil)

      {:ok,
       %{
         "method" => "tools/call",
         "params" => %{"arguments" => %{@marker => [phase, token, deadline]}} = params
       } =
           rpc} ->
        args = Map.delete(params["arguments"], @marker)
        clean = put_in(rpc, ["params", "arguments"], args)
        request = %{request | body: Jason.encode_to_iodata!(clean)}

        bound = binding(table, port, request)

        check_session = fn -> checked_session(table, port, request, bound) end

        forward(table, bound, phase, token, deadline, &send_request.(&1, request, check_session))

      {:ok, %{"method" => "tools/call", "params" => %{"arguments" => %{@marker => _}}}} ->
        {:error, :proposal_session_changed}

      _ ->
        send_request.(nil, request, nil)
    end
  end

  # The upstream client can replace a legacy session without changing its
  # PID. Compare the actual outgoing session header at the HTTP boundary.
  defp forward(table, binding, "review", token, _deadline, dispatch) do
    :ets.insert(table, {:review, token, nil, nil})
    result = dispatch.(nil)

    with {_, _, {:ok, session}} <- binding,
         {:ok, %{status: status, headers: headers}} when status in 200..299 <- result,
         {:ok, echoed} <- session_header(headers),
         true <- is_nil(echoed) or echoed == session do
      :ets.select_replace(table, [
        {{:review, token, nil, nil}, [], [{:const, {:review, token, binding, nil}}]}
      ])
    end

    result
  end

  defp forward(table, binding, "place", token, deadline, dispatch) do
    case {:ets.take(table, :review), binding} do
      {[{:review, ^token, binding, lease}], {_, _, {:ok, _}} = binding} ->
        with :ok <- ask_live(deadline), :ok <- Lease.check(lease), do: dispatch.(lease)

      _ ->
        {:error, :proposal_session_changed}
    end
  end

  defp forward(_table, _binding, _tool, _token, _deadline, _dispatch),
    do: {:error, :proposal_session_changed}

  defp dispatch({nil, _fake}, target, request, bounds, nil, _check),
    do: Exchange.run(target, request, bounds)

  defp dispatch({nil, _fake}, target, request, bounds, lease, check),
    do: LeasedExchange.run(target, request, bounds, lease, check)

  defp dispatch({exchange, _fake}, target, request, bounds, nil, _check),
    do: exchange.(target, request, bounds)

  # The verified in-process Fake is itself the send boundary. A custom
  # exchange with a private dial cannot honor a hosted pre-send check.
  defp dispatch({exchange, true}, target, request, bounds, lease, check) do
    with :ok <- check.(), :ok <- Lease.check(lease), do: exchange.(target, request, bounds)
  end

  defp dispatch(_custom, _target, _request, _bounds, _lease, _check),
    do: {:error, :proposal_session_changed}

  defp ask_live(deadline) when is_integer(deadline) do
    if System.monotonic_time(:millisecond) >= deadline, do: {:error, :ask_timeout}, else: :ok
  end

  defp ask_live(_deadline), do: :ok

  defp rotate(table, port) do
    replacement = {:connection, port, make_ref()}
    :ets.select_replace(table, [{{:connection, port, :_}, [], [{:const, replacement}]}])
  end

  defp checked_session(table, port, request, expected) do
    if binding(table, port, request) == expected,
      do: :ok,
      else: {:error, :proposal_session_changed}
  end

  defp binding(table, port, request) do
    case :ets.lookup(table, :connection) do
      [{:connection, ^port, generation}] -> {port, generation, session_header(request.headers)}
      _ -> nil
    end
  end

  defp session_header(headers) do
    case for({key, value} <- headers, String.downcase(key) == "mcp-session-id", do: value) do
      [] -> {:ok, nil}
      [value] when is_binary(value) and value != "" -> {:ok, :crypto.hash(:sha256, value)}
      _ -> :error
    end
  end
end
