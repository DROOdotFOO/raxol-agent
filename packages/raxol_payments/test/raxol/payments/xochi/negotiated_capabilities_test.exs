defmodule Raxol.Payments.Xochi.NegotiatedCapabilitiesTest do
  use ExUnit.Case, async: false

  alias Raxol.Payments.Test.CapabilitiesHTTP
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

  defmodule Adapter do
    def run(req), do: Process.get(__MODULE__).(req)
  end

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

  for {transport, cache_control} <- [
        {:plug, "private, no-store"},
        {:loopback, "private, no-store"},
        {:loopback, "public, max-age=300"}
      ] do
    @tag transport: transport, cache_control: cache_control
    test "H6 mixed negotiation orders over #{transport} with #{cache_control}", ctx do
      %{transport: transport, cache_control: cache_control} = ctx
      forms = Map.new(@h6["forms"], &{&1["name"], &1})
      test = self()

      plug =
        fn conn ->
          query = Plug.Conn.fetch_query_params(conn).query_params["spec_version"]
          header = conn |> Plug.Conn.get_req_header("x-xochi-spec") |> List.first()

          form =
            Enum.find_value(forms, fn {name, form} ->
              if form["query"] == query and form["header"] == header, do: name
            end)

          assert form
          assert conn.request_path == "/api/capabilities"
          assert Plug.Conn.get_req_header(conn, "x-xochi-delegation") == []
          send(test, {:request, form})

          document = if form == "default", do: @legacy, else: @expanded

          if cache_control == "private, no-store" do
            worker_response(conn, document, cache_control)
          else
            producer_response(conn, document)
          end
        end

      config = if transport == :plug, do: config(plug), else: CapabilitiesHTTP.start(plug)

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
        worker_response(conn, @legacy, "private, no-store")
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
    test = self()
    {:ok, status} = start_supervised({Agent, fn -> 200 end})

    live =
      CapabilitiesHTTP.start(fn conn ->
        if Agent.get(status, & &1) == 503 and Plug.Conn.get_req_header(conn, "x-xochi-spec") == [] do
          send(test, :outage)
          conn |> Plug.Conn.put_resp_header("cache-control", "max-age=0") |> json(%{}, 503)
        else
          producer_response(conn, @expanded)
        end
      end)

    assert lookup(Capabilities.get(live, @negotiated), btc_query()) == :firm_executable
    Agent.update(status, fn _ -> 503 end)
    assert %{routes: [], chains: []} = Capabilities.get(live, @negotiated ++ [ttl_ms: 0])
    assert %{routes: []} = Capabilities.get(live, @negotiated)
    assert_received :outage
    refute_received :outage

    other = CapabilitiesHTTP.start(fn conn -> json(conn, %{}, 503) end)
    assert %{routes: []} = Capabilities.get(other, @negotiated)
    assert lookup(Capabilities.get(live, options("header")), btc_query()) == :firm_executable
  end

  test "expired negotiation can downgrade without serving the previous expanded routes" do
    test = self()
    {:ok, document} = start_supervised({Agent, fn -> @expanded end})

    config =
      CapabilitiesHTTP.start(fn conn ->
        send(test, :fetch)
        producer_response(conn, Agent.get(document, & &1))
      end)

    assert %{routes: [_, _ | _]} = Capabilities.get(config, @negotiated)
    Agent.update(document, fn _ -> @legacy end)
    updated = Capabilities.get(config, @negotiated ++ [ttl_ms: 0])

    assert updated.spec_version == "0.14.0"
    assert lookup(updated, btc_query()) == :unavailable
    assert Capabilities.get(config, @negotiated) == updated
    assert_received :fetch
    assert_received :fetch
    refute_received :fetch
  end

  test "a private refresh succeeds when the cache owner exits before eviction" do
    test = self()
    fetches = :counters.new(1, [])

    config =
      CapabilitiesHTTP.start(fn conn ->
        :counters.add(fetches, 1, 1)

        case :counters.get(fetches, 1) do
          2 ->
            send(test, {:refresh_started, self()})

            receive do
              :respond -> worker_response(conn, @legacy, "private, no-store")
            end

          _ ->
            producer_response(conn, @expanded)
        end
      end)

    assert %{spec_version: "0.15.0"} = Capabilities.get(config, @negotiated)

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

    task = Task.async(fn -> Capabilities.get(config, @negotiated ++ [ttl_ms: 0]) end)
    assert_receive {:refresh_started, adapter}, 2_000
    send(owner, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 2_000
    assert :ets.whereis(Capabilities) == :undefined

    send(adapter, :respond)
    assert %{spec_version: "0.14.0"} = Task.await(task)

    assert %{spec_version: "0.15.0"} = Capabilities.get(config, @negotiated)
    assert %{spec_version: "0.15.0"} = Capabilities.get(config, @negotiated)
    assert :counters.get(fetches, 1) == 3
  end

  @tag :tmp_dir
  test "effective discovery requests disable Req disk caching for every form", %{tmp_dir: dir} do
    test = self()
    defaults = Req.default_options()
    Req.default_options(Keyword.merge(defaults, cache: true, cache_dir: dir))
    on_exit(fn -> Req.default_options(defaults) end)

    config =
      CapabilitiesHTTP.start(fn conn ->
        send(test, Plug.Conn.get_req_header(conn, "if-modified-since"))
        worker_response(conn, @legacy, "private, no-store")
      end)
      |> Map.put(:req_options, cache: true)

    for form <- @h6["forms"] do
      opts = options(form["name"])
      assert {:ok, %{spec_version: "0.14.0"}} = Capabilities.fetch(config, opts)

      assert %{spec_version: "0.14.0"} =
               Capabilities.get(config, opts ++ [req_options: [cache: true]])

      assert_received []
      assert_received []
      assert File.ls!(dir) == []
    end
  end

  test "credentials and transport overrides cannot read, replace or park the anonymous entry" do
    test = self()
    {:ok, status} = start_supervised({Agent, fn -> 200 end})

    config =
      CapabilitiesHTTP.start(fn conn ->
        credential =
          Plug.Conn.get_req_header(conn, "authorization") ++
            Plug.Conn.get_req_header(conn, "x-api-key")

        code = Agent.get(status, & &1)
        send(test, {:http, credential, code})

        case {credential, code} do
          {[], 200} ->
            producer_response(conn, @legacy)

          {[_], 200} ->
            producer_response(conn, @expanded)

          {_, 503} ->
            conn |> Plug.Conn.put_resp_header("cache-control", "max-age=0") |> json(%{}, 503)
        end
      end)

    Process.put(Adapter, fn req ->
      send(test, :adapter)

      {req,
       Req.Response.new(
         status: Agent.get(status, & &1),
         headers: %{"cache-control" => ["public"]},
         body: @expanded
       )}
    end)

    adapter = [adapter: Adapter]

    variants = [
      {adapter, :adapter, "0.15.0"},
      {[
         plug: fn conn ->
           send(test, :plug)
           producer_response(conn, @expanded)
         end
       ], :plug, "0.15.0"},
      {[auth: {:bearer, "test"}], {:http, ["Bearer test"], 200}, "0.15.0"},
      {[headers: [{"x-api-key", "test"}]], {:http, ["test"], 200}, "0.15.0"},
      {[connect_options: [timeout: 2_000]], {:http, [], 200}, "0.14.0"}
    ]

    for {req_options, event, version} <- variants do
      Capabilities.reset()
      opts = @negotiated ++ [req_options: req_options]
      assert %{spec_version: ^version} = Capabilities.get(config, opts)
      assert_received ^event
      assert %{spec_version: "0.14.0"} = Capabilities.get(config, @negotiated)
      assert_received {:http, [], 200}
      assert %{spec_version: ^version} = Capabilities.get(config, opts)
      assert_received ^event
      assert %{spec_version: "0.14.0"} = Capabilities.get(config, @negotiated)
      refute_received {:http, [], 200}
    end

    # Private transport failures do not inherit stale legacy legs or park anonymous reads.
    assert %{spec_version: "0.14.0"} = Capabilities.get(config)
    assert_received {:http, [], 200}
    Agent.update(status, fn _ -> 503 end)
    assert %{source: :fallback} = Capabilities.get(config, req_options: adapter)
    assert_received :adapter
    assert %{spec_version: "0.14.0"} = Capabilities.get(config)

    # A parked anonymous failure also cannot suppress an alternate transport.
    assert %{routes: []} = Capabilities.get(config, @negotiated ++ [ttl_ms: 0])
    assert_received {:http, [], 503}
    Agent.update(status, fn _ -> 200 end)

    assert %{spec_version: "0.15.0"} =
             Capabilities.get(config, @negotiated ++ [req_options: adapter])

    assert_received :adapter
    assert %{routes: []} = Capabilities.get(config, @negotiated)
    refute_received {:http, _, _}
  end

  test "unkeyed Vary and responses without public policy cannot seed shared entries" do
    test = self()

    for {headers, response_name} <- [
          {[{"cache-control", "public"}, {"vary", "X-Xochi-Spec, AcCePt"}], :vary_accept},
          {[{"cache-control", "public"}, {"vary", "*"}], :vary_all},
          {[{"cache-control", "max-age=300"}], :implicit}
        ] do
      config =
        CapabilitiesHTTP.start(fn conn ->
          accept = Plug.Conn.get_req_header(conn, "accept")
          send(test, {response_name, accept})

          conn =
            Enum.reduce(headers, conn, fn {name, value}, acc ->
              Plug.Conn.put_resp_header(acc, name, value)
            end)

          document = if accept == ["application/vnd.test+json"], do: @expanded, else: @legacy
          json(conn, document)
        end)

      for {accept, version} <- [
            {"application/json", "0.14.0"},
            {"application/vnd.test+json", "0.15.0"},
            {"application/json", "0.14.0"}
          ] do
        assert %{spec_version: ^version} =
                 Capabilities.get(
                   config,
                   @negotiated ++ [req_options: [headers: [{"accept", accept}]]]
                 )

        assert_received {^response_name, [^accept]}
      end
    end
  end

  test "a refresh failure with unkeyed Vary discards stale legs and does not park" do
    test = self()
    {:ok, status} = start_supervised({Agent, fn -> 200 end})

    config =
      CapabilitiesHTTP.start(fn conn ->
        code = Agent.get(status, & &1)
        send(test, {:http, code})

        case code do
          200 ->
            producer_response(conn, @legacy)

          503 ->
            conn
            |> Plug.Conn.put_resp_header("cache-control", "max-age=0")
            |> Plug.Conn.put_resp_header("vary", "Accept")
            |> json(%{}, 503)
        end
      end)

    assert %{spec_version: "0.14.0"} = Capabilities.get(config)
    Agent.update(status, fn _ -> 503 end)
    assert %{source: :fallback} = Capabilities.get(config, ttl_ms: 0)
    Agent.update(status, fn _ -> 200 end)
    assert %{spec_version: "0.14.0"} = Capabilities.get(config)
    assert_received {:http, 200}
    assert_received {:http, 503}
    assert_received {:http, 200}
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

  # Public direct producer policy observed in the item 315 H6 loopback report.
  defp producer_response(conn, document) do
    conn
    |> Plug.Conn.put_resp_header("cache-control", "public, max-age=300")
    |> Plug.Conn.put_resp_header("vary", "authorization, x-api-key, X-Xochi-Spec")
    |> json(document)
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
