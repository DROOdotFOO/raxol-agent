defmodule Raxol.Payments.Ramp.Peer.IndexerTest do
  use ExUnit.Case, async: true

  alias Raxol.Payments.Ramp.Peer.Indexer

  test "indexer skips expired queued work and starts cooldown at response receipt" do
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 1_000 end}, id: :clock))
    owner = self()

    indexer =
      start_supervised!(
        Supervisor.child_spec(
          {Indexer,
           now: fn -> Agent.get(clock, & &1) end,
           req_options: [
             plug: fn conn ->
               send(owner, :request_started)
               Agent.update(clock, fn _ -> 5_000 end)

               conn
               |> Plug.Conn.put_resp_header("retry-after", "2")
               |> Plug.Conn.send_resp(429, "")
             end
           ]},
          id: :queued_indexer
        )
      )

    expired = System.monotonic_time(:millisecond) - 1

    assert {:error, :indexer_unavailable} =
             GenServer.call(indexer, {:query, "query {}", %{}, expired})

    refute_received :request_started
    assert {:error, :rate_limited} = Indexer.query(indexer, "query {}", %{})
    assert_received :request_started
    Agent.update(clock, fn _ -> 6_999 end)
    assert {:error, :rate_limited} = Indexer.query(indexer, "query {}", %{})
    refute_received :request_started
  end
end
