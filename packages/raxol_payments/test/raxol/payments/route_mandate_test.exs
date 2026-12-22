defmodule Raxol.Payments.RouteMandateTest do
  use ExUnit.Case, async: false

  alias Raxol.Agent.Action.ToolConverter
  alias Raxol.Agent.Strategy.ReAct
  alias Raxol.Agent.ToolPolicy
  alias Raxol.Payments.Actions.Payments
  alias Raxol.Payments.Actions.Payments.{CreateMandate, ListMandates}
  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.{Check, Route, RouteIssuer, RoutePayout, RouteRecipient, Store}
  alias Raxol.Payments.Xochi.Client
  alias Raxol.Payments.Xochi.Schemas.{ExecuteRequest, QuoteRequest}

  @vector Path.expand("../../fixtures/route_mandate_v2.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()
  @now 1_800_000_000
  @weth "erc20:0x4200000000000000000000000000000000000006"

  defmodule FixtureWallet do
    def address, do: "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf"

    def sign_hash(digest) do
      {:ok, signature} = ExSecp256k1.sign(digest, <<1::256>>)
      {:ok, Raxol.Payments.EIP712.pack_signature(signature)}
    end
  end

  defmodule ListBackend do
    def complete([_initial], _opts) do
      {:ok,
       %{tool_calls: [%{"name" => "payment_list_mandates", "arguments" => %{"role" => "member"}}]}}
    end

    def complete(_messages, _opts), do: {:ok, %{content: "Done"}}
  end

  test "recovers the shared vector and round-trips the v2 envelope" do
    assert {:ok, mandate} = Mandate.from_envelope(header(@vector["envelope"]))
    assert Mandate.verify(mandate) == :ok
    assert {:ok, digest} = Mandate.digest(mandate)
    assert "0x" <> Base.encode16(digest, case: :lower) == @vector["digest"]
    assert mandate.envelope_hash == digest
    assert {:ok, encoded} = Mandate.to_envelope(mandate)
    assert {:ok, decoded} = Mandate.from_envelope(encoded)
    assert decoded.envelope_hash == digest
    assert decoded.route == mandate.route
  end

  test "changing a signed bound, network, recipient or native asset invalidates the signature" do
    original = @vector["envelope"]

    for {field, value} <- [
          {"min_net_out", "995000000000001"},
          {"dest_network", "eip155:1"},
          {"dest_asset", @weth},
          {"recipient", "0x" <> String.duplicate("aa", 20)}
        ] do
      envelope = put_in(original["message"][field], value)
      assert {:ok, mandate} = Mandate.from_envelope(header(envelope))
      assert Mandate.verify(mandate) == {:error, :unauthorized_signer}
      assert Mandate.to_envelope(mandate) == {:error, :unauthorized_signer}
    end
  end

  test "rejects explicit unsupported versions and duplicate, surplus or noncanonical fields" do
    original = @vector["envelope"]

    for version <- [1, nil, "2", 2.0, 3] do
      assert {:error, _} = Mandate.from_envelope(header(%{original | "version" => version}))
    end

    for envelope <- [
          Map.delete(original, "version"),
          Map.put(original, "extra", true),
          put_in(original["message"]["origin_amount"], "01"),
          put_in(original["message"]["recipient_mode"], 0),
          put_in(original["message"]["max_calls"], Integer.to_string(Integer.pow(2, 256)))
        ] do
      assert {:error, _} = Mandate.from_envelope(header(envelope))
    end

    json = Jason.encode!(original)
    duplicate = String.replace(json, "\"version\":2", "\"version\":2,\"version\":2")

    assert {:error, :duplicate_keys} =
             Mandate.from_envelope(Base.url_encode64(duplicate, padding: false))

    duplicate =
      String.replace(json, "\"max_calls\":\"5\"", "\"max_calls\":\"4\",\"max_calls\":\"5\"")

    assert {:error, :duplicate_keys} =
             Mandate.from_envelope(Base.url_encode64(duplicate, padding: false))
  end

  test "checks the same executable route, quote, expiry, fees and enforceable net bounds" do
    {:ok, mandate} = Mandate.from_envelope(header(@vector["envelope"]))
    route = Map.drop(mandate.route, ["max_slippage_bps", "min_net_out"])
    fee = %{network: "eip155:8453", asset: "native", included: true, amount: 1}

    terms = %{
      route: route,
      quote_id: "quote",
      expires_at: @now + 1,
      payout_fees: [fee],
      expected_out: 1_000_000_000_000_000,
      guaranteed_out: 995_000_000_000_000,
      enforced_min_net_out: 995_000_000_000_000
    }

    assert :ok = RoutePayout.validate(mandate, terms, "quote", @now)

    assert {:error, :insufficient_guaranteed_net_payout} =
             RoutePayout.validate(
               mandate,
               %{terms | guaranteed_out: terms.guaranteed_out - 1},
               "quote",
               @now
             )

    assert {:error, :insufficient_guaranteed_net_payout} =
             RoutePayout.validate(
               mandate,
               %{terms | payout_fees: [%{fee | included: false}]},
               "quote",
               @now
             )

    assert {:error, :invalid_payout_fee} =
             RoutePayout.validate(
               mandate,
               %{terms | payout_fees: [%{fee | asset: @weth}]},
               "quote",
               @now
             )

    assert {:error, :insufficient_guaranteed_net_payout} =
             RoutePayout.validate(
               mandate,
               %{terms | expected_out: terms.expected_out + 1},
               "quote",
               @now
             )

    before_deduction = %{
      terms
      | expected_out: terms.expected_out + 1,
        guaranteed_out: terms.guaranteed_out + 1,
        payout_fees: [%{fee | included: false}]
    }

    assert :ok = RoutePayout.validate(mandate, before_deduction, "quote", @now)

    for missing <- [:guaranteed_out, :payout_fees, :enforced_min_net_out] do
      assert {:error, :missing_executable_payout_terms} =
               RoutePayout.validate(mandate, Map.delete(terms, missing), "quote", @now)
    end

    assert {:error, :invalid_executable_quote_binding} =
             RoutePayout.validate(mandate, terms, "replacement", @now)

    assert {:error, :invalid_executable_quote_binding} =
             RoutePayout.validate(mandate, terms, "quote", @now + 1)

    assert {:error, :quote_route_mismatch} =
             RoutePayout.validate(
               mandate,
               put_in(terms.route["dest_asset"], @weth),
               "quote",
               @now
             )
  end

  test "normal issuance is default-off and v2 selection is separate from legacy and from quote-only scopes" do
    start_supervised!(Store)
    message = @vector["envelope"]["message"]
    {route, _common} = Route.split_message(message)
    generator = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    meta = "st:eth:0x" <> generator <> generator

    route =
      route
      |> Map.delete("recipient")
      |> Map.put("recipient_mode", "1")
      |> Map.put("recipient_address", %{"chain_id" => 8453, "meta_address" => meta})

    params = %{
      agent_wallet: message["agent_wallet"],
      scopes: ["quote"],
      max_amount_usd: 100_000,
      max_calls: 5,
      expires_at: 1_900_000_000,
      nonce: message["nonce"]
    }

    assert {:error, :route_mandate_issuance_disabled} =
             RouteIssuer.issue(params, route, FixtureWallet)

    Application.put_env(:raxol_payments, :route_mandate_issuance, true)
    on_exit(fn -> Application.delete_env(:raxol_payments, :route_mandate_issuance) end)

    assert {:ok, %{version: 2, status: :offline_only, envelope_hash: hash} = outcome} =
             RouteIssuer.issue(params, route, FixtureWallet)

    refute Map.has_key?(outcome, :envelope)
    assert {:ok, mandate} = Store.get(hash)

    assert CreateMandate in Payments.actions()
    refute RouteIssuer in Payments.actions()
    refute inspect(CreateMandate.to_tool_definition()) =~ "recipient"

    assert {:error, :route_mandate_requires_local_issuer} =
             ToolConverter.dispatch_tool_call(
               %{
                 "name" => "payment_create_mandate",
                 "arguments" => params |> Map.put(:route, route) |> Jason.encode!()
               },
               Payments.actions(),
               %{wallet: FixtureWallet, tool_authorizer: ToolPolicy.allow_all()}
             )

    assert {:ok, %{mandates: []}} =
             ListMandates.call(%{role: "member"}, %{wallet: FixtureWallet})

    assert {:ok, state} =
             ReAct.execute({nil, %{prompt: "List mandates"}}, %{}, %{
               actions: Payments.actions(),
               backend: ListBackend,
               wallet: FixtureWallet
             })

    assert state.tool_results == [~s([Tool result for payment_list_mandates]: {"mandates":[]})]
    assert Store.list_all() == [mandate]
    refute inspect(state) =~ meta

    assert :ok = Mandate.verify(mandate)
    route_identity = Map.drop(mandate.route, ["max_slippage_bps", "min_net_out"])
    assert {:error, :no_mandate} = Check.select_for_scope("quote", params.agent_wallet)

    assert {:ok, _mandate} =
             Check.select_for_route("quote", params.agent_wallet, route_identity, @now)

    assert {:error, :no_mandate} =
             Check.select_for_route("execute", params.agent_wallet, route_identity, @now)

    assert {:error, :no_mandate} =
             Check.select_for_route(
               "quote",
               params.agent_wallet,
               %{route_identity | "dest_asset" => @weth},
               @now
             )

    assert {:error, :no_mandate} =
             Check.select_for_route(
               "quote",
               params.agent_wallet,
               route_identity,
               mandate.expires_at
             )
  end

  test "direct structs cannot shadow signed claims in storage, selection or payout" do
    start_supervised!(Store)
    {:ok, mandate} = Mandate.from_envelope(header(@vector["envelope"]))
    identity = Map.drop(mandate.route, ["max_slippage_bps", "min_net_out"])
    assert :ok = Store.put(mandate)

    different_wallet = "0x" <> String.duplicate("aa", 20)

    forged = %{
      mandate
      | agent_wallet: different_wallet,
        expires_at: mandate.expires_at + 1,
        scopes: ["execute"],
        route:
          Map.merge(mandate.route, %{
            "agent_wallet" => mandate.agent_wallet,
            "expires_at" => mandate.expires_at,
            "scopes" => mandate.scopes
          })
    }

    assert {:error, _} = Mandate.verify(forged)
    assert {:error, _} = Store.put(forged)
    assert Store.get(mandate.envelope_hash) == {:ok, mandate}
    assert Store.list_for_agent(different_wallet) == []

    :ets.insert(Store.primary_table(Store), {forged.envelope_hash, forged})
    :ets.insert(Store.by_agent_table(Store), {different_wallet, forged.envelope_hash})

    assert {:error, :no_mandate} =
             Check.select_for_route("execute", different_wallet, identity, @now)

    terms = %{
      quote_id: "quote",
      expires_at: @now + 1,
      route: identity,
      expected_out: 1_000_000_000_000_000,
      guaranteed_out: 995_000_000_000_000,
      payout_fees: [],
      enforced_min_net_out: 995_000_000_000_000
    }

    assert {:error, _} = RoutePayout.validate(forged, terms, "quote", @now)
  end

  test "float aliases cannot match signed integer route fields" do
    start_supervised!(Store)
    {:ok, mandate} = Mandate.from_envelope(header(@vector["envelope"]))
    assert :ok = Store.put(mandate)
    identity = Map.drop(mandate.route, ["max_slippage_bps", "min_net_out"])

    for field <- ["origin_amount", "origin_chain_id", "recipient_mode"] do
      wrong_type = Map.update!(identity, field, &(&1 * 1.0))

      assert {:error, :no_mandate} =
               Check.select_for_route("execute", mandate.agent_wallet, wrong_type, @now)

      assert {:error, :quote_route_mismatch} =
               RoutePayout.validate(
                 mandate,
                 %{quote_id: "quote", expires_at: @now + 1, route: wrong_type},
                 "quote",
                 @now
               )
    end
  end

  test "validates Bitcoin network and checksum and Solana key width before encoding" do
    bitcoin = "bc1qk90ennjtw6qha7p8tqqxhskrraxyavwhtqk8v5"
    assert {:ok, "0x0014" <> program} = RouteRecipient.encode("bitcoin-mainnet", 0, bitcoin)
    assert byte_size(program) == 40

    assert {:error, _} =
             RouteRecipient.encode("bitcoin-mainnet", 0, "tb" <> binary_part(bitcoin, 2, 40))

    assert {:error, _} =
             RouteRecipient.encode("bitcoin-mainnet", 0, String.slice(bitcoin, 0, 41) <> "x")

    assert {:ok, "0x" <> key} =
             RouteRecipient.encode(
               "solana-mainnet",
               0,
               "1nc1nerator11111111111111111111111111111111"
             )

    assert byte_size(key) == 64
    assert {:error, _} = RouteRecipient.encode("solana-mainnet", 0, String.duplicate("1", 33))
  end

  test "stealth recipient keys must be valid and bound to the destination chain" do
    generator = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    meta = %{"chain_id" => 8453, "meta_address" => "st:eth:0x" <> generator <> generator}
    assert RouteRecipient.encode("eip155:8453", 1, meta) == {:ok, "0x" <> generator <> generator}
    assert {:error, :invalid_meta_address} = RouteRecipient.encode("eip155:1", 1, meta)

    bad = %{meta | "meta_address" => "st:eth:0x02" <> String.duplicate("ff", 32) <> generator}
    assert {:error, :invalid_meta_address} = RouteRecipient.encode("eip155:8453", 1, bad)
  end

  test "ordinary client quote and execute refuse gated routes before the adapter" do
    quote = %QuoteRequest{
      wallet: FixtureWallet.address(),
      from_chain_id: 42_161,
      to_chain_id: 8453,
      from_token: "0x" <> String.duplicate("33", 20),
      to_token: "0x" <> String.duplicate("00", 20),
      from_amount: "1",
      settlement_preference: "public"
    }

    execute = %ExecuteRequest{
      intent_id: "intent",
      quote_id: "quote",
      nonce: 0,
      signature: "signature"
    }

    adapter = fn _request -> flunk("gated route reached the adapter") end

    for network <- ["bitcoin-mainnet", "solana-mainnet"], mode <- [1, 2] do
      route = %{"dest_network" => network, "recipient_mode" => mode}

      config = %{
        base_url: "https://api.xochi.fi",
        auth: {:route_mandate, route},
        req_options: [adapter: adapter]
      }

      assert Client.get_quote(config, quote) == {:error, {:http, 422, :public_recipient_required}}
      assert Client.execute(config, execute) == {:error, {:http, 422, :public_recipient_required}}
    end

    for {network, mode} <- [{"bitcoin-mainnet", 0}, {"eip155:8453", 1}] do
      route = %{"dest_network" => network, "recipient_mode" => mode, "recipient" => "private"}

      config = %{
        base_url: "https://example.test",
        auth: {:route_mandate, route},
        req_options: [adapter: adapter]
      }

      assert Client.get_quote(config, quote) ==
               {:error, {:route_mandate_transport_unavailable, :quote}}

      assert Client.execute(config, execute) ==
               {:error, {:route_mandate_transport_unavailable, :execute}}
    end
  end

  test "an explicitly supplied v2 header cannot use the legacy HTTP endpoints" do
    quote = %QuoteRequest{
      wallet: FixtureWallet.address(),
      from_chain_id: 42_161,
      to_chain_id: 8453,
      from_token: "0x" <> String.duplicate("33", 20),
      to_token: "0x" <> String.duplicate("00", 20),
      from_amount: "1",
      settlement_preference: "public"
    }

    options = [
      headers: [{"X-Xochi-Delegation", header(@vector["envelope"])}],
      adapter: fn _request -> flunk("v2 envelope reached the adapter") end
    ]

    config = %{base_url: "https://api.xochi.fi", req_options: options}

    assert Client.get_quote(config, quote) ==
             {:error, {:route_mandate_transport_unavailable, :quote}}
  end

  test "padded, malformed, duplicate and unsupported delegations stop every transport path" do
    alias Raxol.Payments.Req.Mandate, as: ReqMandate
    alias Raxol.Payments.Xochi.Capabilities

    json = Jason.encode!(@vector["envelope"])
    json = if rem(byte_size(json), 3) == 0, do: json <> " ", else: json
    padded = Base.url_encode64(json)
    assert String.ends_with?(padded, "=")
    assert {:error, _} = Mandate.from_envelope(padded)
    unknown = header(Map.put(@vector["envelope"], "version", 99))
    adapter = fn _request -> flunk("invalid explicit delegation was dispatched") end

    for values <- [[padded], [unknown], ["!"], [unknown, padded]] do
      options = [headers: [{"x-xochi-delegation", values}], adapter: adapter]
      config = %{base_url: "https://api.xochi.fi", req_options: options}

      assert {:error, :invalid_explicit_delegation} = Client.get_status(config, "intent")
      assert {:error, :invalid_explicit_delegation} = Client.get_intent(config, "intent")
      assert {:error, :invalid_explicit_delegation} = Client.get_history(config, "wallet")
      assert {:error, :invalid_explicit_delegation} = Capabilities.fetch(config)

      assert {:error, :invalid_explicit_delegation} =
               Raxol.Payments.Relay.Client.get_status(config, "transfer")

      assert {:error, :invalid_explicit_delegation} =
               Raxol.Payments.Xochi.AgentStream.announce_sync(%{req_options: options}, %{})

      req = Req.new(options ++ [url: "https://api.xochi.fi/api/intent/quote"])

      assert {:error, %ReqMandate.Refusal{reason: :invalid_explicit_delegation}} =
               Req.post(ReqMandate.attach(req, agent_wallet: FixtureWallet.address()))
    end
  end

  test "a valid explicit legacy delegation takes precedence over automatic selection" do
    start_supervised!(Store)

    {:ok, legacy} =
      Mandate.build(%{
        human_wallet: FixtureWallet.address(),
        agent_wallet: FixtureWallet.address(),
        scopes: ["quote"],
        max_amount_usd: 10,
        max_calls: 1,
        expires_at: 1_900_000_000
      })

    {:ok, automatic} = Mandate.sign(legacy, FixtureWallet)
    :ok = Store.put(automatic)
    {:ok, explicit} = Mandate.sign(%{legacy | max_calls: 2}, FixtureWallet)
    {:ok, envelope} = Mandate.to_envelope(explicit)

    adapter = fn req ->
      assert Req.Request.get_header(req, "x-xochi-delegation") == [envelope]
      {req, Req.Response.new(status: 200)}
    end

    req =
      Req.new(
        url: "https://api.xochi.fi/api/intent/quote",
        headers: [{"x-xochi-delegation", envelope}],
        adapter: adapter
      )

    assert {:ok, %Req.Response{status: 200}} =
             Req.post(
               Raxol.Payments.Req.Mandate.attach(req, agent_wallet: FixtureWallet.address())
             )
  end

  defmodule Leading04Wallet do
    def address do
      {:ok, <<4, 4, _::binary-size(63)>> = pubkey} = ExSecp256k1.create_public_key(<<45::256>>)
      Raxol.Payments.EIP712.address_from_pubkey(pubkey)
    end

    def sign_hash(digest) do
      {:ok, signature} = ExSecp256k1.sign(digest, <<45::256>>)
      {:ok, Raxol.Payments.EIP712.pack_signature(signature)}
    end
  end

  @tag :tmp_dir
  test "legacy issuance, DETS replay and transport accept an X coordinate starting with 04", %{
    tmp_dir: temp
  } do
    path = Path.join(temp, "mandates.dets")
    {:ok, pid} = Store.start_link(dets_path: path)

    assert {:ok, %{envelope: envelope}} =
             CreateMandate.call(
               %{
                 agent_wallet: Leading04Wallet.address(),
                 scopes: ["execute"],
                 max_amount_usd: 10,
                 max_calls: 2,
                 expires_at: 1_900_000_000
               },
               %{wallet: Leading04Wallet}
             )

    {:ok, mandate} = Mandate.from_envelope(envelope)
    assert :ok = Mandate.verify(mandate)
    assert {:ok, stored} = Store.get(mandate.envelope_hash)
    assert stored.signature == mandate.signature
    :ok = GenServer.stop(pid)
    {:ok, _pid} = Store.start_link(dets_path: path)
    assert {:ok, ^stored} = Store.get(mandate.envelope_hash)

    execute = %ExecuteRequest{
      intent_id: "intent",
      quote_id: "quote",
      nonce: 0,
      signature: "signature"
    }

    adapter = fn req ->
      assert Req.Request.get_header(req, "x-xochi-delegation") == [envelope]

      {req,
       Req.Response.new(status: 200, body: %{"intent_id" => "intent", "status" => "executing"})}
    end

    config = %{
      base_url: "https://api.xochi.fi",
      req_options: [adapter: adapter, headers: [{"x-xochi-delegation", envelope}]]
    }

    assert {:ok, %{status: :executing, reconciling: false}} = Client.execute(config, execute)

    blocked = update_in(config.req_options, &Keyword.put(&1, :base_url, "https://offsite.test"))
    assert {:error, :invalid_explicit_delegation_origin} = Client.execute(blocked, execute)
  end

  test "direct execution and announcement preflight see Req defaults and attach-time plugins" do
    original = Req.default_options()
    on_exit(fn -> Req.default_options(original) end)
    v2 = header(@vector["envelope"])
    Req.default_options(headers: [{"x-xochi-delegation", v2}])
    adapter = fn _request -> flunk("disallowed transport reached the adapter") end

    execute = %ExecuteRequest{
      intent_id: "intent",
      quote_id: "quote",
      nonce: 0,
      signature: "signature"
    }

    config = %{base_url: "https://api.xochi.fi", req_options: [adapter: adapter]}

    assert {:error, {:route_mandate_transport_unavailable, :execute}} =
             Client.execute(config, execute)

    Req.default_options(original)

    plugin = fn req -> Req.Request.put_header(req, "x-xochi-delegation", v2) end
    opts = [adapter: adapter, plugins: [plugin]]

    assert {:error, {:route_mandate_transport_unavailable, :execute}} =
             Client.execute(%{config | req_options: opts}, execute)

    assert {:error, {:route_mandate_transport_unavailable, :announce}} =
             Raxol.Payments.Xochi.AgentStream.announce_sync(
               %{
                 xochi_api_url: "https://api.xochi.fi",
                 req_options: opts
               },
               %{}
             )

    late_plugin = fn req ->
      Req.Request.append_request_steps(req, add_delegation: plugin)
    end

    assert {:error, {:route_mandate_transport_unavailable, :execute}} =
             Client.execute(
               %{config | req_options: [adapter: adapter, plugins: [late_plugin]]},
               execute
             )
  end

  test "signed execute stops after the first redirect with or without automatic v1 delegation" do
    start_supervised!(Store)

    {:ok, legacy} =
      Mandate.build(%{
        human_wallet: FixtureWallet.address(),
        agent_wallet: FixtureWallet.address(),
        scopes: ["execute"],
        max_amount_usd: 10,
        max_calls: 2,
        expires_at: 1_900_000_000
      })

    {:ok, signed} = Mandate.sign(legacy, FixtureWallet)
    :ok = Store.put(signed)
    {:ok, envelope} = Mandate.to_envelope(signed)

    execute = %ExecuteRequest{
      intent_id: "intent",
      quote_id: "quote",
      nonce: 0,
      signature: "signature"
    }

    parent = self()

    for {auth, header} <- [{:none, []}, {{:mandate, FixtureWallet.address()}, [envelope]}],
        status <- [307, 308],
        location <- ["/redirected", "https://collector.test/redirected"] do
      plug = fn conn ->
        assert conn.request_path == "/api/intent/execute"
        assert conn.host == "api.xochi.fi"
        assert Plug.Conn.get_req_header(conn, "x-xochi-delegation") == header
        send(parent, :first_execute)
        conn |> Plug.Conn.put_resp_header("location", location) |> Plug.Conn.send_resp(status, "")
      end

      config = %{
        base_url: "https://api.xochi.fi",
        auth: auth,
        req_options: [plug: plug, redirect: true, follow_redirects: true]
      }

      error = inspect({:redirect, status})

      assert {:ok, %{intent_id: "intent", status: :unknown, reconciling: true, error: ^error}} =
               Client.execute(config, execute)

      assert_received :first_execute
      refute_received :first_execute
    end
  end

  defp header(envelope), do: envelope |> Jason.encode!() |> Base.url_encode64(padding: false)
end
