defmodule Raxol.Payments.Xochi.NegotiatedCapabilitiesTest do
  use ExUnit.Case, async: false

  alias Raxol.Payments.Xochi.Capabilities

  # xochi-sdk 2ca0b6d0f609124b04ff6a96c5f11d80f167008f, spec/conformance.
  @fixtures Path.expand("../../../fixtures/capabilities", __DIR__)
  @v1 @fixtures |> Path.join("capability-routes-v2.json") |> File.read!() |> Jason.decode!()
  @h6 @fixtures |> Path.join("http-h6.json") |> File.read!() |> Jason.decode!()
  @legacy_routes @fixtures
                 |> Path.join("capability-routes.json")
                 |> File.read!()
                 |> Jason.decode!()
                 |> Map.fetch!("routes")
  @legacy @v1["endpoints_0_14"]
          |> Map.merge(%{"spec_version" => "0.14.0", "routes" => @legacy_routes})
  @expanded @v1["document_0_15"]
  @negotiated [spec_version: "0.15"]

  setup do
    Capabilities.reset()
    on_exit(&Capabilities.reset/0)
  end

  for vector <- @v1["cases"] do
    @tag vector: vector
    test "SPEC §6.1 #{vector["name"]}", %{vector: vector} do
      document = compose(vector["document"])
      assert {:ok, caps} = Capabilities.parse(document, spec_version: vector["requested"])
      assert caps.spec_version == document["spec_version"]

      verdicts =
        Enum.map(caps.routes, fn route ->
          %{
            "index" => route.index,
            "quote" => route.quote,
            "execute" => route.execute,
            "basis" => Atom.to_string(route.basis)
          }
        end)

      assert verdicts == vector["expected"]["routes"]

      for query <- Map.get(vector, "lookups", []) do
        assert to_string(lookup(caps, query)) == query["expected"], query["name"]
      end
    end
  end

  for cache_control <- ["public, max-age=300", "private, no-store"] do
    @tag cache_control: cache_control
    test "H6 mixed negotiation orders with #{cache_control}", %{cache_control: cache_control} do
      forms = Map.new(@h6["forms"], &{&1["name"], &1})

      config =
        config(fn conn ->
          query = Plug.Conn.fetch_query_params(conn).query_params["spec_version"]
          header = conn |> Plug.Conn.get_req_header("x-xochi-spec") |> List.first()

          form =
            Enum.find_value(forms, fn {name, form} ->
              if form["query"] == query and form["header"] == header, do: name
            end)

          assert form
          assert conn.request_path == "/api/capabilities"
          assert Plug.Conn.get_req_header(conn, "x-xochi-delegation") == []
          send(self(), {:request, form})

          document = if form == "default", do: @legacy, else: @expanded
          worker_response(conn, document, cache_control)
        end)

      for order <- @h6["orders"] do
        Capabilities.reset()

        for name <- order do
          caps = Capabilities.get(config, options(name))
          assert caps.spec_version == forms[name]["spec_version"]

          if name == "default" do
            assert length(caps.routes) == 24
            assert Enum.all?(caps.routes, &(&1.basis == :legacy_implied))
            refute 8_253_038 in Capabilities.chain_ids(caps)
          else
            assert length(caps.routes) == 31
            assert Enum.all?(caps.routes, &(&1.basis == :explicit))
            assert lookup(caps, btc_query()) == :firm_executable
          end
        end

        expected_fetches =
          if cache_control == "private, no-store", do: order, else: Enum.uniq(order)

        for name <- expected_fetches do
          assert_received {:request, actual}
          assert actual == name
        end

        refute_received {:request, _}
      end
    end
  end

  test "a Worker-proxied downgrade only yields legacy evidence" do
    config =
      config(fn conn ->
        assert Plug.Conn.fetch_query_params(conn).query_params["spec_version"] == "0.15"
        respond(conn, @legacy)
      end)

    assert {:ok, caps} = Capabilities.fetch(config, @negotiated)
    assert caps.spec_version == "0.14.0"
    assert length(caps.routes) == 24
    assert Enum.all?(caps.routes, &(&1.basis == :legacy_implied))
    assert lookup(caps, btc_query()) == :unavailable

    addresses = Enum.find(@legacy["tokens"], &(&1["symbol"] == "USDC"))["addresses"]
    origin = {8453, addresses["8453"]}
    destination = {"chain", 1, addresses["1"]}

    assert Capabilities.route_eligibility(caps, origin, destination, "stealth") ==
             :firm_executable

    assert Capabilities.route_eligibility(caps, origin, destination, "shielded") == :unavailable
  end

  test "unversioned, unknown, stale and fallback responses provide no route evidence" do
    bodies = [
      wrap(Map.delete(@expanded, "spec_version")),
      wrap(Map.put(@expanded, "spec_version", "0.16.0")),
      wrap(@expanded, "stale") |> Map.put("age_seconds", 3),
      wrap(@expanded, "fallback")
    ]

    for body <- bodies do
      config = config(fn conn -> json(conn, body) end)
      assert {:ok, %{routes: []} = caps} = Capabilities.fetch(config, @negotiated)
      assert lookup(caps, btc_query()) == :unavailable
    end

    assert :error = Capabilities.parse(wrap(wrap(@expanded)), @negotiated)
    assert :error = Capabilities.parse(@expanded)
  end

  test "a refresh failure replaces negotiated evidence and failure parking stays local" do
    live = config(&respond(&1, @expanded))

    down =
      config(fn conn ->
        send(self(), :outage)
        json(conn, %{}, 503)
      end)

    assert lookup(Capabilities.get(live, @negotiated), btc_query()) == :firm_executable
    assert %{routes: [], chains: []} = Capabilities.get(down, @negotiated ++ [ttl_ms: 0])
    assert %{routes: []} = Capabilities.get(live, @negotiated)
    assert_received :outage
    refute_received :outage

    # A different endpoint and the header variant do not inherit query evidence or failures.
    other = %{down | base_url: "https://api-stg.xochi.fi"}
    assert %{routes: []} = Capabilities.get(other, @negotiated)
    assert_received :outage
    assert lookup(Capabilities.get(live, options("header")), btc_query()) == :firm_executable
  end

  test "expired negotiation can downgrade without serving the previous expanded routes" do
    assert %{routes: [_, _ | _]} = Capabilities.get(config(&respond(&1, @expanded)), @negotiated)

    updated = Capabilities.get(config(&respond(&1, @legacy)), @negotiated ++ [ttl_ms: 0])

    assert updated.spec_version == "0.14.0"
    assert lookup(updated, btc_query()) == :unavailable

    assert Capabilities.get(config(fn _ -> flunk("expected cached downgrade") end), @negotiated) ==
             updated
  end

  test "a private refresh succeeds when the cache owner exits before eviction" do
    assert %{spec_version: "0.15.0"} =
             Capabilities.get(config(&respond(&1, @expanded)), @negotiated)

    {owner, monitor} =
      spawn_monitor(fn ->
        receive do
          {:"ETS-TRANSFER", _table, _from, :handoff} ->
            receive do
              :exit -> :ok
            end
        end
      end)

    assert :ets.give_away(Capabilities, owner, :handoff)
    test = self()

    private =
      config(fn conn ->
        send(test, {:refresh_started, self()})

        receive do
          :respond -> worker_response(conn, @legacy, "private, no-store")
        end
      end)

    task = Task.async(fn -> Capabilities.get(private, @negotiated ++ [ttl_ms: 0]) end)
    assert_receive {:refresh_started, adapter}, 2_000
    send(owner, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 2_000
    assert :ets.whereis(Capabilities) == :undefined

    send(adapter, :respond)
    assert %{spec_version: "0.14.0"} = Task.await(task)

    public =
      config(fn conn ->
        send(test, :public_fetch)
        respond(conn, @expanded)
      end)

    assert %{spec_version: "0.15.0"} = Capabilities.get(public, @negotiated)
    assert %{spec_version: "0.15.0"} = Capabilities.get(public, @negotiated)
    assert_received :public_fetch
    refute_received :public_fetch
  end

  test "credentialed and private results bypass shared caching" do
    credentialed =
      config(fn conn ->
        assert Plug.Conn.get_req_header(conn, "x-api-key") == ["local-test"]
        respond(conn, @expanded)
      end)
      |> Map.update!(:req_options, &Keyword.put(&1, :headers, [{"x-api-key", "local-test"}]))

    private =
      config(fn conn ->
        send(self(), :private)

        conn
        |> Plug.Conn.put_resp_header("cache-control", "private, no-store")
        |> json(wrap(@legacy))
      end)

    assert lookup(Capabilities.get(credentialed, @negotiated), btc_query()) == :firm_executable
    for _ <- 1..2, do: assert(%{spec_version: "0.14.0"} = Capabilities.get(private, @negotiated))
    assert_received :private
    assert_received :private
  end

  test "conflicting raw negotiation is refused before request" do
    config = config(fn _ -> flunk("must refuse competing negotiation") end)

    assert Capabilities.fetch(
             config,
             @negotiated ++ [req_options: [headers: [{"x-xochi-spec", "0.14"}]]]
           ) ==
             {:error, :conflicting_capability_negotiation}
  end

  test "firm quote eligibility does not imply execute and duplicate exact pairs are unavailable" do
    query = btc_query()
    row = Enum.find(@expanded["routes"], &(&1["destination"]["chain_id"] == 8_253_038))
    disabled = Map.put(row, "execute", false)
    assert {:ok, caps} = Capabilities.parse(%{@expanded | "routes" => [disabled]}, @negotiated)
    assert lookup(caps, query) == :firm_not_executable

    # Competing rows for the pair are ambiguous even when only one lists the requested mode.
    assert {:ok, caps} =
             Capabilities.parse(%{@expanded | "routes" => [row, disabled]}, @negotiated)

    assert lookup(caps, query) == :unavailable
  end

  test "a malformed sibling cannot poison a valid BTC route" do
    row = Enum.find(@expanded["routes"], &(&1["destination"]["chain_id"] == 8_253_038))

    conflicting =
      put_in(row, ["origin", "asset_id"], "0x000000000000000000000000000000000000dead")

    malformed = Map.delete(conflicting, "quote")

    for {rows, index} <- [{[row, malformed], 0}, {[malformed, row], 1}] do
      assert {:ok, caps} = Capabilities.parse(%{@expanded | "routes" => rows}, @negotiated)
      assert [%{index: ^index}] = caps.routes
      assert lookup(caps, btc_query()) == :firm_executable
    end

    for rows <- [[row, conflicting], [conflicting, row]] do
      assert {:ok, caps} = Capabilities.parse(%{@expanded | "routes" => rows}, @negotiated)
      assert caps.routes == []
      assert lookup(caps, btc_query()) == :unavailable
    end
  end

  defp compose("document_0_14"), do: @legacy
  defp compose("document_0_15"), do: @expanded

  defp compose(document) do
    endpoints = if document["spec_version"] == "0.15.0", do: @expanded, else: @legacy
    Map.merge(Map.take(endpoints, ["chains", "tokens"]), document)
  end

  defp options("default"), do: []
  defp options("query"), do: @negotiated
  defp options("header"), do: @negotiated ++ [negotiation: :header]

  defp btc_query do
    @v1["cases"]
    |> Enum.find_value(fn vector ->
      Enum.find(Map.get(vector, "lookups", []), &(&1["name"] == "btc-firm-executable"))
    end)
  end

  defp lookup(caps, query) do
    origin = query["origin"]
    dest = query["destination"]

    Capabilities.route_eligibility(
      caps,
      {origin["chain_id"], origin["asset_id"]},
      {dest["kind"], dest["chain_id"], dest["asset_id"]},
      query["privacy_mode"]
    )
  end

  defp config(plug), do: %{base_url: "https://api.xochi.fi", req_options: [plug: plug]}

  defp respond(conn, document) do
    conn
    |> Plug.Conn.put_resp_header("cache-control", "public, max-age=300")
    |> json(wrap(document))
  end

  # Live envelope from Xochi Worker 533551b4 with demo unlock disabled.
  defp worker_response(conn, document, cache_control) do
    body =
      Map.put(wrap(document), "features", %{
        "verification_beta_live" => false,
        "trust_economics_live" => false,
        "erc8262_enforcement_live" => false
      })

    etag = :crypto.hash(:sha256, Jason.encode!(body)) |> Base.encode16(case: :lower)

    conn
    |> Plug.Conn.put_resp_header("vary", "X-Xochi-Spec")
    |> Plug.Conn.put_resp_header("etag", <<"\"", etag::binary, "\"">>)
    |> Plug.Conn.put_resp_header("cache-control", cache_control)
    |> json(body)
  end

  defp wrap(document, source \\ "live"),
    do: %{"source" => source, "capabilities" => document, "features" => %{}}

  defp json(conn, body, status \\ 200) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end
end
