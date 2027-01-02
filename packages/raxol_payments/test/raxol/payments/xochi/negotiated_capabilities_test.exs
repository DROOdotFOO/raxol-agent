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
          if cache_control == "private, no-store",
            do: private_fetches(order),
            else: Enum.uniq(order)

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

  for outcome <- [:private, :public, :outage] do
    @tag outcome: outcome
    test "an in-flight #{outcome} refresh leaves a replacement cache alone after owner exit",
         %{outcome: outcome} do
      test = self()
      fetches = :counters.new(1, [])

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          case :counters.get(fetches, 1) do
            2 ->
              send(test, {:refresh_started, self()})

              receive do
                :respond -> refresh_response(conn, outcome)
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

      recovered = Capabilities.get(config, @negotiated)
      assert lookup(recovered, btc_query()) == :firm_executable
      send(adapter, :respond)

      result = Task.await(task)

      if outcome == :outage do
        assert %{source: :fallback, chains: [], tokens: []} = result
      else
        assert result.spec_version == "0.14.0"
      end

      assert lookup(result, btc_query()) == :unavailable
      assert Capabilities.get(config, @negotiated) == recovered
      assert :counters.get(fetches, 1) == 3
    end
  end

  for newer <- [:private, :public] do
    @tag newer: newer
    test "an older outage cannot override a newer #{newer} refresh", %{newer: newer} do
      test = self()
      fetches = :counters.new(1, [])

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          case :counters.get(fetches, 1) do
            1 ->
              producer_response(conn, @legacy)

            2 ->
              send(test, {:outage_started, self()})

              receive do
                :respond -> refresh_response(conn, :outage)
              end

            3 ->
              refresh_response(conn, newer)
          end
        end)

      initial = Capabilities.get(config)
      assert initial.source == :live
      refute initial == Capabilities.fallback()
      task = Task.async(fn -> Capabilities.get(config, ttl_ms: 0) end)
      assert_receive {:outage_started, adapter}, 2_000

      assert Capabilities.get(config, ttl_ms: 0) == initial
      send(adapter, :respond)
      late = Task.await(task)
      if newer == :public, do: assert(late == initial), else: assert_static_fallback(late)

      assert Capabilities.get(config) == initial
      assert Capabilities.get(config) == initial
      assert :counters.get(fetches, 1) == 3
    end
  end

  for start <- [:warm, :cold], outcome <- [:private, :restricted_error] do
    @tag start: start, outcome: outcome
    test "a late #{outcome} refresh leaves newer public evidence cached from a #{start} start",
         %{start: start, outcome: outcome} do
      test = self()
      fetches = :counters.new(1, [])
      seed_count = if start == :warm, do: 1, else: 0

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          case :counters.get(fetches, 1) - seed_count do
            1 ->
              send(test, {:restricted_started, self()})

              receive do
                :respond -> refresh_response(conn, outcome)
              end

            2 ->
              producer_response(conn, @expanded)

            _ ->
              producer_response(conn, @legacy)
          end
        end)

      if start == :warm do
        assert %{spec_version: "0.14.0"} = Capabilities.get(config, @negotiated)
      end

      opts = @negotiated ++ [ttl_ms: 0]
      restricted = Task.async(fn -> Capabilities.get(config, opts) end)
      assert_receive {:restricted_started, adapter}, 2_000

      public = Capabilities.get(config, opts)
      assert lookup(public, btc_query()) == :firm_executable

      send(adapter, :respond)
      result = Task.await(restricted)

      case outcome do
        :private -> assert %{source: :live, spec_version: "0.14.0"} = result
        :restricted_error -> assert %{source: :fallback, chains: [], tokens: []} = result
      end

      assert lookup(result, btc_query()) == :unavailable
      next = Capabilities.get(config, @negotiated)
      assert next == public
      assert lookup(next, btc_query()) == :firm_executable
      assert :counters.get(fetches, 1) == seed_count + 2
    end
  end

  test "a restricted refresh evicts a failure parked under the same revision" do
    test = self()
    fetches = :counters.new(1, [])

    config =
      CapabilitiesHTTP.start(fn conn ->
        :counters.add(fetches, 1, 1)

        case :counters.get(fetches, 1) do
          2 ->
            send(test, {:restricted_started, self()})

            receive do
              :respond -> refresh_response(conn, :restricted_error)
            end

          3 ->
            refresh_response(conn, :outage)

          _ ->
            producer_response(conn, @legacy)
        end
      end)

    live = Capabilities.get(config)
    restricted = Task.async(fn -> Capabilities.get(config, ttl_ms: 0) end)
    assert_receive {:restricted_started, adapter}, 2_000

    parked = Capabilities.get(config, ttl_ms: 0)
    assert parked == %{live | routes: []}
    assert Capabilities.get(config) == parked

    send(adapter, :respond)
    assert_static_fallback(Task.await(restricted))
    assert Capabilities.get(sibling(config)) == live
    assert Capabilities.get(config) == live
    assert :counters.get(fetches, 1) == 4
  end

  for mode <- [:terminal, :public_retry, :restricted_retry] do
    @tag capture_log: true, mode: mode
    test "Finch pool unavailability during #{mode} preserves the response policy", %{mode: mode} do
      test = self()
      fetches = :counters.new(1, [])

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          if mode == :restricted_retry and :counters.get(fetches, 1) == 2 do
            refresh_response(conn, :restricted_error)
          else
            producer_response(conn, @legacy)
          end
        end)

      live = Capabilities.get(config)
      assert live.routes != []
      pool = Finch.Pool.new(config.base_url)
      {supervisor, _, _, 1, _} = Finch.Pool.Manager.get_pool_supervisor(Req.Finch, pool)
      [{shard, _, :worker, _}] = Supervisor.which_children(supervisor)

      # Leave the per-origin supervisor in place with no registered shards,
      # forcing Finch itself to return the error before dispatch.
      if mode != :restricted_retry, do: :ok = Supervisor.terminate_child(supervisor, shard)

      retry = fn
        _, %Req.Response{status: 503} when mode == :restricted_retry ->
          :ok = Supervisor.terminate_child(supervisor, shard)
          {:delay, 0}

        _, %Req.HTTPError{protocol: :http2, reason: :pool_not_available} ->
          send(test, :pool_not_available)
          {:ok, _} = Supervisor.restart_child(supervisor, shard)
          if mode == :terminal, do: false, else: {:delay, 0}

        _, %Req.Response{status: 200} ->
          false
      end

      result = Capabilities.get(config, ttl_ms: 0, req_options: [retry: retry])
      assert_received :pool_not_available
      refute_received :pool_not_available

      case mode do
        :terminal ->
          assert result == %{live | routes: []}
          assert Capabilities.get(config) == result
          assert :counters.get(fetches, 1) == 1

        :public_retry ->
          assert result == live
          assert Capabilities.get(config) == result
          assert :counters.get(fetches, 1) == 2

        :restricted_retry ->
          assert result == live
          assert :counters.get(fetches, 1) == 3
          assert Capabilities.get(config) == live
          assert :counters.get(fetches, 1) == 4
      end
    end
  end

  for {policy, headers} <- [
        private: [{"cache-control", "public, private"}],
        no_store: [{"cache-control", "public, no-store"}],
        cookie: [{"set-cookie", "session=restricted"}],
        vary: [{"vary", "Accept"}]
      ] do
    @tag headers: headers
    test "malformed JSON preserves #{policy} restrictions and the fetch error", %{
      headers: headers
    } do
      fetches = :counters.new(1, [])

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          if :counters.get(fetches, 1) in [2, 3] do
            conn
            |> Plug.Conn.put_resp_header("cache-control", "public")
            |> Plug.Conn.merge_resp_headers(headers)
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(200, "{")
          else
            producer_response(conn, @legacy)
          end
        end)

      initial = Capabilities.get(config)
      assert {:error, %Jason.DecodeError{}} = Capabilities.fetch(config)
      assert_static_fallback(Capabilities.get(config, ttl_ms: 0))
      assert Capabilities.get(sibling(config)) == initial
      assert Capabilities.get(config) == initial
      assert :counters.get(fetches, 1) == 4
    end
  end

  for retry_result <- [:closed, :public] do
    @tag capture_log: true, retry_result: retry_result
    test "a restricted response stays unshareable when retry ends with #{retry_result}",
         %{retry_result: retry_result} do
      test = self()
      fetches = :counters.new(1, [])

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          case :counters.get(fetches, 1) do
            2 -> conn |> Plug.Conn.put_resp_header("cache-control", "no-store") |> json(%{}, 503)
            3 when retry_result == :closed -> close_connection(conn)
            _ -> producer_response(conn, @legacy)
          end
        end)

      retry = fn
        _, %Req.Response{status: 503} ->
          {:delay, 0}

        _, result ->
          send(test, {:retry_result, result})
          false
      end

      initial = Capabilities.get(config)
      result = Capabilities.get(config, ttl_ms: 0, req_options: [retry: retry])

      if retry_result == :closed do
        assert_received {:retry_result, %Req.TransportError{reason: :closed}}
        assert_static_fallback(result)
      else
        assert_received {:retry_result, %Req.Response{status: 200}}
        assert result == initial
      end

      assert Capabilities.get(config) == initial
      assert Capabilities.get(config) == initial
      assert :counters.get(fetches, 1) == 4
    end
  end

  for failure <- [:partial_body, :corrupt_gzip] do
    @tag capture_log: true, failure: failure
    test "a restricted #{failure} response refuses discovery and parks nothing shared",
         %{failure: failure} do
      fetches = :counters.new(1, [])

      config =
        CapabilitiesHTTP.start(fn conn ->
          :counters.add(fetches, 1, 1)

          if :counters.get(fetches, 1) in [2, 3] do
            conn =
              conn
              |> Plug.Conn.put_resp_header("cache-control", "no-store")
              |> Plug.Conn.put_resp_content_type("application/json")

            case failure do
              :partial_body ->
                {:ok, conn} = conn |> Plug.Conn.send_chunked(200) |> Plug.Conn.chunk("{")
                close_connection(conn)

              :corrupt_gzip ->
                conn
                |> Plug.Conn.put_resp_header("content-encoding", "gzip")
                |> Plug.Conn.send_resp(200, <<31, 139, 8, 0>>)
            end
          else
            producer_response(conn, @legacy)
          end
        end)

      live = Capabilities.get(config)

      case failure do
        :partial_body ->
          assert {:error, %Req.TransportError{reason: :closed}} = Capabilities.fetch(config)

        :corrupt_gzip ->
          assert {:error, %Req.DecompressError{format: :gzip}} =
                   Capabilities.fetch(config, req_options: [compressed: true])
      end

      assert_static_fallback(Capabilities.get(config, ttl_ms: 0))
      assert Capabilities.get(sibling(config)) == live
      assert Capabilities.get(config) == live
      assert :counters.get(fetches, 1) == 4
    end
  end

  test "an unfollowed redirect evicts legacy evidence and allows immediate recovery" do
    fetches = :counters.new(1, [])

    config =
      CapabilitiesHTTP.start(fn conn ->
        :counters.add(fetches, 1, 1)

        if :counters.get(fetches, 1) == 2 do
          conn
          |> Plug.Conn.put_resp_header("cache-control", "public")
          |> Plug.Conn.put_resp_header("location", "/elsewhere")
          |> json(%{}, 302)
        else
          assert conn.request_path == "/api/capabilities"
          producer_response(conn, @legacy)
        end
      end)

    initial = Capabilities.get(config)

    assert_static_fallback(Capabilities.get(config, ttl_ms: 0, req_options: [redirect: false]))

    assert Capabilities.get(config) == initial
    assert Capabilities.get(config) == initial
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

  test "a refresh failure with unkeyed Vary discards stale legs and parks nothing shared" do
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
    assert %{spec_version: "0.14.0"} = Capabilities.get(sibling(config))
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

  defp refresh_response(conn, :private), do: worker_response(conn, @legacy, "private, no-store")
  defp refresh_response(conn, :public), do: producer_response(conn, @legacy)

  defp refresh_response(conn, :outage),
    do: conn |> Plug.Conn.put_resp_header("cache-control", "max-age=0") |> json(%{}, 503)

  defp refresh_response(conn, :restricted_error),
    do: conn |> Plug.Conn.put_resp_header("cache-control", "no-store") |> json(%{}, 503)

  defp assert_static_fallback(caps) do
    assert caps == Capabilities.fallback()
    assert lookup(caps, btc_query()) == :unavailable
  end

  defp close_connection(%Plug.Conn{adapter: {Plug.Cowboy.Conn, %{pid: pid}}} = conn) do
    Process.exit(pid, :kill)
    conn
  end

  defp compose("document_0_14"), do: @legacy
  defp compose("document_0_15"), do: @expanded

  defp compose(document) do
    endpoints = if document["spec_version"] == "0.15.0", do: @expanded, else: @legacy
    Map.merge(Map.take(endpoints, ["chains", "tokens"]), document)
  end

  defp private_fetches(order) do
    {fetches, _seen} =
      Enum.flat_map_reduce(order, false, fn
        "default", true -> {[], true}
        "default", false -> {["default"], true}
        name, seen -> {[name], seen}
      end)

    fetches
  end

  # Shares the anonymous entry with `config` and nothing private: a failure
  # parked for `config` alone cannot answer it.
  defp sibling(config), do: Map.put(config, :req_options, receive_timeout: 5_000)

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
