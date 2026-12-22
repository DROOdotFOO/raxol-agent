defmodule Raxol.Broker.Executor.Port.LeasedExchange do
  @moduledoc false

  alias Raxol.Broker.AgentTurn.Lease
  alias Raxol.MCP.BoundedExchange
  alias Raxol.MCP.Client.Transport.Http.Exchange

  # The locked Exchange.run/3 has no post-connect hook. Reuse its vetted TLS
  # dial and bounded send/read separately so a dead turn cannot start a send.
  def run(target, request, bounds, lease, check_session) do
    run(
      target,
      request,
      bounds,
      lease,
      check_session,
      {&Exchange.connect/2, &BoundedExchange.run/3, &Mint.HTTP.close/1}
    )
  end

  @doc false
  def run(
        target,
        request,
        bounds,
        {_, _, deadline} = lease,
        check_session,
        {connect, exchange, close}
      ) do
    deadline = min(deadline, exchange_deadline(bounds))

    with :ok <- Lease.check(lease),
         {:ok, conn} <- dial(connect, target, Keyword.put(bounds, :deadline_at, deadline)) do
      case ready(lease, deadline, check_session) do
        {:ok, remaining} ->
          exchange.(conn, request, Keyword.put(bounds, :deadline_ms, remaining))

        {:error, _} = error ->
          close.(conn)
          error
      end
    end
  end

  defp ready(lease, deadline, check_session) do
    with :ok <- check_session.(),
         :ok <- Lease.check(lease),
         remaining when remaining > 0 <- deadline - System.monotonic_time(:millisecond) do
      {:ok, remaining}
    else
      {:error, _} = error -> error
      _spent -> {:error, :turn_deadline}
    end
  end

  defp dial(connect, target, bounds) do
    case connect.(target, bounds) do
      {:ok, _conn} = connected -> connected
      {:error, reason} -> {:error, {:connect_failed, reason}}
    end
  end

  defp exchange_deadline(bounds) do
    supplied = Keyword.get(bounds, :deadline_at)
    relative = Keyword.get(bounds, :deadline_ms, BoundedExchange.default_deadline_ms())
    supplied || System.monotonic_time(:millisecond) + relative
  end
end
