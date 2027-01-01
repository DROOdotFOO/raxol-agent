defmodule Raxol.Payments.Protocols.XochiLongTailTest do
  use ExUnit.Case, async: false

  import Raxol.Payments.Test.XochiProtocolFixture

  alias Raxol.Payments.Actions.Payments.ExecuteXochiIntent
  alias Raxol.Payments.{Assets, Failure}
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
              XochiIntentFixture.eip712(body, @output,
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
      assert is_binary(served["expiry"]) and is_integer(served["expires_at"])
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
      iso = fn unix -> unix |> DateTime.from_unix!() |> DateTime.to_iso8601() end

      for expiry <- [
            iso.(at + 1),
            iso.(at - 1),
            String.replace(iso.(at), "Z", ".500Z"),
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

      for expires_at <- [nil, Integer.to_string(at), iso.(at), at + 0.0] do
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

  defp captured, do: @capture |> File.read!() |> Jason.decode!() |> Map.fetch!("quote")

  # The producer reply as the Worker's quote handler forwards it: its payout and
  # sale terms verbatim inside the Worker's own envelope. The capture names a
  # test seller and a past clock, so the pull is rebound to the pinned seller
  # and every time moves by one offset. Amounts and fees stay as captured.
  defp served(quote, now \\ System.system_time(:second)) do
    shift = now + 120 - quote["expires_at"]
    fee = quote["fee_breakdown"]

    quote
    |> Map.take(~w(intent_id quote_id can_solve quote_kind expected_to_amount
                   guaranteed_to_amount delivery expiry_basis route_cost market_impact
                   execution_order min_sale_proceeds from_amount to_amount min_to_amount
                   fee_breakdown estimated_gas_cost payment_method route eip712
                   pull_authorization recipient_address settlement_options))
    |> Map.merge(%{
      "success" => true,
      "xochi_fee" => fee["total_fee"],
      "xochi_fee_rate" => "0.40%",
      "cost_bps" => fee["total_bps"],
      "fee_denomination" => "origin",
      "gasless" => false,
      "stream_topic" => "topic",
      "expires_at" => quote["expires_at"] + shift,
      "expiry" => DateTime.to_iso8601(DateTime.from_unix!(quote["expires_at"] + shift))
    })
    |> update_in(["eip712", "message", "deadline"], &(&1 + shift))
    |> update_in(["pull_authorization", "message", "deadline"], &(&1 + shift))
    |> put_in(["pull_authorization", "message", "spender"], @seller)
    |> put_in(
      ["pull_authorization", "message", "witness", "orderId"],
      order_id(quote["intent_id"], quote["min_sale_proceeds"])
    )
  end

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
end
