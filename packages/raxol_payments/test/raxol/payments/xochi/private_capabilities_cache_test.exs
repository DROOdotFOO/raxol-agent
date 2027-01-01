defmodule Raxol.Payments.Xochi.PrivateCapabilitiesCacheTest do
  use ExUnit.Case, async: false

  alias Raxol.Payments.Test.CapabilitiesHTTP
  alias Raxol.Payments.Xochi.Capabilities
  alias Raxol.Payments.Xochi.Capabilities.PrivateCache

  @fixtures Path.expand("../../../fixtures/capabilities", __DIR__)
  @attestation "xochi-deposit-attestation:v3"
  @legacy @fixtures
          |> Path.join("capability-routes-v2.json")
          |> File.read!()
          |> Jason.decode!()
          |> Map.fetch!("endpoints_0_14")
          |> Map.merge(%{
            "spec_version" => "0.14.0",
            "deposit_attestation_version" => @attestation
          })
  @negotiated [spec_version: "0.15"]
  @retry [ttl_ms: 0, failure_ttl_ms: 0]

  setup do
    Capabilities.reset()
    on_exit(&Capabilities.reset/0)
    {:ok, fetches: :counters.new(1, []), mode: start_supervised!({Agent, fn -> :up end})}
  end

  for {label, policy, parked} <- [
        {"private, no-store", "private, no-store", :private},
        {"no policy", nil, :private},
        {"max-age only", "max-age=300", :private},
        {"public", "public, max-age=300", :shared}
      ] do
    @tag policy: policy, parked: parked
    test "a default caller reads #{label} once and keeps it through an outage", ctx do
      config = server(ctx, fn _conn -> {ctx.policy, @legacy} end)

      live = Capabilities.get(config)
      assert %{source: :live, deposit_attestation_version: @attestation} = live
      for _ <- 1..4, do: assert(Capabilities.get(config) == live)
      assert :counters.get(ctx.fetches, 1) == 1

      Agent.update(ctx.mode, fn _ -> :down end)
      stale = Capabilities.get(config, ttl_ms: 0)
      assert stale == %{live | routes: []}
      assert stale.deposit_attestation_version == @attestation
      assert :counters.get(ctx.fetches, 1) == 2

      assert Capabilities.get(config, ttl_ms: 0) == stale
      assert :counters.get(ctx.fetches, 1) == 2
      assert Capabilities.get(config, @retry) == stale
      assert :counters.get(ctx.fetches, 1) == 3

      Agent.update(ctx.mode, fn _ -> :up end)
      assert Capabilities.get(config, @retry) == live
      assert Capabilities.get(config) == live
      assert :counters.get(ctx.fetches, 1) == 4

      assert holders() == [ctx.parked]
    end
  end

  test "a copy is read only by the config that fetched it", ctx do
    config =
      server(ctx, fn conn ->
        caller = conn |> Plug.Conn.get_req_header("x-api-key") |> List.first("anonymous")
        {"private, no-store", Map.put(@legacy, "deposit_attestation_version", caller)}
      end)

    keyed = fn key -> Map.put(config, :req_options, headers: [{"x-api-key", key}]) end
    other = server(ctx, fn _conn -> {"private, no-store", @legacy} end)

    for {reader, version} <- [
          {config, "anonymous"},
          {keyed.("first"), "first"},
          {keyed.("second"), "second"},
          {other, @attestation}
        ],
        _ <- 1..2 do
      assert Capabilities.get(reader).deposit_attestation_version == version
    end

    assert :counters.get(ctx.fetches, 1) == 4
    assert holders() == [:private, :private, :private, :private]
  end

  test "negotiated reads neither use nor fill the private copy", ctx do
    config = server(ctx, fn _conn -> {"private, no-store", @legacy} end)

    for _ <- 1..2, do: Capabilities.get(config, @negotiated)
    assert :counters.get(ctx.fetches, 1) == 2
    assert holders() == []

    Capabilities.get(config)
    for _ <- 1..2, do: Capabilities.get(config, @negotiated ++ [negotiation: :header])
    assert :counters.get(ctx.fetches, 1) == 5
    assert holders() == [:private]
  end

  test "a public response replaces the private copy", ctx do
    {:ok, policy} = Agent.start_link(fn -> "private, no-store" end)
    config = server(ctx, fn _conn -> {Agent.get(policy, & &1), @legacy} end)

    Capabilities.get(config)
    assert holders() == [:private]

    Agent.update(policy, fn _ -> "public, max-age=300" end)
    Capabilities.get(config, ttl_ms: 0)
    assert holders() == [:shared]

    Agent.update(policy, fn _ -> "private, no-store" end)
    Capabilities.get(config, ttl_ms: 0)
    assert holders() == [:private]
  end

  test "a late failed refresh cannot restore the copy it started from", ctx do
    test = self()

    config =
      server(ctx, fn conn ->
        case :counters.get(ctx.fetches, 1) do
          1 ->
            {"private, no-store", @legacy}

          2 ->
            send(test, {:outage_started, self()})

            receive do
              :respond -> outage(conn)
            end

          3 ->
            {"private, no-store", Map.put(@legacy, "deposit_attestation_version", "newer")}
        end
      end)

    older = Capabilities.get(config)
    late = Task.async(fn -> Capabilities.get(config, ttl_ms: 0) end)
    assert_receive {:outage_started, handler}, 2_000

    newer = Capabilities.get(config, ttl_ms: 0)
    assert newer.deposit_attestation_version == "newer"

    send(handler, :respond)
    assert Task.await(late) == %{older | routes: []}

    assert Capabilities.get(config) == newer
    assert :counters.get(ctx.fetches, 1) == 3
  end

  test "a read served from the shared entry retires the older private copy", ctx do
    {:ok, answer} = Agent.start_link(fn -> {"private, no-store", "older"} end)

    config =
      server(ctx, fn _conn ->
        {policy, version} = Agent.get(answer, & &1)
        {policy, Map.put(@legacy, "deposit_attestation_version", version)}
      end)

    tuned = Map.put(config, :req_options, receive_timeout: 5_000)
    assert Capabilities.get(tuned).deposit_attestation_version == "older"
    Process.sleep(600)

    Agent.update(answer, fn _ -> {"public, max-age=300", "newer"} end)
    assert Capabilities.get(config).deposit_attestation_version == "newer"
    assert Capabilities.get(tuned, ttl_ms: 500).deposit_attestation_version == "newer"
    assert :counters.get(ctx.fetches, 1) == 2
    assert holders() == [:shared]

    Agent.update(ctx.mode, fn _ -> :down end)
    stale = Capabilities.get(config, ttl_ms: 0)
    assert stale.deposit_attestation_version == "newer"
    assert Capabilities.get(tuned, ttl_ms: 0) == stale
  end

  test "a public answer that loses the shared entry is returned and not kept", ctx do
    test = self()

    config =
      server(ctx, fn _conn ->
        case :counters.get(ctx.fetches, 1) do
          1 ->
            {"public, max-age=300", @legacy}

          2 ->
            send(test, {:held, self()})

            receive do
              :respond -> {"public, max-age=300", versioned("late")}
            end

          3 ->
            {"public, max-age=300", versioned("first")}
        end
      end)

    tuned = Map.put(config, :req_options, receive_timeout: 5_000)
    Capabilities.get(config)
    late = Task.async(fn -> Capabilities.get(config, ttl_ms: 0) end)
    assert_receive {:held, handler}, 2_000

    assert Capabilities.get(tuned, ttl_ms: 0).deposit_attestation_version == "first"
    send(handler, :respond)
    assert Task.await(late).deposit_attestation_version == "late"

    assert holders() == [:shared]
    assert Capabilities.get(config).deposit_attestation_version == "first"
    assert Capabilities.get(tuned).deposit_attestation_version == "first"
    assert :counters.get(ctx.fetches, 1) == 3
  end

  for {late, first, holder} <- [
        {"private, no-store", "public, max-age=300", :shared},
        {"public, max-age=300", "private, no-store", :private}
      ] do
    @tag late: late, first: first, holder: holder
    test "a late #{late} answer does not sit beside the #{first} one that beat it", ctx do
      test = self()

      config =
        server(ctx, fn _conn ->
          case :counters.get(ctx.fetches, 1) do
            1 ->
              send(test, {:held, self()})

              receive do
                :respond -> {ctx.late, versioned("late")}
              end

            2 ->
              {ctx.first, versioned("first")}
          end
        end)

      late = Task.async(fn -> Capabilities.get(config) end)
      assert_receive {:held, handler}, 2_000

      assert Capabilities.get(config).deposit_attestation_version == "first"
      send(handler, :respond)
      assert Task.await(late).deposit_attestation_version == "late"

      assert holders() == [ctx.holder]
      assert Capabilities.get(config).deposit_attestation_version == "first"
      assert :counters.get(ctx.fetches, 1) == 2
    end
  end

  test "a failure that lost its shared entry serves the newer shared document", ctx do
    test = self()

    config =
      server(ctx, fn conn ->
        case :counters.get(ctx.fetches, 1) do
          1 ->
            {"private, no-store", versioned("older")}

          2 ->
            send(test, {:held, self()})

            receive do
              :respond -> outage(conn)
            end

          3 ->
            {"public, max-age=300", versioned("newer")}
        end
      end)

    tuned = Map.put(config, :req_options, receive_timeout: 5_000)
    assert Capabilities.get(tuned).deposit_attestation_version == "older"
    Process.sleep(600)

    failing = Task.async(fn -> Capabilities.get(tuned, ttl_ms: 500) end)
    assert_receive {:held, handler}, 2_000
    newer = Capabilities.get(config)
    assert newer.deposit_attestation_version == "newer"

    send(handler, :respond)
    assert Task.await(failing) == newer
    assert holders() == [:shared]
    assert Capabilities.get(tuned) == newer
    assert :counters.get(ctx.fetches, 1) == 3
  end

  test "failing callers cannot push out a copy held for the same outage", ctx do
    config = server(ctx, fn _conn -> {"private, no-store", @legacy} end)
    keyed = fn key -> Map.put(config, :req_options, headers: [{"x-api-key", "#{key}"}]) end

    live = Capabilities.get(config)
    Agent.update(ctx.mode, fn _ -> :down end)

    for caller <- 1..70, do: assert(Capabilities.get(keyed.(caller)).source == :fallback)
    assert :counters.get(ctx.fetches, 1) == 71

    assert Capabilities.get(config, ttl_ms: 0) == %{live | routes: []}
    assert holders() == [:private]
    assert :ets.info(Capabilities, :size) <= 66
  end

  test "a private copy is dropped only at the revision that was read" do
    table = :ets.new(:private_copies, [:set, :public])
    key = PrivateCache.key(Req.new(url: "https://api.xochi.fi/api/capabilities"))

    assert PrivateCache.put({table, key, nil}, :ok, %{routes: []})
    {read, {:ok, _, _}} = PrivateCache.fetch(table, key)
    assert PrivateCache.put({table, key, read}, :ok, %{routes: [:newer]})

    assert :ok = PrivateCache.delete({table, key, read})
    assert {written, {:ok, %{routes: [:newer]}, _}} = PrivateCache.fetch(table, key)

    assert :ok = PrivateCache.delete({table, key, written})
    assert {nil, :miss} = PrivateCache.fetch(table, key)
  end

  for {label, options, policy} <- [
        {"a keyed caller", [headers: [{"x-api-key", "key"}]], "max-age=0"},
        {"an anonymous caller refused with no-store", [], "private, no-store"}
      ] do
    @tag options: options, policy: policy
    test "#{label} parks a cold outage", ctx do
      Agent.update(ctx.mode, fn _ -> :down end)
      config = ctx |> failing_server() |> Map.put(:req_options, ctx.options)

      for _ <- 1..5, do: assert(Capabilities.get(config) == Capabilities.fallback())
      assert :counters.get(ctx.fetches, 1) == 1
      assert holders() == []

      assert Capabilities.get(config, failure_ttl_ms: 0) == Capabilities.fallback()
      assert :counters.get(ctx.fetches, 1) == 2

      Agent.update(ctx.mode, fn _ -> :up end)
      assert Capabilities.get(config).source == :fallback
      assert %{source: :live} = Capabilities.get(config, failure_ttl_ms: 0)
      assert :counters.get(ctx.fetches, 1) == 3
    end
  end

  test "requests that never repeat cannot grow the table without bound", ctx do
    config = server(ctx, fn _conn -> {"private, no-store", @legacy} end)

    for caller <- 1..70 do
      Capabilities.get(Map.put(config, :req_options, headers: [{"x-api-key", "#{caller}"}]))
    end

    assert length(holders()) == 64
    assert Capabilities.get(Map.put(config, :req_options, headers: [{"x-api-key", "70"}]))
    assert :counters.get(ctx.fetches, 1) == 70
  end

  test "outages and recoveries of changing callers keep both bounds", ctx do
    config = server(ctx, fn _conn -> {"private, no-store", @legacy} end)
    keyed = fn key -> Map.put(config, :req_options, headers: [{"x-api-key", "#{key}"}]) end

    for cycle <- 1..3 do
      callers = Enum.map(1..70, &keyed.({cycle, &1} |> inspect()))

      Agent.update(ctx.mode, fn _ -> :down end)
      for caller <- callers, do: assert(Capabilities.get(caller).source == :fallback)
      assert_bounded()

      Agent.update(ctx.mode, fn _ -> :up end)

      for caller <- callers do
        assert Capabilities.get(caller, failure_ttl_ms: 0).source == :live
        assert_bounded()
      end
    end

    assert %{copies: 64} = private_rows()
    assert :counters.get(ctx.fetches, 1) == 420
  end

  defp server(ctx, respond) do
    CapabilitiesHTTP.start(fn conn ->
      :counters.add(ctx.fetches, 1, 1)

      case Agent.get(ctx.mode, & &1) do
        :up -> reply(conn, respond.(conn))
        :down -> outage(conn)
      end
    end)
  end

  defp versioned(version), do: Map.put(@legacy, "deposit_attestation_version", version)

  defp failing_server(ctx) do
    CapabilitiesHTTP.start(fn conn ->
      :counters.add(ctx.fetches, 1, 1)

      case Agent.get(ctx.mode, & &1) do
        :up ->
          reply(conn, {"private, no-store", @legacy})

        :down ->
          conn
          |> Plug.Conn.put_resp_header("cache-control", ctx.policy)
          |> Plug.Conn.send_resp(503, "{}")
      end
    end)
  end

  defp outage(conn) do
    conn
    |> Plug.Conn.put_resp_header("cache-control", "max-age=0")
    |> Plug.Conn.send_resp(503, "{}")
  end

  defp reply(_conn, %Plug.Conn{} = sent), do: sent

  defp reply(conn, {policy, document}) do
    conn =
      if policy,
        do: Plug.Conn.put_resp_header(conn, "cache-control", policy),
        else: Plug.Conn.delete_resp_header(conn, "cache-control")

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(%{"source" => "live", "capabilities" => document}))
  end

  defp private_rows do
    states =
      for {{:private, _}, _revision, {state, _caps, _at}} <- :ets.tab2list(Capabilities),
          do: state

    parked = Enum.count(states, &(&1 == :unavailable))
    %{copies: length(states) - parked, parked: parked}
  end

  defp assert_bounded do
    %{copies: copies, parked: parked} = private_rows()
    assert copies <= 64
    assert parked <= 64
    assert :ets.info(Capabilities, :size) <= 128
  end

  # Where a live document is held: the shared table rows or a private copy.
  defp holders do
    for {key, _revision, {_state, %{source: :live}, _at}} <- :ets.tab2list(Capabilities) do
      if match?({:private, _}, key), do: :private, else: :shared
    end
  end
end
