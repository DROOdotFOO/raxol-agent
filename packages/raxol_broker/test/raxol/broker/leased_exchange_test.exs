defmodule Raxol.Broker.LeasedExchangeTest do
  use ExUnit.Case, async: true

  alias Raxol.Broker.Executor.Port.LeasedExchange

  test "a dial that crosses the lease expires without writing and closes the socket" do
    deadline = now() + 150
    task = start_exchange(self(), deadline)
    assert_receive {:dial, dialer, bounds}
    assert bounds[:deadline_at] == deadline

    receive do
    after
      max(deadline - now(), 0) + 1 -> :ok
    end

    send(dialer, :connected)
    assert {:error, :turn_deadline} = Task.await(task)
    assert_receive :closed
    refute_received {:write, _}
  end

  test "a cancelled owner or worker cannot send after a successful dial" do
    for target <- [:owner, :worker] do
      owner = waiting_process()
      worker = waiting_process()
      task = start_exchange(owner, now() + 4_000, worker)
      assert_receive {:dial, dialer, _}
      cancelled = if target == :owner, do: owner, else: worker
      monitor = Process.monitor(cancelled)
      Process.exit(cancelled, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^cancelled, :killed}
      send(dialer, :connected)
      assert {:error, :turn_deadline} = Task.await(task)
      assert_receive :closed
      refute_received {:write, _}
    end
  end

  test "a live handoff uses the remaining budget and preserves an ambiguous write outcome" do
    deadline = now() + 4_000
    task = start_exchange(self(), deadline)
    assert_receive {:dial, dialer, bounds}
    assert bounds[:deadline_at] == deadline
    send(dialer, :connected)
    assert {:error, {:timeout, :deadline}} = Task.await(task)
    assert_receive {:write, bounds}
    assert bounds[:deadline_ms] > 0 and bounds[:deadline_ms] <= 4_000
    refute_received :closed
  end

  defp start_exchange(owner, deadline, worker \\ self()) do
    test = self()

    dial = fn :vetted, bounds ->
      send(test, {:dial, self(), bounds})
      receive do: (:connected -> {:ok, :socket})
    end

    exchange = fn :socket, :request, bounds ->
      send(test, {:write, bounds})
      {:error, {:timeout, :deadline}}
    end

    close = fn :socket -> send(test, :closed) end

    Task.async(fn ->
      LeasedExchange.run(
        :vetted,
        :request,
        [],
        {owner, worker, deadline},
        fn -> :ok end,
        {dial, exchange, close}
      )
    end)
  end

  defp waiting_process do
    pid = spawn(fn -> receive do: (:done -> :ok) end)
    on_exit(fn -> send(pid, :done) end)
    pid
  end

  defp now, do: System.monotonic_time(:millisecond)
end
