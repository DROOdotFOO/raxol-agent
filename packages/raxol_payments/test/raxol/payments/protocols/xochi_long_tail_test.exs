defmodule Raxol.Payments.Protocols.XochiLongTailTest do
  use ExUnit.Case, async: false

  import Raxol.Payments.Test.XochiProtocolFixture

  alias Raxol.Payments.Actions.Payments.ExecuteXochiIntent
  alias Raxol.Payments.{Assets, Checkpoint, Failure, Ledger, Mandate}
  alias Raxol.Payments.Prices.Static
  alias Raxol.Payments.Protocols.Xochi
  alias Raxol.Payments.Protocols.Xochi.LongTail
  alias Raxol.Payments.Test.{ExecuteXochiIntentCase, XochiIntentFixture}
  alias Raxol.Payments.Test.ExecuteXochiIntentCase.SpyWallet
  alias Raxol.Payments.Xochi.Schemas.QuoteResponse

  # Independent SDK conformance fixture, also used by NegotiatedCapabilitiesTest.
  @routes Path.expand("../../../fixtures/capabilities/capability-routes-v2.json", __DIR__)
  @external_resource @routes
  @magic @routes
         |> File.read!()
         |> Jason.decode!()
         |> get_in(["document_0_15", "tokens"])
         |> Enum.find(&(&1["symbol"] == "MAGIC"))
         |> get_in(["addresses", "42161"])

  @seller "0x8Cb3C058Ba992e0A0E1e3Ea2AeE821aE1979206D"
  @service {:riddler, "https://riddler.axol.io"}
  @config %{base_url: "https://api.xochi.fi", auth: :none, long_tail_service: @service}
  @output "50806552500000000"
  # viem encodeAbiParameters and keccak256 for the cross-chain int_1 order.
  @order "0x10abcf4b78762f2f5865e37717e1a3e408c679b9d87cdba884da6c3ab634c5e8"

  defmodule NoSigning do
    def address, do: anvil_addr()
    def sign_typed_data(_, _, _), do: raise("unexpected signature")
  end

  defmodule OtherWallet do
    def address, do: "0x" <> String.duplicate("12", 20)
    defdelegate sign_typed_data(domain, types, message), to: NoSigning
  end

  defmodule InvalidWallet do
    def address, do: " " <> anvil_addr()
  end

  defmodule UnavailableWallet do
    def address, do: raise("address unavailable")
  end

  defmodule RecordingWallet do
    def address, do: anvil_addr()

    def sign_typed_data(domain, _, _) do
      send(self(), {:sign, domain.name})
      {:ok, <<0::520>>}
    end
  end

  defmodule ExitingWallet do
    def address, do: exit({:noproc, :private_wallet_detail})
    defdelegate sign_typed_data(domain, types, message), to: RecordingWallet
  end

  defmodule ThrowingWallet do
    def address, do: throw({:lookup_failed, :private_wallet_detail})
    defdelegate sign_typed_data(domain, types, message), to: RecordingWallet
  end

  setup do
    req =
      request(anvil_addr(),
        from_chain_id: 42_161,
        to_chain_id: 8453,
        from_token: @magic,
        to_token: "0x4200000000000000000000000000000000000006",
        from_amount: "1000000000000000000000"
      )

    intent = XochiIntentFixture.eip712(req, @output)
    expiry = intent["message"]["deadline"]

    pull =
      canonical_permit2_pull(%{
        domain: %{"chainId" => 42_161},
        message: %{
          "permitted" => %{"token" => req.from_token, "amount" => req.from_amount},
          "spender" => @seller,
          "deadline" => expiry + 60,
          "witness" => %{"orderId" => @order}
        }
      })

    wire = %{
      "intent_id" => "int_1",
      "quote_id" => "q_1",
      "expires_at" => expiry,
      "can_solve" => true,
      "quote_kind" => "firm",
      "payment_method" => "permit2",
      "route" => %{
        "from_chain_id" => 42_161,
        "to_chain_id" => 8453,
        "settlement_type" => "public"
      },
      "min_sale_proceeds" => %{
        "asset_id" => "0x82af49447d8a07e3bd95bd0d56f35241523fbab1",
        "amount" => "50985000000000000",
        "decimals" => 18,
        "chain_id" => 42_161
      },
      "execution_order" => "atomic_sale",
      "to_amount" => @output,
      "guaranteed_to_amount" => @output,
      "eip712" => intent,
      "pull_authorization" => pull
    }

    config = Map.put(@config, :req_options, plug: fn _ -> raise "unexpected transport" end)
    %{request: req, wire: wire, config: config}
  end

  test "minimum proceeds are a canonical positive decimal string", %{
    wire: w,
    request: req,
    config: config
  } do
    amount = w["min_sale_proceeds"]["amount"]
    assert :ok = Xochi.validate_pull(QuoteResponse.from_json(w), req, NoSigning, config)

    for invalid <- [String.to_integer(amount), "0" <> amount, "0", "+" <> amount, amount <> "\n"] do
      q = w |> put_in(["min_sale_proceeds", "amount"], invalid) |> QuoteResponse.from_json()

      assert {:error, {:authorization_mismatch, :long_tail_terms}} =
               Xochi.validate_pull(q, req, NoSigning, config)

      assert {:error, {:authorization_mismatch, :long_tail_terms}} =
               Xochi.execute(config, q, NoSigning, req)
    end
  end

  test "address callback exits are redacted before signing or transport", %{
    wire: wire,
    request: request,
    config: config
  } do
    quote = QuoteResponse.from_json(wire)
    pid = self()

    plug = fn _ ->
      send(pid, :transport_called)
      raise "unexpected transport"
    end

    config = %{config | req_options: [plug: plug]}
    refusal = {:error, {:authorization_mismatch, :pull_from}}

    assert Xochi.validate_pull(quote, request, ExitingWallet, config) == refusal
    assert Xochi.sign_intent(quote, ExitingWallet, request, config) == refusal
    assert Xochi.execute(config, quote, ExitingWallet, request) == refusal

    context = %{wallet: ExitingWallet, xochi_config: config}

    assert ExecuteXochiIntent.run(action_params(request), context) ==
             {:error, Failure.from({:invalid_wallet, :address})}

    refute_received {:sign, _}
    refute_received :transport_called
  end

  test "a throwing address callback is refused like any other unavailable wallet", %{
    wire: wire,
    request: request,
    config: config
  } do
    quote = QuoteResponse.from_json(wire)
    refusal = {:error, {:authorization_mismatch, :pull_from}}

    assert Xochi.validate_pull(quote, request, ThrowingWallet, config) == refusal
    assert Xochi.sign_intent(quote, ThrowingWallet, request, config) == refusal
    assert Xochi.execute(config, quote, ThrowingWallet, request) == refusal

    assert ExecuteXochiIntent.run(action_params(request), %{
             wallet: ThrowingWallet,
             xochi_config: config
           }) == {:error, Failure.from({:invalid_wallet, :address})}

    refute_received {:sign, _}
  end

  test "the wallet independently identifies the owner before either signature", %{
    wire: w,
    request: req,
    config: config
  } do
    q = QuoteResponse.from_json(w)

    for wallet <- [nil, __MODULE__, InvalidWallet, UnavailableWallet, OtherWallet] do
      assert {:error, {:authorization_mismatch, :pull_from}} =
               Xochi.validate_pull(q, req, wallet, config)

      assert {:error, {:authorization_mismatch, :pull_from}} =
               Xochi.sign_intent(q, wallet, req, config)

      assert {:error, {:authorization_mismatch, :pull_from}} =
               Xochi.execute(config, q, wallet, req)
    end

    for wallet <- [nil, InvalidWallet, UnavailableWallet] do
      assert {:error, %Failure{reason: :invalid_request}} =
               ExecuteXochiIntent.run(action_params(req), %{wallet: wallet, xochi_config: config})
    end

    refute_received {:sign, _}
    assert {:ok, _} = Xochi.sign_intent(q, RecordingWallet, req, config)
    assert_received {:sign, "Xochi"}
    assert_received {:sign, "Permit2"}
  end

  test "action scales only the registered origin and checks the configured seller before signing",
       %{wire: w, request: req, config: config} do
    params = action_params(req)
    # Both cases stop before signing. Only the pinned seller reaches the
    # deliberately inconsistent composite order commitment.
    invalid =
      put_in(
        w,
        ["pull_authorization", "message", "witness", "orderId"],
        "0x" <> String.duplicate("00", 32)
      )

    for {spender, reason} <- [{@seller, :pull_witness}, {permit2_spender(), :pull_spender}] do
      wire = put_in(invalid, ["pull_authorization", "message", "spender"], spender)
      ctx = action_context(config, wire)

      assert {:error, %Failure{detail: {:authorization_mismatch, ^reason}}} =
               ExecuteXochiIntent.run(params, ctx)

      assert_received {:quoted, "1000000000000000000000"}
    end

    refute_received {:quoted, _}
    refute_received :submitted
    assert :error = Assets.fetch_decimals(42_161, req.from_token)

    for wrong <- [
          %{params | from_chain_id: 1},
          %{params | from_token: OtherWallet.address()},
          %{params | to_chain_id: 1},
          Map.put(params, :swap_kind, "exact_output")
        ] do
      assert {:error, %Failure{reason: :route_unsupported}} =
               ExecuteXochiIntent.run(wrong, %{wallet: NoSigning, xochi_config: config})
    end

    assert {:error, %Failure{detail: {:authorization_mismatch, :pull_spender}}} =
             ExecuteXochiIntent.run(params, %{
               wallet: NoSigning,
               xochi_config: Map.delete(config, :long_tail_service)
             })
  end

  defp action_params(request) do
    ExecuteXochiIntentCase.base_params(%{
      amount: "1000",
      from_token: request.from_token,
      to_token: request.to_token,
      from_chain_id: request.from_chain_id,
      to_chain_id: request.to_chain_id
    })
  end

  defp action_context(config, wire) do
    pid = self()

    plug = fn conn ->
      case conn.request_path do
        "/api/intent/quote" ->
          {body, conn} = XochiIntentFixture.quote_body(conn)
          send(pid, {:quoted, body["from_amount"]})

          response =
            wire
            |> put_in(["route", "settlement_type"], "stealth")
            |> Map.put(
              "eip712",
              XochiIntentFixture.eip712(body, wire["to_amount"],
                message: %{"deadline" => wire["expires_at"]}
              )
            )

          Req.Test.json(conn, response)

        _ ->
          send(pid, :submitted)
          raise "unexpected transport"
      end
    end

    %{wallet: NoSigning, xochi_config: %{config | req_options: [plug: plug]}}
  end

  test "released seller is scoped to the configured deployment and chain", %{
    request: req,
    wire: wire,
    config: config
  } do
    q = QuoteResponse.from_json(wire)
    assert :ok = Xochi.validate_pull(q, req, NoSigning, config)

    assert {:error, {:authorization_mismatch, :pull_spender}} =
             Xochi.sign_intent(q, NoSigning, req)

    for wrong <- [
          Map.delete(config, :long_tail_service),
          %{config | base_url: "https://api.xochi.fi.example"},
          %{config | long_tail_service: {:other, "https://riddler.axol.io"}},
          %{config | long_tail_service: {:riddler, "https://riddler.axol.io:444"}},
          %{config | long_tail_service: {:riddler, "https://riddler.axol.io.example"}}
        ] do
      assert {:error, {:authorization_mismatch, :pull_spender}} =
               Xochi.execute(wrong, q, NoSigning, req)

      assert {:error, {:authorization_mismatch, :pull_spender}} =
               Xochi.quote_and_sign(wrong, req, NoSigning)
    end

    refute LongTail.pinned?(config, 8453, @seller, 1_797_751_773, 1_797_751_800)
  end

  test "a lapsed firm intent fails even while the pull is fresh", %{
    request: req,
    wire: wire,
    config: config
  } do
    now = System.system_time(:second)
    expired = wire |> Map.put("expires_at", now) |> put_in(["eip712", "message", "deadline"], now)

    assert {:error, {:authorization_mismatch, :pull_expiry}} =
             Xochi.execute(config, QuoteResponse.from_json(expired), NoSigning, req)
  end

  test "inclusive SDK window covers now and the whole pull" do
    first = 1_797_751_773
    last = 9_007_199_254_740_991
    assert LongTail.pinned?(@config, 42_161, String.downcase(@seller), first, last)
    refute LongTail.pinned?(@config, 42_161, @seller, first - 1, first + 300)
    refute LongTail.pinned?(@config, 42_161, @seller, last - 60, last + 1)
    refute LongTail.pinned?(@config, 42_161, @seller, first + 1, first)
  end

  test "missing, conflicting or malformed sale terms refuse before signing and submission", %{
    request: req,
    wire: w,
    config: config
  } do
    for bad <- [
          Map.drop(w, ~w(route execution_order min_sale_proceeds quote_kind)),
          Map.delete(w, "pull_authorization"),
          Map.put(w, "quote_kind", "preview"),
          Map.put(w, "execution_order", "unknown"),
          Map.put(w, "payment_method", "erc3009"),
          Map.put(w, "min_sale_proceeds", nil),
          Map.put(w, "expiry", w["expires_at"] + 1),
          Map.put(w, "settlement", "inventory"),
          put_in(w, ["route", "from_chain_id"], 8453),
          put_in(w, ["route", "settlement"], "inventory"),
          put_in(w, ["min_sale_proceeds", "asset_id"], req.to_token),
          put_in(w, ["min_sale_proceeds", "amount"], "50806552499999999"),
          put_in(w, ["eip712", "message", "toChainId"], 1),
          put_in(
            w,
            ["pull_authorization", "message", "witness", "orderId"],
            "0x" <> String.duplicate("aa", 32)
          ),
          put_in(w, ["pull_authorization", "message", "permitted", "amount"], "1"),
          put_in(w, ["pull_authorization", "message", "permitted", "token"], req.to_token),
          put_in(w, ["pull_authorization", "message", "deadline"], w["expires_at"] - 1),
          put_in(w, ["pull_authorization", "message", "deadline"], w["expires_at"] + 601),
          put_in(
            w,
            ["pull_authorization", "message", "spender"],
            "0x" <> String.duplicate("33", 20)
          )
        ] do
      assert {:error, _} = Xochi.execute(config, QuoteResponse.from_json(bad), NoSigning, req)
    end
  end

  test "a legacy pin cannot authorize an explicit sale or a stripped MAGIC quote", %{
    wire: w,
    request: req,
    config: config
  } do
    old = Application.fetch_env(:raxol_payments, :pull_solver_allowlist)
    Application.put_env(:raxol_payments, :pull_solver_allowlist, [permit2_spender()])

    on_exit(fn ->
      case old do
        {:ok, list} -> Application.put_env(:raxol_payments, :pull_solver_allowlist, list)
        :error -> Application.delete_env(:raxol_payments, :pull_solver_allowlist)
      end
    end)

    legacy = request(anvil_addr())
    raw = %{"pull_authorization" => canonical_permit2_pull(), "payment_method" => "permit2"}
    assert :ok = Xochi.validate_pull(QuoteResponse.from_json(raw), legacy, NoSigning, config)

    for marker <- [
          %{"execution_order" => nil},
          %{"route" => %{"settlement" => "liquidate_then_pay"}},
          %{"min_sale_proceeds" => false}
        ] do
      assert {:error, _} =
               Xochi.validate_pull(
                 QuoteResponse.from_json(Map.merge(raw, marker)),
                 legacy,
                 NoSigning,
                 config
               )
    end

    sold = put_in(w, ["pull_authorization", "message", "spender"], permit2_spender())

    for bad <- [sold, Map.drop(sold, ~w(route execution_order min_sale_proceeds quote_kind))] do
      assert {:error, _} = Xochi.execute(config, QuoteResponse.from_json(bad), NoSigning, req)
    end

    pin_only = put_in(raw, ["pull_authorization", "message", "spender"], @seller)

    assert {:error, {:authorization_mismatch, :pull_spender}} =
             Xochi.validate_pull(QuoteResponse.from_json(pin_only), legacy, NoSigning, config)
  end

  test "a padded or retyped MAGIC origin cannot reach the legacy pin", %{
    wire: w,
    request: req,
    config: config
  } do
    old = Application.fetch_env(:raxol_payments, :pull_solver_allowlist)
    Application.put_env(:raxol_payments, :pull_solver_allowlist, [permit2_spender()])

    on_exit(fn ->
      case old do
        {:ok, list} -> Application.put_env(:raxol_payments, :pull_solver_allowlist, list)
        :error -> Application.delete_env(:raxol_payments, :pull_solver_allowlist)
      end
    end)

    "0x" <> bare = req.from_token

    for origin <- [
          %{from_token: req.from_token <> " "},
          %{from_token: " " <> req.from_token},
          %{from_token: bare},
          %{from_token: "0X" <> String.upcase(bare)},
          %{from_token: String.upcase(bare)},
          %{from_token: "\u00A0" <> req.from_token <> "\u2003"},
          %{from_chain_id: "42161"},
          %{from_chain_id: "+42161"},
          %{from_chain_id: "\u2003" <> "42161" <> "\u00A0"},
          %{from_chain_id: " 42161 ", from_token: "\n" <> req.from_token}
        ] do
      request = struct!(req, origin)

      stripped =
        w
        |> Map.drop(~w(route execution_order min_sale_proceeds quote_kind))
        |> Map.put("eip712", XochiIntentFixture.eip712(request, @output))
        |> put_in(["pull_authorization", "message", "spender"], permit2_spender())
        |> QuoteResponse.from_json()

      assert {:error, _} = Xochi.validate_pull(stripped, request, RecordingWallet, config)
      assert {:error, _} = Xochi.validate_pull(stripped, request, RecordingWallet)
      assert {:error, _} = Xochi.sign_intent(stripped, RecordingWallet, request, config)
      assert {:error, _} = Xochi.sign_intent(stripped, RecordingWallet, request)
      assert {:error, _} = Xochi.execute(config, stripped, RecordingWallet, request)
    end

    refute_received {:sign, _}
  end

  test "a respelled MAGIC origin without the trusted deployment stops before any quote", %{
    request: req,
    config: config
  } do
    pid = self()

    plug = fn _ ->
      send(pid, :transport_called)
      raise "unexpected transport"
    end

    untrusted = config |> Map.delete(:long_tail_service) |> Map.put(:req_options, plug: plug)
    refusal = {:error, {:authorization_mismatch, :pull_spender}}

    for origin <- [
          %{from_token: req.from_token <> " "},
          %{from_token: "0X" <> String.upcase(String.slice(req.from_token, 2..-1//1))},
          %{from_chain_id: "42161"},
          %{from_chain_id: "+42161"}
        ] do
      request = struct!(req, origin)
      assert LongTail.preflight(untrusted, request) == refusal
      assert Xochi.quote_and_sign(untrusted, request, RecordingWallet) == refusal
    end

    refute_received :transport_called
    refute_received {:sign, _}
  end

  test "both delegated transports stop before adapter and wallet", %{
    wire: wire,
    request: req,
    config: config
  } do
    config = %{
      config
      | auth: {:route_mandate, %{"dest_network" => "eip155:8453", "recipient_mode" => 1}}
    }

    assert {:error, {:route_mandate_transport_unavailable, :execute}} =
             Xochi.sign_intent(QuoteResponse.from_json(wire), RecordingWallet, req, config)

    refute_received {:sign, _}

    assert {:error, %Failure{reason: :route_mandate_transport_unavailable}} =
             ExecuteXochiIntent.run(action_params(req), %{wallet: NoSigning, xochi_config: config})

    assert {:error, {:route_mandate_transport_unavailable, :quote}} =
             Xochi.quote_and_sign(config, req, NoSigning)

    assert {:error, {:route_mandate_transport_unavailable, :execute}} =
             Xochi.execute(config, QuoteResponse.from_json(wire), NoSigning, req)
  end

  describe "opt-in standard stealth payout" do
    # Public SDK MAGIC and synthetic int_1. Witnesses independently encoded
    # with viem for minimum proceeds M and M+1, no captured credentials.
    @minimum "24450000000000000"
    @net "24352200000000000"
    @witness "0x8411f5c7c925451125180b9e8b8b4f8e8c32e010be00601038b95b2c1c48ca65"
    @dust "0x784478e77fb8dd01880898ddce64ca41a9ddd307852ecde746a19be2278da07f"

    setup %{request: request, wire: wire, config: config} do
      "st:eth:0x" <> <<spend::binary-size(66), view::binary-size(66)>> =
        ExecuteXochiIntentCase.recipient_meta()

      req = %{
        request
        | settlement_preference: "stealth",
          stealth_spending_pub_key: "0x" <> spend,
          stealth_viewing_pub_key: "0x" <> view
      }

      w =
        wire
        |> put_in(["route", "settlement_type"], "stealth")
        |> put_in(["min_sale_proceeds", "amount"], @minimum)
        |> put_in(["pull_authorization", "message", "witness", "orderId"], @witness)
        |> Map.merge(%{
          "delivery" => "exact",
          "gasless" => false,
          "from_amount" => req.from_amount,
          "recipient_address" => req.wallet,
          "fee_breakdown" => fees(req.from_amount),
          "fee_denomination" => "origin",
          "eip712" =>
            XochiIntentFixture.eip712(req, @net, message: %{"deadline" => wire["expires_at"]})
        })
        |> priced(@net)

      strict =
        Map.merge(config, %{long_tail_payout: :standard_stealth, long_tail_max_fee_bps: 40})

      %{req: req, w: w, strict: strict}
    end

    test "exact net agrees before both signatures and bare relay lacks proof", %{
      req: req,
      w: w,
      strict: c
    } do
      q = QuoteResponse.from_json(w)

      assert %{
               "expected_to_amount" => @net,
               "guaranteed_to_amount" => @net,
               "delivery" => "exact"
             } = q.sale

      assert :ok = Xochi.validate_pull(q, req, NoSigning, c)
      assert {:ok, signed} = Xochi.sign_intent(q, RecordingWallet, req, c)
      assert_received {:sign, "Xochi"}
      assert_received {:sign, "Permit2"}

      assert {:error, {:authorization_mismatch, :long_tail_payout}} =
               Xochi.execute_signed(c, signed)

      assert {:error, {:authorization_mismatch, :long_tail_payout}} =
               Raxol.Payments.Xochi.Client.prepare_execution(c)

      local = %{c | req_options: [plug: echo_plug(self())]}
      assert {:ok, _} = Xochi.execute(local, q, RecordingWallet, req)
      assert_received {:sign, "Xochi"}
      assert_received {:sign, "Permit2"}
      assert_received {:req, "POST", "/api/intent/execute", _, _}
    end

    test "no fallback on missing, conflicting or noncanonical payout evidence", %{
      req: req,
      w: w,
      strict: c
    } do
      for field <-
            ~w(expected_to_amount guaranteed_to_amount to_amount delivery from_amount gasless
                       min_sale_proceeds recipient_address execution_order) do
        refuse(Map.delete(w, field), req, c)
      end

      for bad <- [
            priced(w, "24352199999999999"),
            priced(w, "24279149512500000"),
            priced(w, "0" <> @net),
            priced(w, String.to_integer(@net)),
            Map.put(w, "expected_to_amount", "24352200000000001"),
            Map.put(w, "guaranteed_to_amount", "24352199999999999"),
            put_in(w, ["eip712", "message", "toAmount"], "24352199999999999"),
            put_in(w, ["eip712", "message", "fromAmount"], "0" <> req.from_amount),
            put_in(
              w,
              ["pull_authorization", "message", "permitted", "amount"],
              "0" <> req.from_amount
            ),
            put_in(w, ["pull_authorization", "message", "spender"], permit2_spender()),
            put_in(w, ["min_sale_proceeds", "decimals"], 6),
            put_in(w, ["min_sale_proceeds", "amount"], "24450000000000001"),
            Map.put(w, "delivery", "at_least"),
            Map.put(w, "success", false),
            Map.put(w, "can_solve", "true"),
            put_in(w, ["route", "fee"], "1"),
            put_in(w, ["min_sale_proceeds", "fee"], "1"),
            Map.put(w, "gasless", true),
            Map.put(w, "payout_fees", [%{"amount" => "1"}]),
            Map.put(w, "guaranteedToAmount", "1")
          ],
          do: refuse(bad, req, c)
    end

    test "the guarantee is the witnessed minimum scaled by what the fee leaves, rounded down",
         %{req: req, w: w, strict: c} do
      # One more wei of proceeds does not reach the next unit of payout.
      dust =
        w
        |> put_in(["min_sale_proceeds", "amount"], "24450000000000001")
        |> put_in(["pull_authorization", "message", "witness", "orderId"], @dust)

      assert :ok = Xochi.validate_pull(QuoteResponse.from_json(dust), req, NoSigning, c)
      refuse(priced(dust, "24352200000000001"), req, c)

      # Each layer floors on its own: 1001 pays 1 + 1 + 1, not floor(1001 * 40 / 10000) = 4.
      input = "1001"

      changed =
        w
        |> Map.merge(%{
          "from_amount" => input,
          "fee_breakdown" => fees(input, %{"gas_floor" => "0"})
        })
        |> put_in(["pull_authorization", "message", "permitted", "amount"], input)
        |> put_in(["eip712", "message", "fromAmount"], input)

      req = %{req | from_amount: input}
      assert %{"total_fee" => "3"} = changed["fee_breakdown"]
      exact = Integer.to_string(div(24_450_000_000_000_000 * 998, 1001))

      assert :ok =
               Xochi.validate_pull(
                 priced(changed, exact) |> QuoteResponse.from_json(),
                 req,
                 NoSigning,
                 c
               )

      refuse(changed, req, c)
      refuse(priced(changed, Integer.to_string(div(24_450_000_000_000_000 * 997, 1001))), req, c)

      # Below 556 units the solver layer floors to zero and nothing is charged.
      free = "555"

      unpriced =
        w
        |> Map.merge(%{
          "from_amount" => free,
          "fee_breakdown" => fees(free, %{"gas_floor" => "0"})
        })
        |> put_in(["pull_authorization", "message", "permitted", "amount"], free)
        |> put_in(["eip712", "message", "fromAmount"], free)

      assert %{"total_fee" => "0"} = unpriced["fee_breakdown"]
      refuse(priced(unpriced, @minimum), %{req | from_amount: free}, c)
    end

    test "the fee is the served breakdown, held to the Standard schedule and its own sums", %{
      req: req,
      w: w,
      strict: c
    } do
      gross = String.to_integer(req.from_amount)
      fee = w["fee_breakdown"]
      assert fee["total_fee"] == Integer.to_string(div(gross * 40, 10_000))

      repriced = &with_fee(w, req, &1)
      c = %{c | long_tail_max_fee_bps: 10_000}

      assert :ok = Xochi.validate_pull(QuoteResponse.from_json(repriced.(fee)), req, NoSigning, c)

      # A gas floor above the layers is the fee; price impact is a layer of its own.
      floored = fees(req.from_amount, %{"gas_floor" => "7046000000000001024"})
      assert floored["total_fee"] == "7046000000000001024"

      assert :ok =
               Xochi.validate_pull(QuoteResponse.from_json(repriced.(floored)), req, NoSigning, c)

      for {bps, total} <- [{7, 47}, {150, 190}] do
        impact = fees(req.from_amount, %{"price_impact_bps" => bps})
        assert impact["total_bps"] == total

        assert :ok =
                 Xochi.validate_pull(
                   QuoteResponse.from_json(repriced.(impact)),
                   req,
                   NoSigning,
                   c
                 )
      end

      for breakdown <- [
            fees(req.from_amount, %{
              "tier" => "trusted",
              "venue_fee_bps" => 8,
              "routing_fee_bps" => 9
            }),
            fees(req.from_amount, %{"venue_fee_bps" => 8, "routing_fee_bps" => 9}),
            fees(req.from_amount, %{"venue_fee_bps" => 11}),
            fees(req.from_amount, %{"venue_fee_bps" => 12, "routing_fee_bps" => 10}),
            fees(req.from_amount, %{"venue_fee_bps" => 0, "routing_fee_bps" => 22}),
            fees(req.from_amount, %{"price_impact_bps" => 151}),
            fees(req.from_amount, %{"price_impact_bps" => 9000}),
            fees(req.from_amount, %{"price_impact_bps" => -1}),
            fees(req.from_amount, %{"solver_fee_bps" => 17, "venue_fee_bps" => 11}),
            fees(req.from_amount, %{"routing_fee_bps" => 0}),
            fees(req.from_amount, %{"asset_class" => "stable"}),
            Map.put(fee, "total_fee", "3999999999999999999"),
            Map.put(fee, "total_fee", "4000000000000000001"),
            Map.put(fee, "total_fee", "04000000000000000000"),
            Map.put(fee, "total_fee", 4_000_000_000_000_000_000),
            Map.put(fee, "total_bps", 39),
            Map.put(fee, "total_bps", 40.0),
            Map.put(fee, "solver_fee", "1"),
            Map.put(fee, "price_impact", "1"),
            Map.put(fee, "gas_floor", %{"amount" => "4000000000000000001", "usd" => "1"}),
            Map.put(fee, "gas_floor", %{"amount" => "-1", "usd" => "1"}),
            Map.put(fee, "gas_floor", %{"amount" => "1"}),
            Map.put(floored, "total_fee", fee["total_fee"]),
            Map.put(fee, "discount", %{"source" => "promo", "bps" => 5, "amount" => "1"}),
            Map.put(fee, "surcharge", "1"),
            Map.delete(fee, "surplus_share_pct"),
            fees(req.from_amount, %{"gas_floor" => req.from_amount}),
            nil,
            "40"
          ] do
        refuse(repriced.(breakdown), req, c)
      end

      for denomination <- ["destination", nil, "ORIGIN"] do
        refuse(Map.put(w, "fee_denomination", denomination), req, c)
      end

      refuse(Map.delete(w, "fee_denomination"), req, c)
      refuse(Map.delete(w, "fee_breakdown"), req, c)

      flat = div(24_450_000_000_000_000 * 9965, 10_000)
      refuse(priced(w, Integer.to_string(flat)), req, c)
    end

    test "the caller's maximum total fee is required and caps the whole fee", %{
      req: req,
      w: w,
      strict: c
    } do
      over = {:error, {:authorization_mismatch, :long_tail_max_fee}}
      quote = QuoteResponse.from_json(w)
      echo = [plug: echo_plug(self())]

      unset = Map.delete(c, :long_tail_max_fee_bps)

      for config <- [
            unset
            | Enum.map(
                [nil, -1, 10_001, 40.0, "40", :none],
                &Map.put(c, :long_tail_max_fee_bps, &1)
              )
          ] do
        assert LongTail.preflight(config, req) == over

        assert Xochi.quote_and_sign(Map.put(config, :req_options, echo), req, RecordingWallet) ==
                 over

        assert Xochi.validate_pull(quote, req, RecordingWallet, config) == over
        assert Xochi.sign_intent(quote, RecordingWallet, req, config) == over
      end

      refute_received {:req, _, _, _, _}

      verdict = fn breakdown, cap ->
        q = QuoteResponse.from_json(with_fee(w, req, breakdown))
        config = %{c | long_tail_max_fee_bps: cap}
        verdict = Xochi.validate_pull(q, req, RecordingWallet, config)

        if verdict != :ok,
          do: assert({:error, _} = Xochi.execute(config, q, RecordingWallet, req))

        verdict
      end

      standard = w["fee_breakdown"]
      assert verdict.(standard, 40) == :ok
      assert verdict.(standard, 39) == over
      assert verdict.(standard, 0) == over

      at_fifty = fees(req.from_amount, %{"gas_floor" => "5000000000000000000"})
      assert verdict.(at_fifty, 50) == :ok
      one_wei_over = fees(req.from_amount, %{"gas_floor" => "5000000000000000001"})
      assert verdict.(one_wei_over, 50) == over
      assert verdict.(one_wei_over, 51) == :ok

      most_of_it = fees(req.from_amount, %{"gas_floor" => "900000000000000000000"})
      assert verdict.(most_of_it, 40) == over
      assert verdict.(most_of_it, 8999) == over
      assert verdict.(most_of_it, 9000) == :ok

      honest = with_fee(w, req, standard)
      roomy = %{c | long_tail_max_fee_bps: 9000}

      for larger <- [one_wei_over, most_of_it] do
        short = with_fee(w, req, larger)["to_amount"]
        assert String.to_integer(short) < String.to_integer(honest["to_amount"])
        understated = QuoteResponse.from_json(priced(honest, short))

        assert {:error, {:authorization_mismatch, :long_tail_payout}} =
                 Xochi.validate_pull(understated, req, RecordingWallet, roomy)

        assert {:error, {:authorization_mismatch, :long_tail_payout}} =
                 Xochi.sign_intent(understated, RecordingWallet, req, roomy)
      end

      impact = fees(req.from_amount, %{"price_impact_bps" => 9000})

      for cap <- [40, 10_000] do
        assert {:error, {:authorization_mismatch, :long_tail_payout}} = verdict.(impact, cap)
      end

      refute_received {:sign, _}
    end

    test "the captured producer quote passes in the stealth profile and its edits refuse", %{
      req: req,
      strict: c
    } do
      request = %{req | wallet: SpyWallet.address(), from_amount: "990000000000000000000"}

      served =
        captured()
        |> served()
        |> put_in(["route", "settlement_type"], "stealth")
        |> put_in(["eip712", "message", "settlementPreference"], "stealth")

      assert %{"tier" => "standard", "total_bps" => 40, "total_fee" => "3960000000000000000"} =
               served["fee_breakdown"]

      quote = QuoteResponse.from_json(served)
      assert :ok = Xochi.validate_pull(quote, request, SpyWallet, c)
      assert {:ok, _} = Xochi.sign_intent(quote, SpyWallet, request, c)
      assert_received :wallet_signed
      assert_received :wallet_signed

      local = %{c | req_options: [plug: echo_plug(self())]}
      assert {:ok, _} = Xochi.execute(local, quote, SpyWallet, request)
      assert_received {:req, "POST", "/api/intent/execute", _, _}
      assert_received :wallet_signed
      assert_received :wallet_signed

      below = %{c | long_tail_max_fee_bps: 39}

      assert {:error, {:authorization_mismatch, :long_tail_max_fee}} =
               Xochi.validate_pull(quote, request, SpyWallet, below)

      assert {:error, {:authorization_mismatch, :long_tail_max_fee}} =
               Xochi.sign_intent(quote, SpyWallet, request, below)

      for bad <- [
            priced(served, "24282467550000001"),
            priced(served, "24282467549999999"),
            put_in(served, ["fee_breakdown", "total_fee"], "3950000000000000000"),
            put_in(served, ["fee_breakdown", "routing_fee"], "1178000000000000000"),
            put_in(served, ["fee_breakdown", "tier"], "trusted"),
            put_in(served, ["min_sale_proceeds", "amount"], "24379987500000001"),
            Map.put(served, "fee_denomination", "destination"),
            Map.put(served, "fee_bps", 40),
            Map.put(served, "expiry", "2001-01-01T00:00:00Z")
          ] do
        q = QuoteResponse.from_json(bad)
        assert {:error, _} = Xochi.validate_pull(q, request, SpyWallet, c)
        assert {:error, _} = Xochi.sign_intent(q, SpyWallet, request, c)
        assert {:error, _} = Xochi.execute(c, q, SpyWallet, request)
      end

      refute_received :wallet_signed
    end

    test "local mandate verifies identity, scope, keys, expiry, floor and requested cap", %{
      req: req,
      w: w,
      strict: c
    } do
      m = signed_route(req, %{})
      config = %{c | long_tail_payout: {:standard_stealth, m}}
      assert :ok = Xochi.validate_pull(QuoteResponse.from_json(w), req, NoSigning, config)

      for change <- [
            %{"min_net_out" => "24352200000000001"},
            %{"max_slippage_bps" => "49"},
            %{"origin_amount" => "1"},
            %{"dest_asset" => "native"},
            %{"dest_network" => "eip155:1"},
            %{"agent_wallet" => OtherWallet.address()},
            %{"scopes" => ["quote"]},
            %{"expires_at" => Integer.to_string(w["expires_at"])}
          ] do
        refuse(w, req, %{c | long_tail_payout: {:standard_stealth, signed_route(req, change)}})
      end

      refuse(
        w,
        %{
          req
          | stealth_viewing_pub_key: req.stealth_spending_pub_key,
            stealth_spending_pub_key: req.stealth_viewing_pub_key
        },
        config
      )

      refuse(w, req, %{c | long_tail_payout: {:standard_stealth, %{m | signature: nil}}})
      tampered = %{m | route: Map.put(m.route, "min_net_out", 1)}
      refuse(w, req, %{c | long_tail_payout: {:standard_stealth, tampered}})
    end

    test "strict selection cannot fall through to legacy or a different profile", %{
      req: req,
      w: w,
      strict: c,
      config: config,
      request: public,
      wire: old
    } do
      assert :ok = Xochi.validate_pull(QuoteResponse.from_json(old), public, NoSigning, config)
      refuse(old, public, c)
      refuse(w, %{req | gasless: true}, c)
      refuse(w, %{req | trust_score: 80}, c)
      refuse(w, req, %{c | long_tail_payout: nil})

      assert {:error, _} =
               Xochi.validate_pull(
                 QuoteResponse.from_json(%{}),
                 request(anvil_addr()),
                 NoSigning,
                 c
               )

      disabled = %{
        c
        | auth: {:route_mandate, %{"dest_network" => "eip155:8453", "recipient_mode" => 1}}
      }

      assert {:error, {:route_mandate_transport_unavailable, :quote}} =
               Xochi.quote_and_sign(disabled, req, NoSigning)

      assert {:error, {:route_mandate_transport_unavailable, :execute}} =
               Xochi.execute(disabled, QuoteResponse.from_json(w), NoSigning, req)
    end

    test "exclusive mandate expiry must outlast the inclusive pull deadline", %{
      req: req,
      w: w,
      strict: c
    } do
      deadline = w["pull_authorization"]["message"]["deadline"]
      q = QuoteResponse.from_json(w)
      at = signed_route(req, %{"expires_at" => Integer.to_string(deadline)})

      config = %{
        c
        | long_tail_payout: {:standard_stealth, at},
          req_options: [plug: echo_plug(self())]
      }

      assert {:error, {:authorization_mismatch, :long_tail_payout}} =
               Xochi.sign_intent(q, RecordingWallet, req, config)

      assert {:error, {:authorization_mismatch, :long_tail_payout}} =
               Xochi.execute(config, q, RecordingWallet, req)

      refute_received {:sign, _}
      refute_received {:req, _, _, _, _}

      after_pull = signed_route(req, %{"expires_at" => Integer.to_string(deadline + 1)})

      assert {:ok, _} =
               Xochi.sign_intent(q, RecordingWallet, req, %{
                 config
                 | long_tail_payout: {:standard_stealth, after_pull}
               })

      assert_received {:sign, "Xochi"}
      assert_received {:sign, "Permit2"}
    end

    test "legacy fee fallback reads maps only and keeps direct fee precedence" do
      nested = %{"fee" => %{"fee_amount" => "2"}}
      assert QuoteResponse.from_json(nested).xochi_fee == "2"

      for field <- ["xochi_fee", "xochiFee"] do
        assert QuoteResponse.from_json(Map.put(nested, field, "3")).xochi_fee == "3"
      end

      for bad <- [false, 1, "invalid", [], nil] do
        assert is_nil(QuoteResponse.from_json(%{"fee" => bad}).xochi_fee)
      end
    end

    test "malformed fee on a strict HTTP quote refuses before signing or execution", %{
      req: req,
      w: w,
      strict: c
    } do
      for bad <- ["invalid", 1, false, []] do
        ctx = action_context(c, Map.put(w, "fee", bad))

        assert {:error, {:authorization_mismatch, :long_tail_payout}} =
                 Xochi.quote_and_sign(ctx.xochi_config, req, RecordingWallet)

        assert_received {:quoted, _}
      end

      refute_received {:sign, _}
      refute_received :submitted
    end

    test "malformed fee on re-quote releases the reservation without another signature or submission",
         %{req: req, w: w, strict: c} do
      # Dispatch receives an already reserved spend from the action.
      ledger = start_supervised!({Ledger, [name: nil]})
      policy = ExecuteXochiIntentCase.policy()
      amount = Decimal.new("0.50")
      assert :ok = Ledger.try_spend(ledger, "a1", amount, policy)
      store = Checkpoint.ETS.new()
      key = Checkpoint.derive_key([:requote])
      pid = self()

      plug = fn conn ->
        send(pid, {:request, conn.request_path})

        case conn.request_path do
          "/api/intent/execute" ->
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(409, Jason.encode!(%{"error" => "quote_expired"}))

          "/api/intent/quote" ->
            Req.Test.json(conn, Map.put(w, "fee", "invalid"))
        end
      end

      payment = %{
        amount: amount,
        config: %{c | req_options: [plug: plug]},
        request: req,
        wallet: RecordingWallet,
        context: %{ledger: ledger, agent_id: "a1"},
        key: key,
        store: store,
        floor: :none
      }

      assert {:error, {:execute_failed, {:authorization_mismatch, :long_tail_payout}}} =
               ExecuteXochiIntent.Dispatch.execute(payment, QuoteResponse.from_json(w))

      assert_received {:sign, "Xochi"}
      assert_received {:sign, "Permit2"}
      refute_received {:sign, _}
      assert_received {:request, "/api/intent/execute"}
      assert_received {:request, "/api/intent/quote"}
      refute_received {:request, _}
      assert :error = Checkpoint.fetch(store, key)
      assert Decimal.equal?(Ledger.get_totals(ledger, "a1", policy).lifetime, Decimal.new("0"))
    end

    test "a spending policy refuses the unregistered origin as unpriced before signing", %{
      req: req,
      w: w,
      strict: c
    } do
      ledger = start_supervised!({Ledger, [name: nil]})
      limit = Decimal.new("100000")

      policy =
        ExecuteXochiIntentCase.policy(%{
          approved_domains: ["api.xochi.fi"],
          per_request_max: limit,
          session_max: limit,
          lifetime_max: limit
        })

      for prices <- [%{}, %{"MAGIC" => "0.075", "WETH" => "3000"}] do
        ctx =
          c
          |> action_context(w)
          |> Map.merge(%{
            wallet: RecordingWallet,
            ledger: ledger,
            policy: policy,
            agent_id: "a1",
            price_fn: Static.price_fn(prices)
          })

        assert {:error,
                %Failure{
                  reason: :invalid_request,
                  detail: {:unpriced_asset, %{side: :source, reason: :no_price}}
                }} = ExecuteXochiIntent.run(action_params(req), ctx)

        assert_received {:quoted, "1000000000000000000000"}
      end

      refute_received {:sign, _}
      refute_received :submitted
      assert Ledger.get_history(ledger, "a1") == []
    end

    test "ordinary action carries trusted policy to the signing boundary", %{
      req: req,
      w: w,
      strict: c
    } do
      %{xochi_config: client} = action_context(c, w)
      assert {:ok, _} = Xochi.quote_and_sign(client, req, RecordingWallet)
      assert_received {:quoted, "1000000000000000000000"}
      assert_received {:sign, "Xochi"}
      assert_received {:sign, "Permit2"}

      ctx = action_context(c, Map.delete(w, "delivery"))

      assert {:error, %Failure{detail: {:authorization_mismatch, :long_tail_payout}}} =
               ExecuteXochiIntent.run(action_params(req), ctx)

      assert_received {:quoted, "1000000000000000000000"}
      refute_received :submitted
    end
  end

  describe "captured producer quote in the Worker envelope" do
    setup %{config: config} do
      request =
        request(SpyWallet.address(),
          from_chain_id: 42_161,
          to_chain_id: 8453,
          from_token: @magic,
          to_token: "0x4200000000000000000000000000000000000006",
          from_amount: "990000000000000000000"
        )

      %{request: request, served: served(captured()), config: config}
    end

    test "the ISO expiry beside the integer expires_at does not refuse an honest quote", %{
      request: request,
      served: served,
      config: config
    } do
      assert is_integer(served["expires_at"])
      assert served["expiry"] =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.000Z\z/
      quote = QuoteResponse.from_json(served)

      assert :ok = Xochi.validate_pull(quote, request, SpyWallet, config)
      assert {:ok, _} = Xochi.sign_intent(quote, SpyWallet, request, config)
      assert_received :wallet_signed
      assert_received :wallet_signed

      without = QuoteResponse.from_json(Map.delete(served, "expiry"))
      assert :ok = Xochi.validate_pull(without, request, SpyWallet, config)
    end

    test "an expiry that disagrees with expires_at refuses before signing", %{
      request: request,
      served: served,
      config: config
    } do
      at = served["expires_at"]

      for expiry <- [
            iso(at + 1),
            iso(at - 1),
            String.replace(iso(at), ".000Z", ".500Z"),
            String.replace(iso(at), ".000Z", "Z"),
            String.replace(iso(at), ".000Z", ".000000Z"),
            String.replace(iso(at), "Z", "+00:00"),
            String.replace(iso(at + 3600), "Z", "+01:00"),
            String.downcase(iso(at)),
            iso(at) <> " ",
            at + 1,
            Integer.to_string(at),
            "soon",
            "",
            %{}
          ] do
        quote = QuoteResponse.from_json(Map.put(served, "expiry", expiry))

        assert {:error, {:authorization_mismatch, :long_tail_terms}} =
                 Xochi.validate_pull(quote, request, SpyWallet, config)

        assert {:error, {:authorization_mismatch, :long_tail_terms}} =
                 Xochi.sign_intent(quote, SpyWallet, request, config)
      end

      for expires_at <- [nil, Integer.to_string(at), iso(at), at + 0.0] do
        quote = QuoteResponse.from_json(Map.put(served, "expires_at", expires_at))
        assert {:error, _} = Xochi.validate_pull(quote, request, SpyWallet, config)
      end

      refute_received :wallet_signed
    end

    test "quotes that are not sales keep reading expiry before expires_at" do
      assert QuoteResponse.from_json(%{"expiry" => "a", "expires_at" => 1}).expiry == "a"
      assert QuoteResponse.from_json(%{"expires_at" => 1}).expiry == 1
    end
  end

  @capture Path.expand("../../../fixtures/xochi/firm_magic_base_weth.json", __DIR__)
  @external_resource @capture

  defp captured(part \\ "quote"),
    do: @capture |> File.read!() |> Jason.decode!() |> Map.fetch!(part)

  # The capture names a test seller and a past clock: the pull is rebound to
  # the pinned seller and every time moves by one offset.
  defp served(quote, now \\ System.system_time(:second)) do
    shift = now + 120 - quote["expires_at"]
    envelope = "synthesized_worker_envelope" |> captured() |> Map.delete("_source")

    quote
    |> Map.take(~w(intent_id quote_id can_solve quote_kind expected_to_amount
                   guaranteed_to_amount delivery expiry_basis route_cost market_impact
                   execution_order min_sale_proceeds from_amount to_amount min_to_amount
                   fee_breakdown estimated_gas_cost payment_method route eip712
                   pull_authorization recipient_address settlement_options))
    |> Map.merge(envelope)
    |> Map.merge(%{
      "expires_at" => quote["expires_at"] + shift,
      "expiry" => iso(quote["expires_at"] + shift)
    })
    |> update_in(["eip712", "message", "deadline"], &(&1 + shift))
    |> update_in(["pull_authorization", "message", "deadline"], &(&1 + shift))
    |> put_in(["pull_authorization", "message", "spender"], @seller)
    |> put_in(
      ["pull_authorization", "message", "witness", "orderId"],
      order_id(quote["intent_id"], quote["min_sale_proceeds"])
    )
  end

  defp iso(unix), do: DateTime.to_iso8601(DateTime.from_unix!(unix * 1000, :millisecond))

  defp order_id(intent_id, %{"asset_id" => "0x" <> token, "amount" => amount}) do
    "0x" <> seller = @seller
    address = fn hex -> <<0::96, Base.decode16!(hex, case: :mixed)::binary>> end

    [
      ExKeccak.hash_256("riddler.atomic-seller.order.v1"),
      <<42_161::256>>,
      address.(seller),
      ExKeccak.hash_256(intent_id),
      address.(token),
      <<String.to_integer(amount)::256, 0::512>>
    ]
    |> IO.iodata_to_binary()
    |> ExKeccak.hash_256()
    |> then(&("0x" <> Base.encode16(&1, case: :lower)))
  end

  defmodule Human do
    def sign_hash(digest) do
      {:ok, signature} = ExSecp256k1.sign(digest, <<1::256>>)
      {:ok, Raxol.Payments.EIP712.pack_signature(signature)}
    end
  end

  defp signed_route(req, change) do
    "0x" <> view = req.stealth_viewing_pub_key

    message = %{
      "human_wallet" => "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf",
      "agent_wallet" => req.wallet,
      "scopes" => ["quote", "execute"],
      "max_amount_usd" => "0",
      "max_calls" => "1",
      "expires_at" => Integer.to_string(System.system_time(:second) + 500),
      "nonce" => "0x" <> String.duplicate("12", 32),
      "origin_chain_id" => "42161",
      "origin_token" => String.downcase(req.from_token),
      "origin_amount" => req.from_amount,
      "dest_network" => "eip155:8453",
      "dest_asset" => "erc20:" <> req.to_token,
      "recipient_mode" => "1",
      "recipient" => req.stealth_spending_pub_key <> view,
      "max_slippage_bps" => "50",
      "min_net_out" => "24352200000000000"
    }

    {:ok, m} = Mandate.build_route(Map.merge(message, change))
    {:ok, signed} = Mandate.sign(m, Human)
    signed
  end

  defp refuse(w, req, config) do
    q = QuoteResponse.from_json(w)
    assert {:error, _} = Xochi.validate_pull(q, req, RecordingWallet, config)
    assert {:error, _} = Xochi.sign_intent(q, RecordingWallet, req, config)
    assert {:error, _} = Xochi.execute(config, q, RecordingWallet, req)
    refute_received {:sign, _}
  end

  # The producer's layered breakdown for a Standard-tier volatile origin.
  defp fees(gross, change \\ %{}) do
    gross = String.to_integer(gross)
    {floor, change} = Map.pop(change, "gas_floor", "593875900800000128")

    rates =
      Map.merge(
        %{
          "solver_fee_bps" => 18,
          "venue_fee_bps" => 10,
          "routing_fee_bps" => 12,
          "price_impact_bps" => 0
        },
        Map.take(change, ~w(solver_fee_bps venue_fee_bps routing_fee_bps price_impact_bps))
      )

    layer = fn rate -> div(gross * rate, 10_000) end
    sum = rates |> Map.values() |> Enum.map(layer) |> Enum.sum()

    %{
      "tier" => "standard",
      "asset_class" => "volatile",
      "gas_floor" => %{"amount" => floor, "usd" => "0.044541"},
      "solver_fee" => Integer.to_string(layer.(rates["solver_fee_bps"])),
      "venue_fee" => Integer.to_string(layer.(rates["venue_fee_bps"])),
      "routing_fee" => Integer.to_string(layer.(rates["routing_fee_bps"])),
      "price_impact" => Integer.to_string(layer.(rates["price_impact_bps"])),
      "total_bps" => rates |> Map.values() |> Enum.sum(),
      "total_fee" => Integer.to_string(max(sum, String.to_integer(floor))),
      "total_usd" => "0.297000",
      "surplus_share_pct" => 15
    }
    |> Map.merge(rates)
    |> Map.merge(Map.take(change, ~w(tier asset_class)))
  end

  defp with_fee(w, req, breakdown) do
    gross = String.to_integer(req.from_amount)

    total =
      case breakdown do
        %{"total_fee" => <<_, _::binary>> = total} -> String.to_integer(total)
        _ -> div(gross * 40, 10_000)
      end

    net = div(24_450_000_000_000_000 * (gross - total), gross)
    w |> Map.put("fee_breakdown", breakdown) |> priced(Integer.to_string(net))
  end

  defp priced(w, n) do
    w
    |> Map.merge(%{"expected_to_amount" => n, "guaranteed_to_amount" => n, "to_amount" => n})
    |> put_in(["eip712", "message", "toAmount"], n)
  end
end
