defmodule Raxol.Payments.Ramp.PeerTest do
  use ExUnit.Case, async: true
  alias Raxol.Payments.Actions.Payments
  alias Raxol.Payments.Actions.Payments.{DiscoverRamps, PreviewRamp}
  alias Raxol.Payments.{Checkpoint, Ledger, Ramp, SpendingPolicy}
  alias Raxol.Payments.Ramp.{Onramp, Peer}
  alias Raxol.Payments.Ramps
  alias Raxol.Payments.TestSupport.PeerReadiness
  @fixture Path.expand("../../../fixtures/ramp/peer_quote.json", __DIR__)
  @body @fixture |> File.read!() |> Jason.decode!()
  @v3_fixture Path.expand("../../../fixtures/ramp/peer_quote_v3.json", __DIR__)
  @v3_body @v3_fixture |> File.read!() |> Jason.decode!()
  @usd_hash "0xc4ae21aac0c6549d71dd96035b7e0bdb6c79ebdba8891b666115bc976d16a29e"
  @revolut_hash "0x617f88ab82b5c1b014c539f7e75121427f0bb50a4c58b187a238531e7d58605d"
  @now ~U[2026-11-16 12:00:00Z]

  defmodule TimeoutAdapter do
    @moduledoc false
    def run(request), do: {request, %Req.TransportError{reason: :timeout}}
  end

  defp intent do
    fiat = %{"kind" => "fiat", "currency" => "USD", "decimals" => 2}

    %{
      "contract_version" => "ramp/1",
      "kind" => "intent",
      "direction" => "onramp",
      "fiat" => fiat,
      "crypto" => %{
        "kind" => "crypto",
        "chain_id" => "eip155:8453",
        "asset_id" => @body["responseObject"]["token"]["token"],
        "symbol" => "USDC",
        "decimals" => 6
      },
      "exact" => %{"side" => "fiat", "money" => %{"asset" => fiat, "atomic" => "10000"}},
      "recipient" => "0x0000000000000000000000000000000000000001"
    }
  end

  defp context(body \\ @body, opts \\ []) do
    %{
      user: "0x0000000000000000000000000000000000000001",
      orchestrator: "0x0000000000000000000000000000000000000002",
      interaction_ready: true,
      ready_rails: ["wise"],
      now: fn -> @now end,
      req_options: [
        plug: fn conn ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          sent = Jason.decode!(raw)

          assert conn.request_path ==
                   if(opts[:exact_token],
                     do: "/v3/quote/best-by-platform-exact-token",
                     else: "/v3/quote/best-by-platform"
                   )

          assert sent[if(opts[:exact_token], do: "exactTokenAmount", else: "exactFiatAmount")] ==
                   opts[:amount] || if(opts[:exact_token], do: "99000000", else: "100000000")

          assert sent["escrowAddresses"] == ["0x777777779d229cdf3110e9de47943791c26300ef"]
          assert sent["quotePreference"] == "EXCLUSIVE_BUYER_TEE"
          assert sent["fiatCurrency"] == "USD"
          refute Map.has_key?(sent, "mode")
          refute Map.has_key?(sent, "amount")

          conn =
            Plug.Conn.put_resp_header(
              conn,
              "date",
              opts[:date] || "Mon, 16 Nov 2026 12:00:00 GMT"
            )

          conn = if opts[:age], do: Plug.Conn.put_resp_header(conn, "age", opts[:age]), else: conn
          Plug.Conn.send_resp(conn, opts[:status] || 200, Jason.encode!(body))
        end
      ]
    }
  end

  test "fresh discovery and preview requote with exact cents and atomic fees" do
    ctx = context()
    assert {:ok, [offer]} = Ramps.discover(intent(), ctx)
    assert offer.bounds["maximum"]["atomic"] == "10000"

    assert {:ok, preview} =
             Ramps.preview(intent(), offer.offer_id, offer.capability_revision, ctx)

    assert preview.pay["atomic"] == "10000"
    assert preview.receive["atomic"] == "99000000"
    assert preview.fees |> hd() |> get_in(["money", "atomic"]) == "1000000"
    assert preview.leg_order == ["peer"]
    assert {:ok, _} = Ramp.encode(preview)
  end

  test "documented v3 quote binds USD and Revolut through exact-fiat and exact-token previews" do
    fiat = intent()

    token =
      put_in(fiat["exact"], %{
        "side" => "crypto",
        "money" => %{"asset" => fiat["crypto"], "atomic" => "99000000"}
      })

    for {request, exact_token?} <- [{fiat, false}, {token, true}] do
      ctx = v3_context(@v3_body, exact_token: exact_token?)
      assert {:ok, [offer]} = Ramps.discover(request, ctx)
      assert offer.rail["id"] == "revolut"
      assert offer.bounds["maximum"] == request["exact"]["money"]

      assert {:ok, preview} =
               Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)

      assert preview.offer_id == offer.offer_id
      assert preview.capability_revision == offer.capability_revision
      assert preview.pay == %{"asset" => fiat["fiat"], "atomic" => "10000"}
      assert preview.receive["atomic"] == "99000000"
      assert [%{"money" => %{"atomic" => "1000000"}}] = preview.fees

      assert {:ok,
              %{
                payment_method: @revolut_hash,
                fiat_currency: @usd_hash,
                signal_amount: 100_000_000
              }} =
               Checkpoint.fetch(ctx.checkpoint, "peer_onramp_quote:" <> preview.operation_id)
    end
  end

  test "v3 fiat layers are independently bound and hex digits are case insensitive" do
    envelope_path = ["responseObject", "fiat", "currencyCode"]
    quote_path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]
    quote_currency_path = quote_path ++ ["intent", "fiatCurrencyCode"]
    assert {:ok, [offer]} = Ramps.discover(intent(), v3_context(@v3_body, []))

    for path <- [envelope_path, quote_currency_path] do
      for code <- ["USD", "0x" <> String.upcase(binary_part(@usd_hash, 2, 64))] do
        assert {:ok, [^offer]} =
                 Ramps.discover(intent(), v3_context(put_in(@v3_body, path, code), []))
      end

      for code <- ["EUR", Peer.ABI.hash("EUR"), "0x" <> String.duplicate("0", 64)] do
        assert_v3_refused(put_in(@v3_body, path, code), offer)
      end

      {_, body} = pop_in(@v3_body, path)
      assert_v3_refused(body, offer)
    end
  end

  test "exact fiat binds the floored gross at a non-par rate" do
    body =
      update_in(@v3_body, quote_path(), fn quote ->
        quote
        |> Map.merge(%{
          "conversionRate" => "1000000000000000001",
          "zkp2pFeeAmount" => "999999",
          "totalFeeAmount" => "999999"
        })
        |> put_in(["intent", "amount"], "99999999")
      end)

    ctx = v3_context(body, [])
    assert {:ok, [offer]} = Ramps.discover(intent(), ctx)
    preview = reviewed(intent(), ctx)
    assert preview.pay["atomic"] == "10000"
    assert preview.receive["atomic"] == "99000000"
    assert [%{"money" => %{"atomic" => "999999"}}] = preview.fees

    # Both fee tuples reconcile, but only the floored gross matches this rate.
    contradictory = put_in(@v3_body, quote_path() ++ ["conversionRate"], "1000000000000000001")
    assert_v3_refused(contradictory, offer)
    assert {:ok, _} = execute(preview, execution_context(ctx))
    assert_received :widget_started
  end

  test "exact-token terms remain readable and require a separately approved exact-fiat preview" do
    body =
      update_in(@v3_body, quote_path(), fn quote ->
        quote
        |> Map.merge(%{
          "fiatAmount" => "25010000",
          "tokenAmount" => "20006000",
          "conversionRate" => "1250000000000000000",
          "serviceFeeBps" => 1,
          "zkp2pFeeAmount" => "2000",
          "totalFeeAmount" => "2000",
          "economics_validated" => true
        })
        |> put_in(["intent", "amount"], "20008000")
      end)

    token = put_in(exact_token_intent(), ["exact", "money", "atomic"], "20006000")
    fixture = v3_context(body, exact_token: true, amount: "20006000")
    ctx = execution_context(fixture)
    blocked = %{ctx | on_confirm: fn _, _ -> flunk("unbound preview cannot prompt") end}

    inconsistent = put_in(body, quote_path() ++ ["fiatAmount"], "25020000")

    for {fixture_body, cents} <- [{body, "2501"}, {inconsistent, "2502"}] do
      read_context =
        %{
          ctx
          | req_options:
              v3_context(fixture_body, exact_token: true, amount: "20006000").req_options
        }

      preview = reviewed(token, read_context)
      assert preview.pay["atomic"] == cents
      assert preview.receive["atomic"] == "20006000"

      assert {:error, :fresh_quote_required} = execute(preview, blocked)

      direct = reviewed(token, read_context)

      assert {:error, :fresh_quote_required} =
               Onramp.approve(
                 direct.operation_id,
                 direct.quote_id,
                 %{expected_revision: "0", idempotency_key: direct.quote_id},
                 Map.put(blocked, :preview, direct)
               )

      refute_received :widget_started
    end

    fiat = put_in(intent(), ["exact", "money", "atomic"], "2501")
    fiat_context = %{ctx | req_options: v3_context(body, amount: "25010000").req_options}
    preview = reviewed(fiat, fiat_context)
    assert preview.pay["atomic"] == "2501"
    assert {:ok, _} = execute(preview, fiat_context)
    assert_received :widget_started
  end

  test "historical preview and pre-dispatch rows cannot authorize a first handoff" do
    ctx = execution_context(v3_context(@v3_body, []))
    saved = reviewed(intent(), ctx)
    old_quote = "peer_onramp_quote:" <> saved.operation_id
    assert {:ok, terms} = Checkpoint.fetch(ctx.checkpoint, old_quote)

    contradictory =
      terms
      |> Map.delete(:economics_validated)
      |> Map.update!(:conversion_rate, &(&1 + 1))

    assert :ok = Checkpoint.put(ctx.checkpoint, old_quote, contradictory)

    blocked = %{
      ctx
      | on_confirm: fn _, _ -> flunk("historical consent cannot be renewed in place") end
    }

    assert {:error, :fresh_quote_required} = execute(saved, blocked)
    refute_received :widget_started

    fresh = reviewed(intent(), ctx)
    assert {:ok, started} = execute(fresh, ctx)
    assert_received :widget_started

    key = "peer_onramp:" <> fresh.operation_id
    assert {:ok, record} = Checkpoint.fetch(ctx.checkpoint, key)
    older = Map.delete(record, :validated_consent)
    assert :ok = Checkpoint.put(ctx.checkpoint, key, older)
    assert {:ok, ^started} = execute(fresh, blocked)
    assert {:ok, %{peer: %{"state" => "processing"}}} = Ramps.status(fresh.operation_id, ctx)
    refute_received :widget_started

    prepared = %{older | phase: :pre_dispatch, dispatched: false}
    assert :ok = Checkpoint.put(ctx.checkpoint, key, prepared)
    assert {:error, :fresh_quote_required} = execute(fresh, blocked)
    refute_received :widget_started
  end

  defp quote_path, do: ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]

  defp reviewed(request, context) do
    assert {:ok, [offer]} = Ramps.discover(request, context)

    assert {:ok, preview} =
             Ramps.preview(request, offer.offer_id, offer.capability_revision, context)

    preview
  end

  defp execute(preview, context) do
    approval = %{
      quote_id: preview.quote_id,
      command: %{expected_revision: "0", idempotency_key: preview.quote_id}
    }

    Ramps.run(preview.operation_id, approval, Map.put(context, :preview, preview))
  end

  defmodule ProcessingReader do
    def reconcile(_, _), do: {:ok, :processing}
  end

  defp execution_context(context) do
    parent = self()

    Map.merge(context, %{
      ledger: start_supervised!(Ledger),
      agent_id: :peer_economics_test,
      policy: SpendingPolicy.unrestricted(),
      on_confirm: fn _, "peer" -> :approve end,
      onramp_reader: {ProcessingReader, nil},
      widget: fn :intent_signaling, _, _ ->
        send(parent, :widget_started)
        :pending
      end
    })
  end

  test "absent v3 mode does not admit missing or restricted quote policy" do
    quote_path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]
    assert {:ok, [offer]} = Ramps.discover(intent(), v3_context(@v3_body, []))

    for {path, value} <- [
          {["responseObject", "mode"], "all"},
          {["responseObject", "mode"], nil},
          {quote_path ++ ["whitelistEnabled"], true},
          {quote_path ++ ["disputeProtectionRequiresStake"], true},
          {quote_path ++ ["allowedGroupIds"], [Peer.ABI.hash("USD")]},
          {quote_path ++ ["intent", "whitelistHookAddress"], Peer.ABI.address("stakeVaultV2")},
          {quote_path ++ ["intent", "preIntentHookAddress"], Peer.ABI.address("stakeVaultV2")},
          {quote_path ++ ["intent", "escrowAddress"], Peer.ABI.address("stakeVaultV2")},
          {quote_path ++ ["intent", "toAddress"], Peer.ABI.address("escrowV2")},
          {quote_path ++ ["fiatAmount"], "100000001"}
        ] do
      assert_v3_refused(put_in(@v3_body, path, value), offer)
    end

    for suffix <- [
          ["whitelistEnabled"],
          ["disputeProtectionRequiresStake"],
          ["allowedGroupIds"],
          ["intent", "escrowAddress"],
          ["totalFeeAmount"]
        ] do
      {_, body} = pop_in(@v3_body, quote_path ++ suffix)
      assert_v3_refused(body, offer)
    end

    ctx = %{v3_context(@v3_body, []) | ready_rails: []}
    assert {:ok, []} = Ramps.discover(intent(), ctx)
  end

  test "v3 gross signal aliases must agree when both are supplied" do
    path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote", "signalIntentAmount"]
    assert {:ok, [offer]} = Ramps.discover(intent(), v3_context(@v3_body, []))

    matching = put_in(@v3_body, path, "100000000")
    ctx = v3_context(matching, [])
    assert {:ok, [^offer]} = Ramps.discover(intent(), ctx)

    assert {:ok, _preview} =
             Ramps.preview(intent(), offer.offer_id, offer.capability_revision, ctx)

    assert_v3_refused(put_in(@v3_body, path, "100000001"), offer)
  end

  test "an eligible echo only enables historical allowances on two plaintext USD fields" do
    echo = put_in(@v3_body, ["responseObject", "mode"], "eligible")
    quote_path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]

    fiat_paths = [
      ["responseObject", "fiat", "currencyCode"],
      quote_path ++ ["intent", "fiatCurrencyCode"]
    ]

    requests = [intent(), exact_token_intent()]

    for request <- requests, body <- [echo | Enum.map(fiat_paths, &put_in(echo, &1, "USD"))] do
      ctx = v3_context(body, exact_token: request["exact"]["side"] == "crypto")
      assert {:ok, [offer]} = Ramps.discover(request, ctx)

      assert {:ok, _preview} =
               Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)

      for suffix <- [["intent", "escrowAddress"], ["allowedGroupIds"], ["conversionRate"]] do
        {_, incomplete} = pop_in(body, quote_path ++ suffix)
        assert_v3_refused(incomplete, offer, request)
      end
    end

    assert %Ramp.Preview{} = PeerReadiness.verify(intent(), context())
  end

  test "v3 manager fee stays in the rate and derives the same display total on both quote routes" do
    quote_path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]

    with_manager =
      @v3_body
      |> put_in(quote_path ++ ["managerFeeAmount"], "500000")
      |> put_in(quote_path ++ ["intent", "managerFee"], "5000000000000000")
      |> put_in(quote_path ++ ["totalFeeAmount"], "1500000")

    {_, derived} = pop_in(with_manager, quote_path ++ ["totalFeeAmount"])

    for request <- [intent(), exact_token_intent()] do
      opts = [exact_token: request["exact"]["side"] == "crypto"]
      assert {:ok, [offer]} = Ramps.discover(request, v3_context(with_manager, opts))
      assert {:ok, [^offer]} = Ramps.discover(request, v3_context(derived, opts))

      assert {:ok, preview} =
               Ramps.preview(
                 request,
                 offer.offer_id,
                 offer.capability_revision,
                 v3_context(derived, opts)
               )

      assert preview.receive["atomic"] == "99000000"
      assert [%{"money" => %{"atomic" => "1500000"}}] = preview.fees

      for {suffix, value} <- [
            {["tokenAmount"], "100000000"},
            {["tokenAmount"], "98500000"},
            {["intent", "amount"], "101000000"},
            {["zkp2pFeeAmount"], "0"},
            {["serviceFeeBps"], 0},
            {["totalFeeAmount"], "1000000"},
            {["managerFeeAmount"], "0"},
            {["intent", "managerFee"], "0"},
            {["takerReferralFeeAmount"], "1"},
            {["takerReferralFeeBps"], 1}
          ] do
        assert_v3_refused(put_in(with_manager, quote_path ++ suffix, value), offer, request)
      end

      for suffix <- [["zkp2pFeeAmount"], ["intent", "amount"]] do
        {_, incomplete} = pop_in(with_manager, quote_path ++ suffix)
        assert_v3_refused(incomplete, offer, request)
      end

      {_, ambiguous} = pop_in(derived, quote_path ++ ["managerFeeAmount"])
      assert_v3_refused(ambiguous, offer, request)
    end
  end

  test "exact-fiat requires positive net USDC even when all fees reconcile" do
    path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]
    assert {:ok, [offer]} = Ramps.discover(intent(), v3_context(@v3_body, []))

    zero_net =
      @v3_body
      |> put_in(path ++ ["serviceFeeBps"], 10_000)
      |> put_in(path ++ ["zkp2pFeeAmount"], "100000000")
      |> put_in(path ++ ["totalFeeAmount"], "100000000")
      |> put_in(path ++ ["tokenAmount"], "0")

    assert_v3_refused(zero_net, offer)

    legacy = put_in(@body, path ++ ["tokenAmount"], "0")
    assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(legacy))
  end

  test "v3 accepts a consistent manager residual and enforces the protocol rate cap" do
    path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]

    at_cap =
      @v3_body
      |> put_in(path ++ ["intent", "managerFee"], "50000000000000000")
      |> put_in(path ++ ["managerFeeAmount"], "5000000")
      |> put_in(path ++ ["totalFeeAmount"], "6000000")

    {_, residual} = pop_in(at_cap, path ++ ["managerFeeAmount"])
    {_, rate_omitted} = pop_in(residual, path ++ ["intent", "managerFee"])

    for request <- [intent(), exact_token_intent()] do
      opts = [exact_token: request["exact"]["side"] == "crypto"]
      assert {:ok, [offer]} = Ramps.discover(request, v3_context(at_cap, opts))

      for equivalent <- [residual, rate_omitted] do
        ctx = v3_context(equivalent, opts)
        assert {:ok, [^offer]} = Ramps.discover(request, ctx)

        assert {:ok, preview} =
                 Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)

        assert preview.receive["atomic"] == "99000000"
        assert [%{"money" => %{"atomic" => "6000000"}}] = preview.fees
      end

      for body <- [at_cap, residual] do
        assert_v3_refused(
          put_in(body, path ++ ["intent", "managerFee"], "50000000000000001"),
          offer,
          request
        )
      end

      assert_v3_refused(put_in(residual, path ++ ["intent", "managerFee"], "0"), offer, request)

      assert_v3_refused(
        put_in(rate_omitted, path ++ ["totalFeeAmount"], "999999"),
        offer,
        request
      )

      {_, ambiguous} = pop_in(rate_omitted, path ++ ["totalFeeAmount"])
      assert_v3_refused(ambiguous, offer, request)
    end
  end

  defp exact_token_intent do
    fiat = intent()

    put_in(fiat["exact"], %{
      "side" => "crypto",
      "money" => %{"asset" => fiat["crypto"], "atomic" => "99000000"}
    })
  end

  defp assert_v3_refused(body, offer, request \\ intent()) do
    ctx = v3_context(body, exact_token: request["exact"]["side"] == "crypto")
    assert {:error, :invalid_provider_response} = Ramps.discover(request, ctx)

    assert {:error, :invalid_provider_response} =
             Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)
  end

  defp v3_context(body, opts) do
    %{
      context(body, opts)
      | ready_rails: ["revolut"],
        orchestrator: Peer.ABI.address("orchestratorV4")
    }
    |> Map.put(:checkpoint, Checkpoint.ETS.new())
  end

  test "v3 expiry uses the exact UTC instant through requote and approval" do
    path = ["responseObject", "quoteExpiresAt"]
    offset = put_in(@v3_body, path, "2026-11-16T13:01:00.125+01:00")
    equivalent = put_in(@v3_body, path, "2026-11-16T07:01:00.125-05:00")
    canonical = "2026-11-16T12:01:00.125Z"
    ledger = start_supervised!(Ledger)

    for request <- [intent(), exact_token_intent()] do
      opts = [exact_token: request["exact"]["side"] == "crypto"]
      assert {:ok, [offer]} = Ramps.discover(request, v3_context(offset, opts))
      assert offer.availability["valid_until"] == canonical

      ctx = v3_context(equivalent, opts)
      assert {:ok, [^offer]} = Ramps.discover(request, ctx)

      assert {:ok, preview} =
               Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)

      assert preview.expires_at == canonical
      assert preview.offer_id == offer.offer_id
      assert preview.capability_revision == offer.capability_revision

      approval = %{
        quote_id: preview.quote_id,
        command: %{expected_revision: "0", idempotency_key: "test_expiry"}
      }

      at_expiry =
        Map.merge(ctx, %{
          preview: preview,
          now: fn -> ~U[2026-11-16 12:01:00.125Z] end,
          ledger: ledger,
          agent_id: :peer_expiry_test,
          policy: SpendingPolicy.unrestricted(),
          on_confirm: fn _, _ -> flunk("expired preview cannot prompt") end,
          widget: fn _, _, _ -> flunk("expired preview cannot dispatch") end
        })

      assert {:error, :quote_expired} = Ramps.run(preview.operation_id, approval, at_expiry)
      assert {:error, :quote_expired} = Ramps.run(preview.operation_id, approval, at_expiry)

      assert {:error, :invalid_provider_response} =
               Ramps.preview(request, offer.offer_id, offer.capability_revision, at_expiry)
    end
  end

  test "v3 expiry requires a future dated quote and fresh HTTP response" do
    path = ["responseObject", "quoteExpiresAt"]

    for request <- [intent(), exact_token_intent()] do
      opts = [exact_token: request["exact"]["side"] == "crypto"]
      cutoff = put_in(@v3_body, path, "2026-11-16T13:05:00+01:00")
      assert {:ok, [offer]} = Ramps.discover(request, v3_context(cutoff, opts))
      assert offer.availability["valid_until"] == "2026-11-16T12:05:00Z"

      for expiry <- [
            nil,
            "invalid",
            "2026-11-16T12:01:00",
            "2026-11-16T13:00:00+01:00"
          ] do
        assert_v3_refused(put_in(@v3_body, path, expiry), offer, request)
      end

      {_, missing} = pop_in(@v3_body, path)
      assert_v3_refused(missing, offer, request)

      stale = v3_context(cutoff, opts ++ [date: "Mon, 16 Nov 2026 11:59:29 GMT"])
      assert {:error, :invalid_provider_response} = Ramps.discover(request, stale)
    end
  end

  test "v3 truncates fractional precision conservatively on both sides of the local cap" do
    path = ["responseObject", "quoteExpiresAt"]

    for request <- [intent(), exact_token_intent()], separator <- [".", ","] do
      opts = [exact_token: request["exact"]["side"] == "crypto"]

      for {second, tail, canonical} <- [
            {"13:05:00", "000000000", "2026-11-16T12:05:00.000000Z"},
            {"13:04:59", "999999999", "2026-11-16T12:04:59.999999Z"},
            {"13:05:00", "000000001", "2026-11-16T12:05:00.000000Z"},
            {"13:05:00", "000001000", "2026-11-16T12:05:00Z"}
          ] do
        stamp = "2026-11-16T" <> second <> separator <> tail <> "+01:00"
        ctx = v3_context(put_in(@v3_body, path, stamp), opts)
        assert {:ok, [offer]} = Ramps.discover(request, ctx)
        assert offer.availability["valid_until"] == canonical

        assert {:ok, preview} =
                 Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)

        assert preview.expires_at == canonical
      end
    end
  end

  test "v3 caps long quotes at each fresh observation without extending a stored preview" do
    body = put_in(@v3_body, ["responseObject", "quoteExpiresAt"], "2026-11-16T13:07:00+01:00")
    ledger = start_supervised!(Ledger)

    for request <- [intent(), exact_token_intent()] do
      opts = [exact_token: request["exact"]["side"] == "crypto"]
      ctx = v3_context(body, opts)
      assert {:ok, [offer]} = Ramps.discover(request, ctx)
      assert offer.availability["valid_until"] == "2026-11-16T12:05:00Z"

      assert {:ok, original} =
               Ramps.preview(request, offer.offer_id, offer.capability_revision, ctx)

      assert original.expires_at == "2026-11-16T12:05:00Z"

      later = v3_context(body, opts ++ [date: "Mon, 16 Nov 2026 12:01:00 GMT"])
      later = %{later | now: fn -> ~U[2026-11-16 12:01:00Z] end, checkpoint: ctx.checkpoint}
      assert {:ok, [new_offer]} = Ramps.discover(request, later)
      assert new_offer.offer_id == offer.offer_id
      assert new_offer.capability_revision == offer.capability_revision
      assert new_offer.availability["valid_until"] == "2026-11-16T12:06:00Z"

      assert {:ok, fresh} =
               Ramps.preview(request, offer.offer_id, offer.capability_revision, later)

      assert fresh.expires_at == "2026-11-16T12:06:00Z"
      assert fresh.operation_id != original.operation_id

      approval = %{
        quote_id: original.quote_id,
        command: %{expected_revision: "0", idempotency_key: "test_local_expiry"}
      }

      at_expiry =
        Map.merge(later, %{
          preview: original,
          now: fn -> ~U[2026-11-16 12:05:00Z] end,
          ledger: ledger,
          agent_id: :peer_expiry_test,
          policy: SpendingPolicy.unrestricted(),
          on_confirm: fn _, _ -> flunk("expired preview cannot prompt") end,
          widget: fn _, _, _ -> flunk("expired preview cannot dispatch") end
        })

      assert {:error, :quote_expired} = Ramps.run(original.operation_id, approval, at_expiry)
      assert {:error, :quote_expired} = Ramps.run(original.operation_id, approval, at_expiry)
    end
  end

  test "readiness requires an available offer and a successful matching preview" do
    assert %Ramp.Preview{} = PeerReadiness.verify(intent(), context())

    assert_raise ExUnit.AssertionError, fn ->
      PeerReadiness.verify(intent(), %{context() | ready_rails: []})
    end

    calls = start_supervised!({Agent, fn -> 0 end})
    ctx = context()
    plug = ctx.req_options[:plug]

    changed = %{
      ctx
      | req_options: [
          plug: fn conn ->
            case Agent.get_and_update(calls, fn n -> {n, n + 1} end) do
              0 -> plug.(conn)
              _ -> Plug.Conn.send_resp(conn, 400, "")
            end
          end
        ]
    }

    assert_raise ExUnit.AssertionError, fn -> PeerReadiness.verify(intent(), changed) end
    assert Agent.get(calls, & &1) == 2
  end

  test "exact crypto discovery uses the exact-token endpoint without rescaling USDC" do
    base = intent()

    i =
      Map.put(base, "exact", %{
        "side" => "crypto",
        "money" => %{"asset" => base["crypto"], "atomic" => "99000000"}
      })

    assert {:ok, [offer]} = Ramps.discover(i, context(without_intent_pin(), exact_token: true))
    assert offer.bounds["minimum"]["atomic"] == "99000000"

    assert {:ok, preview} =
             Ramps.preview(
               i,
               offer.offer_id,
               offer.capability_revision,
               context(without_intent_pin(), exact_token: true)
             )

    assert preview.pay["atomic"] == "10000"
    assert preview.receive["atomic"] == "99000000"

    conflict =
      update_in(@body, intent_path(), fn value ->
        Map.put(value, "orchestratorAddress", "0x0000000000000000000000000000000000000003")
      end)

    assert {:error, :invalid_provider_response} =
             Ramps.preview(
               i,
               offer.offer_id,
               offer.capability_revision,
               context(conflict, exact_token: true)
             )
  end

  test "an omitted intent orchestrator inherits only a matching required envelope pin" do
    ctx = context(without_intent_pin())
    assert %Ramp.Preview{} = PeerReadiness.verify(intent(), ctx)

    conflict =
      put_in(
        without_intent_pin(),
        ["responseObject", "orchestratorAddress"],
        "0x0000000000000000000000000000000000000003"
      )

    assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(conflict))

    for address <- [nil, "0x0000000000000000000000000000000000000003"] do
      body = update_in(@body, intent_path(), &Map.put(&1, "orchestratorAddress", address))
      assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(body))
    end
  end

  defp without_intent_pin,
    do: update_in(@body, intent_path(), &Map.delete(&1, "orchestratorAddress"))

  defp intent_path,
    do: ["responseObject", "platformQuotes", Access.at(0), "bestQuote", "intent"]

  test "changed price or fees invalidates revision" do
    assert {:ok, [offer]} = Ramps.discover(intent(), context())

    changed =
      put_in(
        @body,
        ["responseObject", "platformQuotes", Access.at(0), "bestQuote", "tokenAmount"],
        "98000000"
      )

    assert {:error, :capability_changed} =
             Ramps.preview(intent(), offer.offer_id, offer.capability_revision, context(changed))
  end

  for {name, path, value} <- [
        {"expired", ["quoteExpiresAt"], "2026-11-16T11:59:00Z"},
        {"undated", ["quoteExpiresAt"], nil},
        {"wrong token", ["token", "token"], "0x0000000000000000000000000000000000000000"},
        {"wrong decimals", ["token", "decimals"], 18},
        {"wrong currency", ["fiat", "currencyCode"], "EUR"},
        {"unknown eligibility", ["mode"], "future"},
        {"malformed rows", ["platformQuotes"], %{}}
      ] do
    @path path
    @value value
    test "rejects #{name}" do
      body = update_in(@body, ["responseObject"], &put_in(&1, @path, @value))
      assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(body))
    end
  end

  test "unknown availability, exact mismatch and gated requirements fail closed" do
    for patch <- [
          %{"available" => "unknown"},
          %{
            "bestQuote" =>
              put_in(
                hd(@body["responseObject"]["platformQuotes"])["bestQuote"],
                ["fiatAmount"],
                "100000001"
              )
          },
          %{
            "bestQuote" =>
              put_in(
                hd(@body["responseObject"]["platformQuotes"])["bestQuote"],
                ["disputeProtectionRequiresStake"],
                true
              )
          }
        ] do
      body =
        update_in(
          @body,
          ["responseObject", "platformQuotes", Access.at(0)],
          &Map.merge(&1, patch)
        )

      assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(body))
    end
  end

  test "ready discovery and preview ignore quote requirements on an unready rail" do
    [wise] = @body["responseObject"]["platformQuotes"]

    revolut =
      wise
      |> Map.put("platform", "revolut")
      |> put_in(["bestQuote", "intent", "processorName"], "revolut")
      |> put_in(["bestQuote", "paymentMethod"], "revolut")

    for quote <- [
          Map.put(revolut["bestQuote"], "whitelistEnabled", true),
          Map.put(revolut["bestQuote"], "disputeProtectionRequiresStake", true),
          Map.delete(revolut["bestQuote"], "totalFeeAmount")
        ] do
      body =
        put_in(@body, ["responseObject", "platformQuotes"], [
          wise,
          Map.put(revolut, "bestQuote", quote)
        ])

      assert %Ramp.Preview{} = PeerReadiness.verify(intent(), context(body))

      assert {:error, :invalid_provider_response} =
               Ramps.discover(intent(), %{context(body) | ready_rails: ["wise", "revolut"]})
    end

    for malformed <- [Map.delete(revolut, "platform"), Map.put(revolut, "bestQuote", nil)] do
      body = put_in(@body, ["responseObject", "platformQuotes"], [wise, malformed])
      assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(body))
    end
  end

  test "SDK method spellings preserve one offer, preview and checkpointed method" do
    [wise] = @body["responseObject"]["platformQuotes"]
    hash = "0x554a007c2217df766b977723b276671aee5ebb4adaea0edb6433c88b3e61dac5"

    wise =
      wise
      |> put_in(["bestQuote", "signalIntentAmount"], "100000000")
      |> put_in(["bestQuote", "conversionRate"], "1000000000000000000")
      |> put_in(["bestQuote", "intent", "depositId"], 17)

    canonical = put_in(@body, ["responseObject", "platformQuotes"], [wise])
    assert {:ok, [offer]} = Ramps.discover(intent(), context(canonical))

    for method <- ["  WiSe\t", "  " <> String.upcase(hash) <> "  "] do
      equivalent =
        wise
        |> Map.put("platform", " WiSe ")
        |> put_in(["bestQuote", "intent", "processorName"], "\tWIsE ")
        |> put_in(["bestQuote", "paymentMethod"], method)

      body = put_in(@body, ["responseObject", "platformQuotes"], [equivalent])
      ctx = Map.put(context(body), :checkpoint, Checkpoint.ETS.new())

      assert {:ok, [^offer]} = Ramps.discover(intent(), ctx)
      assert offer.rail["id"] == "wise"

      assert {:ok, preview} =
               Ramps.preview(intent(), offer.offer_id, offer.capability_revision, ctx)

      assert {:ok, %{payment_method: ^hash}} =
               Checkpoint.fetch(ctx.checkpoint, "peer_onramp_quote:" <> preview.operation_id)
    end
  end

  test "method and ready quote binding failures remain bounded on discovery and preview" do
    [wise] = @body["responseObject"]["platformQuotes"]
    assert {:ok, [offer]} = Ramps.discover(intent(), context())

    for rows <- [
          [put_in(wise, ["bestQuote", "paymentMethod"], " Revolut ")],
          [put_in(wise, ["bestQuote", "paymentMethod"], Peer.ABI.hash("revolut"))],
          [put_in(wise, ["bestQuote", "intent", "processorName"], " Revolut ")],
          [put_in(wise, ["bestQuote", "intent", "chainId"], "1")],
          [put_in(wise, ["bestQuote", "intent", "toAddress"], context().orchestrator)],
          [wise, Map.put(wise, "platform", " WISE ")],
          [Map.put(wise, "platform", " ")],
          [
            wise
            |> Map.put("platform", "unknown")
            |> put_in(["bestQuote", "intent", "processorName"], "unknown")
            |> put_in(["bestQuote", "paymentMethod"], "unknown")
          ]
        ] do
      body = put_in(@body, ["responseObject", "platformQuotes"], rows)
      ctx = %{context(body) | ready_rails: ["wise", "unknown"]}

      assert {:error, :invalid_provider_response} = Ramps.discover(intent(), ctx)

      assert {:error, :invalid_provider_response} =
               Ramps.preview(intent(), offer.offer_id, offer.capability_revision, ctx)
    end
  end

  test "unavailable liquidity does not produce an offer" do
    body = put_in(@body, ["responseObject", "platformQuotes", Access.at(0), "available"], false)
    assert {:ok, []} = Ramps.discover(intent(), context(body))
  end

  test "cached and failed responses produce bounded errors" do
    assert {:error, :invalid_provider_response} =
             Ramps.discover(intent(), context(@body, age: "5"))

    assert {:error, :provider_unavailable} = Ramps.discover(intent(), context(@body, status: 503))

    ctx = %{
      context()
      | req_options: [adapter: __MODULE__.TimeoutAdapter]
    }

    assert {:error, :provider_unavailable} = Ramps.discover(intent(), ctx)
  end

  test "caller cannot enable unsupported region, route, asset or browser requirements" do
    assert {:error, :not_supported} = Ramps.discover(Map.put(intent(), "region", "US"), context())

    assert {:error, :capability_unavailable} =
             Ramps.discover(Map.put(intent(), "direction", "offramp"), context())

    assert {:error, :setup_required} =
             Ramps.discover(intent(), %{context() | interaction_ready: false})

    assert {:error, :invalid_request} =
             Ramps.discover(Map.put(intent(), "secret", "discard_me"), context())
  end

  test "actions expose only normalized fields and never echo provider extensions" do
    # Synthetic sentinel has no real credential, handle, URL, or proof content.
    body = Map.put(@body, "private_extension", "MUST_BE_DROPPED")
    ctx = %{ramps: context(body)}
    assert {:ok, %{offers: [offer]}} = DiscoverRamps.run(%{intent: intent()}, ctx)

    assert {:ok, result} =
             PreviewRamp.run(
               %{
                 intent: intent(),
                 offer_ref: offer["offer_id"],
                 revision: offer["capability_revision"]
               },
               ctx
             )

    output = Jason.encode!(result)
    refute output =~ "MUST_BE_DROPPED"
    refute output =~ "bestQuote"
    refute output =~ "toAddress"
    assert DiscoverRamps in Payments.actions()
    assert PreviewRamp in Payments.actions()
  end

  test "recorded public failure remains a bounded unavailable result" do
    recording =
      Path.expand("../../../fixtures/ramp/peer_failure_recording.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    assert {:error, :provider_unavailable} =
             Ramps.discover(intent(), context(recording["body"], status: recording["status"]))
  end

  test "stale HTTP observation is rejected even if quote expiry is in the future" do
    assert {:error, :invalid_provider_response} =
             Ramps.discover(intent(), context(@body, date: "Mon, 16 Nov 2026 11:00:00 GMT"))
  end

  test "fractional fiat cents, zero and enormous amounts fail closed" do
    body =
      put_in(
        @body,
        ["responseObject", "platformQuotes", Access.at(0), "bestQuote", "fiatAmount"],
        "100000001"
      )

    assert {:error, :invalid_provider_response} = Ramps.discover(intent(), context(body))

    for atomic <- ["0", String.duplicate("9", 79)] do
      assert {:error, :invalid_request} =
               Ramps.discover(put_in(intent(), ["exact", "money", "atomic"], atomic), context())
    end
  end

  test "live availability cannot upgrade an unready rail" do
    assert {:ok, []} = Ramps.discover(intent(), Map.put(context(), :ready_rails, []))
  end

  test "execution requires durable coordination" do
    assert Peer.approve(nil, nil, nil, %{}) == {:error, :checkpoint_required}
    assert Peer.status(nil, %{}) == {:error, :checkpoint_required}
    assert Peer.recover(nil, nil, nil, %{}) == {:error, :checkpoint_required}
  end

  test "Curator linked-session requirements are bounded setup codes" do
    for status <- [200, 400, 401, 403] do
      assert {:error, :setup_required} =
               Ramps.discover(
                 intent(),
                 context(%{"message" => "A Privy session linked to the wallet is required"},
                   status: status
                 )
               )
    end
  end
end
