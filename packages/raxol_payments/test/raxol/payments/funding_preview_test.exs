defmodule Raxol.Payments.FundingPreviewTest do
  use ExUnit.Case, async: true

  alias Raxol.Payments
  alias Raxol.Payments.Assets
  alias Raxol.Payments.FundingPreview
  alias Raxol.Payments.FundingPreview.Request

  @fixtures Path.expand("../../fixtures/funding_preview/synthetic.json", __DIR__)
            |> File.read!()
            |> Jason.decode!()
  @published Path.expand("../../fixtures/funding_preview/published_trustware.json", __DIR__)
             |> File.read!()
             |> Jason.decode!()
  @observed_at ~U[2026-12-04 00:00:00Z]
  @arb "0x912ce59144191c1204e64559fe8253a0e49e6548"
  @sender "0x1111111111111111111111111111111111111111"
  @recipient "0x2222222222222222222222222222222222222222"

  test "compares the shared native USDC corridor using the exact outgoing JSON" do
    request = request()

    assert {:ok, %FundingPreview{} = trustware} =
             Payments.preview_wallet_funding(
               :trustware,
               request,
               transport(fixture("trustwareUsdc"))
             )

    assert_received {:post, "/api/v1/routes/quote", body}

    assert body == %{
             "fromChain" => "42161",
             "toChain" => "8453",
             "fromToken" => request.from_token,
             "toToken" => request.to_token,
             "fromAmount" => "100000000",
             "fromAddress" => @sender,
             "toAddress" => @recipient,
             "slippage" => 1
           }

    assert trustware.request == request
    assert trustware.provider == :trustware
    assert trustware.expected_atoms == "99100000"
    assert trustware.expected_usd == "99.10"
    assert trustware.minimum_atoms == "98109000"
    assert trustware.term_evidence.from_amount == :response_echo
    assert trustware.term_evidence.to_chain_id == :request_only
    assert trustware.term_evidence.to_token == :request_only
    assert trustware.term_evidence.to_address == :request_only
    assert trustware.fees["totalFeesUsd"] == "0.90"
    assert [fee] = trustware.fees["fees"]
    assert fee["amount"] == "900000"
    assert fee["token"]["chainId"] == "8453"
    assert fee["token"]["address"] == request.to_token

    assert {:ok, %FundingPreview{} = xochi} =
             replay_xochi(request, transport(fixture("xochiUsdc")))

    assert_received {:post, "/api/intent/quote", %{"deadline" => deadline} = body}
    assert is_integer(deadline)

    assert Map.delete(body, "deadline") == %{
             "wallet" => @sender,
             "from_chain_id" => 42_161,
             "to_chain_id" => 8453,
             "from_token" => request.from_token,
             "to_token" => request.to_token,
             "from_amount" => "100000000",
             "recipient_address" => @recipient,
             "settlement_preference" => "public",
             "slippage_bps" => 100,
             "gasless" => false,
             "preview" => true
           }

    assert xochi.provider == :xochi
    assert xochi.expected_atoms == "99300000"
    assert xochi.minimum_atoms == "98307000"
    assert xochi.term_evidence.to_address == :response_echo
    assert xochi.term_evidence.to_token == :request_only
    assert xochi.expiry == "2026-12-04T00:00:30Z"
    assert xochi.fees == %{}
    assert xochi.advisory_fees == %{"xochi_fee" => "700000", "xochi_fee_rate" => "0.70%"}
    assert xochi.term_evidence.settlement_type == :request_only
    assert xochi.observation_source == :replay
    assert xochi.freshness == :valid_at_observation
    assert trustware.freshness == :unknown
    assert trustware.observation_source == :clock
    assert trustware.expiry == nil
    refute_received {:post, _, _}
  end

  test "ARB is potential extra coverage and an unclassified Trustware rejection stays an HTTP error" do
    request = %{request() | from_token: @arb, from_amount: "100000000000000000000"}

    assert {:ok, estimate} =
             Payments.preview_wallet_funding(
               :trustware,
               request,
               transport(fixture("trustwareArb"))
             )

    assert_received {:post, "/api/v1/routes/quote",
                     %{"fromToken" => @arb, "fromAmount" => "100000000000000000000"}}

    assert estimate.expected_atoms == "36500000"
    assert estimate.minimum_atoms == "36135000"
    assert estimate.fees["totalFeesUsd"] == "0.51"

    assert {:error, {:http, 422}} =
             Payments.preview_wallet_funding(
               :trustware,
               request,
               transport(fixture("trustwareNoRoute"))
             )

    # Synthetic refusal separate from the pinned registry finding.
    assert {:error, {:declined, :xochi, %{category: :unknown}}} =
             replay_xochi(request, transport(decline(%{})))

    assert_received {:post, "/api/intent/quote", %{"preview" => true, "from_token" => @arb}}
  end

  test "requires a positive raw floor for both providers" do
    for {provider, fixture_name, key} <-
          [{:trustware, "trustwareUsdc", "toAmountMin"}, {:xochi, "xochiUsdc", "min_to_amount"}],
        {value, reason} <- [
          {:absent, :missing_minimum},
          {"0", :nonpositive_minimum},
          {"-1", :nonpositive_minimum},
          {"1.5", :invalid_minimum},
          {"999999999", :invalid_minimum}
        ] do
      response = change_estimate(fixture(fixture_name), key, value)

      assert {:error, ^reason} =
               Payments.preview_wallet_funding(provider, request(), transport(response),
                 observed_at: @observed_at
               )
    end
  end

  test "binds available chain, token, amount and wallet echoes to exact request terms" do
    for {key, value, term} <- [
          {"fromAmount", "99999999", :from_amount},
          {"fromChain", "1", :from_chain_id},
          {"toChain", "42161", :to_chain_id},
          {"fromToken", @arb, :from_token},
          {"toToken", "0xd9aaec86b65d86f6a7b5b1b0c42ffa531710b6ca", :to_token},
          {"fromAddress", @recipient, :from_address},
          {"toAddress", @sender, :to_address}
        ] do
      response = change_estimate(fixture("trustwareUsdc"), key, value)

      assert {:error, {:unmatched_term, ^term}} =
               Payments.preview_wallet_funding(:trustware, request(), transport(response))
    end

    {status, body} = fixture("xochiUsdc")
    response = {status, Map.put(body, "recipientAddress", @sender)}

    assert {:error, {:unmatched_term, :to_address}} =
             replay_xochi(request(), transport(response))

    response =
      {status,
       Map.put(body, "route", %{
         "from_chain_id" => 42_161,
         "to_chain_id" => 8453,
         "settlement_type" => "public"
       })}

    assert {:ok,
            %{
              term_evidence: %{
                from_chain_id: :response_echo,
                to_chain_id: :response_echo,
                settlement_type: :response_echo
              }
            }} =
             replay_xochi(request(), transport(response))

    response = {status, Map.put(body, "route", %{"settlement_type" => "stealth"})}

    assert {:error, {:unmatched_term, :settlement_type}} =
             replay_xochi(request(), transport(response))

    response = {status, Map.put(body, "route", %{"to_chain_id" => 1})}

    assert {:error, {:unmatched_term, :to_chain_id}} =
             replay_xochi(request(), transport(response))

    to_token = request().to_token
    checksum_case = "0x" <> String.upcase(String.slice(to_token, 2..-1//1))
    response = change_estimate(fixture("trustwareUsdc"), "toToken", checksum_case)

    assert {:ok, %{term_evidence: %{to_token: :response_echo}}} =
             Payments.preview_wallet_funding(:trustware, request(), transport(response))
  end

  test "requires the literal preview marker and rejects execution material" do
    for value <- [:absent, "true", false] do
      response = change_estimate(fixture("xochiUsdc"), "preview", value)

      assert {:error, :missing_preview_marker} =
               replay_xochi(request(), transport(response))
    end

    for field <-
          ~w(intent_id quoteId txReq eip712Data pullAuthorization deposit_address escrow stream_topic) do
      response = change_estimate(fixture("xochiUsdc"), field, %{})

      assert {:error, :execution_material} =
               replay_xochi(request(), transport(response))
    end

    response = change_estimate(fixture("trustwareUsdc"), "route", %{"transaction" => %{}})

    assert {:error, :execution_material} =
             Payments.preview_wallet_funding(:trustware, request(), transport(response))
  end

  test "keeps undocumented Trustware rejections as HTTP errors and identifies malformed replies" do
    for {response, reason} <- [
          {{404, %{"code" => "no_route_available"}}, {:http, 404}},
          {{404, %{}}, {:http, 404}},
          {{503, %{}}, {:http, 503}},
          {{401, %{}}, {:http, 401}},
          {{302, %{}}, {:http, 302}},
          {{200, %{"data" => %{}}}, :invalid_response},
          {change_estimate(fixture("trustwareUsdc"), "fromAmount", :absent), :invalid_response},
          {change_estimate(fixture("trustwareUsdc"), "toAmount", 99_100_000), :invalid_response}
        ] do
      assert {:error, ^reason} =
               Payments.preview_wallet_funding(:trustware, request(), transport(response))
    end

    assert {:error, :transport_error} =
             Payments.preview_wallet_funding(:trustware, request(), fn _ -> {:error, :timeout} end)
  end

  test "malformed requests fail before transport and omitted Trustware slippage uses its default" do
    never = fn _ -> flunk("invalid request reached transport") end

    for request <- [%{request() | from_amount: "0"}, %{request() | to_address: ""}] do
      assert {:error, :invalid_request} =
               Payments.preview_wallet_funding(:trustware, request, never)
    end

    request = %{request() | slippage_bps: nil}

    assert {:ok, _} =
             Payments.preview_wallet_funding(
               :trustware,
               request,
               transport(fixture("trustwareUsdc"))
             )

    assert_received {:post, "/api/v1/routes/quote", body}
    refute Map.has_key?(body, "slippage")
  end

  test "Xochi requires a timezone-bearing expiry strictly after observation" do
    response = fixture("xochiUsdc")
    cutoff = ~U[2026-12-04 00:00:30.000Z]

    assert {:ok, %{observed_at: observed_at, observation_source: :replay}} =
             Payments.preview_wallet_funding(:xochi, request(), transport(response),
               observed_at: DateTime.add(cutoff, -1, :millisecond)
             )

    assert DateTime.diff(cutoff, observed_at, :millisecond) == 1

    for time <- [cutoff, DateTime.add(cutoff, 1, :millisecond)] do
      assert {:error, :expired_preview} =
               Payments.preview_wallet_funding(:xochi, request(), transport(response),
                 observed_at: time
               )
    end

    for {value, reason} <- [
          {:absent, :missing_expiry},
          {nil, :missing_expiry},
          {0, :invalid_expiry},
          {"tomorrow", :invalid_expiry},
          {"2026-12-04T00:00:30", :invalid_expiry}
        ] do
      invalid = change_estimate(response, "expiry", value)
      assert {:error, ^reason} = replay_xochi(request(), transport(invalid))
    end
  end

  test "public default checks the clock after transport without assigning Trustware a TTL" do
    before_request = DateTime.utc_now()

    transport = fn opts ->
      future_expiry = DateTime.utc_now() |> DateTime.add(30, :second) |> DateTime.to_iso8601()
      response = change_estimate(fixture("xochiUsdc"), "expiry", future_expiry)
      transport(response).(opts)
    end

    assert {:ok,
            %{observation_source: :clock, observed_at: time, freshness: :valid_at_observation}} =
             Payments.preview_wallet_funding(:xochi, request(), transport)

    assert DateTime.compare(time, before_request) in [:eq, :gt]

    response = change_estimate(fixture("xochiUsdc"), "expiry", "2000-01-01T00:00:00Z")

    assert {:error, :expired_preview} =
             Payments.preview_wallet_funding(:xochi, request(), transport(response))

    assert {:ok,
            %{
              observation_source: :replay,
              freshness: :unknown,
              expiry: nil,
              observed_at: @observed_at
            }} =
             Payments.preview_wallet_funding(
               :trustware,
               request(),
               transport(fixture("trustwareUsdc")),
               observed_at: @observed_at
             )
  end

  test "Xochi declines preserve recognized categories and validated provider bounds" do
    response =
      decline(%{
        "error_category" => "amount_too_small",
        "minimum_amount_usd" => 37.25,
        "min_fillable_usd" => 20,
        "max_order_usd" => 500,
        "error" => "provider prose",
        "detail" => "solver prose"
      })

    assert {:error,
            {:declined, :xochi,
             %{
               category: "amount_too_small",
               minimum_amount_usd: 37.25,
               min_fillable_usd: 20,
               observation_source: :replay,
               observed_at: @observed_at
             } = details}} =
             replay_xochi(request(), transport(response))

    refute Map.has_key?(details, :max_order_usd)
    refute Map.has_key?(details, :error)
    refute Map.has_key?(details, :detail)
    assert_received {:post, "/api/intent/quote", %{"from_amount" => "100000000"}}
    refute_received {:post, _, _}

    for {fields, category} <- [
          {%{"error_category" => "malformed_to_amount"}, "malformed_to_amount"},
          {%{"error_category" => "future_category", "minimum_amount_usd" => 99}, :unknown},
          {%{}, :unknown},
          {%{
             "error_category" => "amount_too_small",
             "minimum_amount_usd" => "37.25",
             "min_fillable_usd" => -1
           }, "amount_too_small"}
        ] do
      assert {:error, {:declined, :xochi, details}} =
               replay_xochi(request(), transport(decline(fields)))

      assert details == %{
               category: category,
               observed_at: @observed_at,
               observation_source: :replay
             }
    end
  end

  test "Xochi validates positive canonical uint256 inputs without changing wire atoms" do
    uint256_max = Integer.pow(2, 256) - 1
    never = fn _ -> flunk("invalid amount reached transport") end

    for amount <- ["0", "01", Integer.to_string(uint256_max + 1)] do
      assert {:error, :invalid_request} =
               replay_xochi(%{request() | from_amount: amount}, never)
    end

    for amount <- ["100000000000000000000", Integer.to_string(uint256_max)] do
      request = %{request() | from_token: @arb, from_amount: amount}
      assert {:ok, _} = replay_xochi(request, transport(fixture("xochiUsdc")))

      assert_received {:post, "/api/intent/quote",
                       %{"from_token" => @arb, "from_amount" => ^amount}}
    end
  end

  test "Xochi uses the pinned solver slippage range and Trustware uses percent independently" do
    never = fn _ -> flunk("invalid slippage reached transport") end

    for bps <- [-1, 0, 501, 5000, 5001, 1.5] do
      assert {:error, :invalid_request} =
               replay_xochi(%{request() | slippage_bps: bps}, never)
    end

    for {slippage, wire_value} <- [{1, 1}, {500, 500}, {nil, 100}] do
      assert {:ok, _} =
               replay_xochi(
                 %{request() | slippage_bps: slippage},
                 transport(fixture("xochiUsdc"))
               )

      assert_received {:post, "/api/intent/quote", %{"slippage_bps" => ^wire_value}}
    end

    for {slippage, wire_value} <- [{0, 0}, {125, 1.25}, {501, 5.01}] do
      assert {:ok, _} =
               Payments.preview_wallet_funding(
                 :trustware,
                 %{request() | slippage_bps: slippage},
                 transport(fixture("trustwareUsdc"))
               )

      assert_received {:post, "/api/v1/routes/quote", %{"slippage" => ^wire_value}}
    end

    assert {:error, :invalid_request} =
             Payments.preview_wallet_funding(:trustware, %{request() | slippage_bps: -1}, never)
  end

  test "published Trustware documentation example preserves fees in their own denominations" do
    %{"request" => wire, "body" => body} = @published

    request = %Request{
      from_chain_id: wire["fromChain"],
      to_chain_id: wire["toChain"],
      from_token: wire["fromToken"],
      to_token: wire["toToken"],
      from_address: wire["fromAddress"],
      to_address: wire["toAddress"],
      from_amount: wire["fromAmount"],
      slippage_bps: 100
    }

    assert {:ok, estimate} =
             Payments.preview_wallet_funding(:trustware, request, transport({200, body}))

    assert_received {:post, "/api/v1/routes/quote", ^wire}
    assert estimate.expected_atoms == "1994795"
    assert estimate.minimum_atoms == "1974049"
    assert estimate.fees == Map.take(body["data"]["estimate"], ~w(fees totalFeesUsd))
    assert [origin_fee, other_fee] = estimate.fees["fees"]
    assert origin_fee["token"]["chainId"] == "43114"
    assert other_fee["token"]["chainId"] == "137"
    refute other_fee["token"]["address"] == request.to_token
    assert estimate.term_evidence.to_token == :request_only
  end

  test "malformed Trustware valuations and fees stay out of economics" do
    response =
      fixture("trustwareUsdc")
      |> change_estimate("toAmountUsd", "")
      |> change_estimate("totalFeesUsd", "-0.01")
      |> change_estimate("fees", [
        %{"type" => "fee", "amount" => "1", "token" => %{"address" => @arb}}
      ])

    assert {:ok, %{expected_usd: nil, fees: fees}} =
             Payments.preview_wallet_funding(:trustware, request(), transport(response))

    assert fees == %{}

    {status, body} = fixture("trustwareUsdc")

    body =
      update_in(body, ["data", "estimate", "fees"], fn [fee] ->
        [
          fee
          |> Map.put("amountUsd", %{"raw" => 1})
          |> put_in(["token", "extra"], %{"payload" => "opaque"})
        ]
      end)

    assert {:ok, %{fees: %{"fees" => [fee]}}} =
             Payments.preview_wallet_funding(:trustware, request(), transport({status, body}))

    assert fee["amount"] == "900000"
    refute Map.has_key?(fee, "amountUsd")
    refute Map.has_key?(fee["token"], "extra")
  end

  test "Xochi projects fee layers and keeps unknown units and invalid values out of comparable fees" do
    response =
      fixture("xochiUsdc")
      |> change_estimate("fee_breakdown", %{
        "total_fee" => "123456",
        "solver_fee" => "-1",
        "total_usd" => "1.25",
        "gas_floor" => %{"amount" => "0", "usd" => "0.00", "raw" => %{}}
      })
      |> change_estimate("fee_denomination", "mystery")
      |> change_estimate("cost_bps", -4)
      |> change_estimate("estimated_gas_cost", %{})
      |> change_estimate("gasless_fee", 99)

    assert {:ok, %{fees: fees, advisory_fees: advisory}} =
             replay_xochi(request(), transport(response))

    assert fees == %{}

    assert advisory == %{
             "xochi_fee" => "700000",
             "xochi_fee_rate" => "0.70%",
             "fee_breakdown" => %{
               "total_fee" => "123456",
               "total_usd" => "1.25",
               "gas_floor" => %{"amount" => "0", "usd" => "0.00"}
             }
           }

    response = change_estimate(response, "fee_denomination", "origin")

    assert {:ok,
            %{
              fees: %{} = fees,
              advisory_fees: %{
                "xochi_fee" => "700000",
                "fee_breakdown" => breakdown,
                "fee_denomination" => "origin"
              }
            }} =
             replay_xochi(request(), transport(response))

    assert fees == %{}
    assert breakdown["total_fee"] == "123456"
    refute Map.has_key?(breakdown, "solver_fee")
  end

  test "Xochi validates complete known-unit breakdowns and reconciles large atomic totals" do
    layer_sum = 10_000_000_000_000_000_005

    cases = [
      {complete_breakdown(layer_sum), "origin"},
      {Map.delete(complete_breakdown(layer_sum + 1), "discount"), "destination"}
    ]

    for {breakdown, unit} <- cases do
      assert {:ok, estimate} = replay_xochi(request(), transport(fee_response(breakdown, unit)))
      assert estimate.fees == %{"fee_breakdown" => breakdown, "fee_denomination" => unit}
      refute Map.has_key?(estimate.advisory_fees, "fee_breakdown")
      assert estimate.advisory_fees["xochi_fee"] == "700000"
    end
  end

  test "Xochi demotes missing, malformed, or unscoped breakdowns without losing payout" do
    complete = complete_breakdown(10_000_000_000_000_000_005)

    cases = [
      {Map.delete(complete, "routing_fee_bps"), "origin"},
      {update_in(complete["gas_floor"], &Map.delete(&1, "usd")), "origin"},
      {put_in(complete["gas_floor"]["amount"], "0.5"), "origin"},
      {Map.put(complete, "total_bps", "70"), "origin"},
      {Map.put(complete, "discount", nil), "origin"},
      {put_in(complete["discount"]["extra"], true), "origin"},
      {complete, "unknown"}
    ]

    for {breakdown, unit} <- cases do
      assert {:ok, estimate} = replay_xochi(request(), transport(fee_response(breakdown, unit)))
      assert estimate.expected_atoms == "99300000"
      assert estimate.fees == %{}
      assert estimate.advisory_fees["fee_breakdown"]["total_fee"] == complete["total_fee"]
      expected_unit = if unit == "origin", do: unit
      assert estimate.advisory_fees["fee_denomination"] == expected_unit
    end
  end

  test "Xochi suppresses a breakdown whose components exceed its total by one atom" do
    response = fee_response(complete_breakdown(10_000_000_000_000_000_004), "destination")

    assert {:ok, estimate} = replay_xochi(request(), transport(response))
    assert estimate.minimum_atoms == "98307000"
    assert estimate.fees == %{}
    assert estimate.advisory_fees == %{"xochi_fee" => "700000", "xochi_fee_rate" => "0.70%"}
  end

  test "Xochi preserves only the observed maximum for a known inventory decline" do
    fields = %{
      "error_category" => "no_liquidity",
      "error" => "opaque",
      "detail" => "opaque",
      "minimum_amount_usd" => 1,
      "min_fillable_usd" => 2
    }

    expected = %{category: "no_liquidity", observation_source: :replay, observed_at: @observed_at}

    for {body, bounds} <- [
          {Map.put(fields, "max_order_usd", 73.25), %{max_order_usd: 73.25}},
          {fields, %{}},
          {Map.put(fields, "max_order_usd", "73.25"), %{}},
          {Map.put(fields, "max_order_usd", 0), %{}}
        ] do
      assert {:error, {:declined, :xochi, details}} =
               replay_xochi(request(), transport(decline(body)))

      assert details == Map.merge(expected, bounds)
      assert_received {:post, "/api/intent/quote", %{"from_amount" => "100000000"}}
      refute_received {:post, _, _}
    end
  end

  defp fee_response(breakdown, unit) do
    fixture("xochiUsdc")
    |> change_estimate("fee_breakdown", breakdown)
    |> change_estimate("fee_denomination", unit)
  end

  defp complete_breakdown(total) do
    %{
      "tier" => "standard",
      "asset_class" => "stable",
      "gas_floor" => %{"amount" => "0", "usd" => "0.00"},
      "solver_fee_bps" => 12,
      "solver_fee" => "10000000000000000000",
      "price_impact_bps" => 7,
      "price_impact" => "2",
      "venue_fee_bps" => 10,
      "venue_fee" => "2",
      "routing_fee_bps" => 3,
      "routing_fee" => "1",
      "total_bps" => 32,
      "total_fee" => Integer.to_string(total),
      "total_usd" => "1.25",
      "surplus_share_pct" => 0,
      "discount" => %{"source" => "promo", "bps" => 1, "amount" => "1"}
    }
  end

  defp replay_xochi(request, transport),
    do: Payments.preview_wallet_funding(:xochi, request, transport, observed_at: @observed_at)

  defp decline(fields) do
    {200,
     Map.merge(
       %{
         "preview" => true,
         "success" => true,
         "can_solve" => false,
         "expiry" => "2026-12-04T00:00:30Z"
       },
       fields
     )}
  end

  defp request do
    {:ok, from_usdc} = Assets.address(42_161, "USDC")
    {:ok, to_usdc} = Assets.address(8453, "USDC")

    %Request{
      from_chain_id: 42_161,
      to_chain_id: 8453,
      from_token: from_usdc,
      to_token: to_usdc,
      from_address: @sender,
      to_address: @recipient,
      from_amount: "100000000",
      slippage_bps: 100
    }
  end

  defp fixture(key) do
    %{"status" => status, "body" => body} = Map.fetch!(@fixtures, key)
    {status, body}
  end

  defp change_estimate({status, %{"data" => %{"estimate" => _}} = body}, key, value),
    do: {status, update_in(body, ["data", "estimate"], &change(&1, key, value))}

  defp change_estimate({status, body}, key, value), do: {status, change(body, key, value)}

  defp change(map, key, :absent), do: Map.delete(map, key)
  defp change(map, key, value), do: Map.put(map, key, value)

  defp transport({status, body}) do
    req =
      Req.new(
        base_url: "https://preview.invalid",
        plug: fn conn ->
          {:ok, json, conn} = Plug.Conn.read_body(conn)
          send(self(), {:post, conn.request_path, Jason.decode!(json)})
          assert conn.method == "POST"
          Req.Test.json(Plug.Conn.put_status(conn, status), body)
        end
      )

    fn options ->
      assert options[:retry] == false
      assert options[:redirect] == false
      Req.request(req, options)
    end
  end
end
