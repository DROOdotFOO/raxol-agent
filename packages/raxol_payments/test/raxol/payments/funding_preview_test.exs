defmodule Raxol.Payments.FundingPreviewTest do
  use ExUnit.Case, async: true

  alias Raxol.Payments
  alias Raxol.Payments.Assets
  alias Raxol.Payments.FundingPreview
  alias Raxol.Payments.FundingPreview.Request

  @fixtures Path.expand("../../fixtures/funding_preview/synthetic.json", __DIR__)
            |> File.read!()
            |> Jason.decode!()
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
             Payments.preview_wallet_funding(:xochi, request, transport(fixture("xochiUsdc")))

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
    assert xochi.fees == %{"xochi_fee" => "700000", "xochi_fee_rate" => "0.70%"}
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
    refusal = {200, %{"preview" => true, "success" => true, "can_solve" => false}}

    assert {:error, :no_route} =
             Payments.preview_wallet_funding(:xochi, request, transport(refusal))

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
               Payments.preview_wallet_funding(provider, request(), transport(response))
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
             Payments.preview_wallet_funding(:xochi, request(), transport(response))

    response =
      {status, Map.put(body, "route", %{"from_chain_id" => 42_161, "to_chain_id" => 8453})}

    assert {:ok, %{term_evidence: %{from_chain_id: :response_echo, to_chain_id: :response_echo}}} =
             Payments.preview_wallet_funding(:xochi, request(), transport(response))

    response = {status, Map.put(body, "route", %{"to_chain_id" => 1})}

    assert {:error, {:unmatched_term, :to_chain_id}} =
             Payments.preview_wallet_funding(:xochi, request(), transport(response))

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
               Payments.preview_wallet_funding(:xochi, request(), transport(response))
    end

    for field <-
          ~w(intent_id quoteId txReq eip712Data pullAuthorization deposit_address escrow stream_topic) do
      response = change_estimate(fixture("xochiUsdc"), field, %{})

      assert {:error, :execution_material} =
               Payments.preview_wallet_funding(:xochi, request(), transport(response))
    end

    response = change_estimate(fixture("trustwareUsdc"), "route", %{"transaction" => %{}})

    assert {:error, :execution_material} =
             Payments.preview_wallet_funding(:trustware, request(), transport(response))
  end

  test "distinguishes explicit no route, provider errors, malformed replies and transport errors" do
    for {response, reason} <- [
          {{404, %{"code" => "no_route_available"}}, :no_route},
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
