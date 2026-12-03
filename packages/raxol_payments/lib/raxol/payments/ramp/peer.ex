defmodule Raxol.Payments.Ramp.Peer do
  @moduledoc """
  Peer Curator onramp reads and concrete maker/offramp execution, pinned to
  @zkp2p/sdk 0.15.0-rc.11.

  Requires trusted `:user` and `:orchestrator` addresses in context and a validated
  `:intent`. `:req_options` injects Req's transport (e.g. a Plug in unit tests).
  `:now` may supply a deterministic clock. No raw payload is returned or logged.

  HTTP Date must be within 30 seconds, Age must be absent/zero, and expiry
  must be future. Offers and previews expire at the earlier of the provider
  deadline and five minutes after the local observation. The exposed deadline
  is UTC and truncates precision beyond microseconds.

  Direct USD/Base USDC ramps without region constraints are supported.
  Onramp execution delegates to `Onramp`, offramp execution to `Peer.Maker`.
  The default maker implementation
  reads fresh Base protocol/oracle and public-indexer evidence. Browser and payment-account
  enrollment readiness must be attested by the trusted caller (`:interaction_ready` and a per-rail `:ready_rails` allowlist); otherwise
  no executable offers are returned. Availability is quote-specific, so offer bounds
  equal the exact requested amount. Requoting preserves the offer reference but
  changes the revision when amounts, fees, or requirements change.
  """
  @behaviour Raxol.Payments.Ramp.Provider
  alias Raxol.Payments.{Checkpoint, Ramp}
  alias Raxol.Payments.Ramp.{Coherence, Onramp}
  alias Raxol.Payments.Ramp.Peer.{ABI, Discovery, LiveReads, Maker, OnrampReads}
  @rate_scale 1_000_000_000_000_000_000
  # OrchestratorV4 and RateManagerV1 cap manager fees at 5% in 1e18 units.
  @max_manager_fee 50_000_000_000_000_000
  @usdc "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
  @disclosures %{
    "public_state" => ["base_settlement"],
    "identity_visible_to" => ["fiat_counterparty", "payment_platform"],
    "liveness_dependencies" => ["peer", "peer_tee", "base"]
  }

  @impl true
  def capabilities(%{intent: %Ramp.Intent{direction: "offramp"}} = context),
    do: Discovery.capabilities(context)

  def capabilities(context) do
    with {:ok, entries} <- fetch(context) do
      {:ok, Enum.map(entries, &elem(&1, 0))}
    end
  end

  @impl true
  def preview(%Ramp.Intent{direction: "offramp"} = intent, offer_ref, revision, context),
    do: Discovery.preview(intent, offer_ref, revision, context)

  def preview(intent, offer_ref, revision, context) do
    with {:ok, entries} <- fetch(Map.put(context, :intent, intent)),
         {offer, values, terms} <-
           Enum.find(entries, fn {offer, _, _} -> offer.offer_id == offer_ref end),
         true <- offer.capability_revision == revision,
         {:ok, preview} <- preview_message(offer, values, intent),
         :ok <- OnrampReads.remember_preview(context, preview, intent, terms) do
      {:ok, preview}
    else
      nil -> {:error, :capability_changed}
      false -> {:error, :capability_changed}
      {:error, code} -> {:error, code}
    end
  end

  @impl true
  def approve(operation, quote, command, context) do
    case coordinator(operation, context) do
      Onramp ->
        Onramp.approve(operation, quote, command, Map.put(context, :peer_quote_required, true))

      module ->
        module.approve(operation, quote, command, context)
    end
  end

  @impl true
  def status(operation, context), do: coordinator(operation, context).status(operation, context)

  @impl true
  def recover(operation, action, command, context) do
    case coordinator(operation, context) do
      Onramp when action == "check_status" -> Onramp.status(operation, context)
      Onramp -> Onramp.resume(operation, action, command, context)
      module -> module.recover(operation, action, command, context)
    end
  end

  defp coordinator(operation, context) do
    cond do
      match?(
        {:ok, _},
        Checkpoint.fetch(context[:checkpoint], "peer_onramp:" <> to_string(operation))
      ) ->
        Onramp

      match?(
        {:ok, _},
        Checkpoint.fetch(context[:checkpoint], "peer_maker:" <> to_string(operation))
      ) ->
        Maker

      true ->
        coordinator_for(context[:intent])
    end
  end

  defp coordinator_for(%Ramp.Intent{direction: "offramp"}), do: Maker
  defp coordinator_for(_), do: Onramp

  defp fetch(%{intent: %Ramp.Intent{} = intent} = context) do
    with :ok <- supported(intent, context),
         {:ok, response} <- request(intent, context) do
      normalize(response, intent, context)
    end
  rescue
    _ -> {:error, :invalid_provider_response}
  catch
    _, _ -> {:error, :provider_unavailable}
  end

  defp fetch(_), do: {:error, :invalid_request}

  defp supported(intent, context) do
    cond do
      not direct_onramp?(intent) ->
        {:error, :not_supported}

      intent.fiat["currency"] != "USD" or intent.fiat["decimals"] != 2 ->
        {:error, :not_supported}

      not base_usdc?(intent.crypto) ->
        {:error, :not_supported}

      not configured_wallets?(context) ->
        {:error, :invalid_request}

      not positive_amount?(intent) ->
        {:error, :invalid_request}

      context[:interaction_ready] != true ->
        {:error, :setup_required}

      true ->
        :ok
    end
  end

  defp configured_wallets?(c), do: address?(c[:user]) and address?(c[:orchestrator])

  defp direct_onramp?(i), do: i.direction == "onramp" and is_nil(i.route) and is_nil(i.region)

  defp base_usdc?(a),
    do:
      a["chain_id"] == "eip155:8453" and Coherence.address(a) == @usdc and
        a["decimals"] == 6 and a["symbol"] == "USDC"

  defp positive_amount?(intent) do
    amount = request_amount(intent)

    byte_size(amount) <= 78 and String.to_integer(amount) > 0 and
      String.to_integer(amount) < Integer.pow(2, 256)
  end

  defp request_amount(intent) do
    amount = String.to_integer(intent.exact["money"]["atomic"])
    factor = if intent.exact["side"] == "fiat", do: 10_000, else: 1
    Integer.to_string(amount * factor)
  end

  defp request(intent, context) do
    exact_fiat = intent.exact["side"] == "fiat"
    endpoint = if exact_fiat, do: "best-by-platform", else: "best-by-platform-exact-token"
    amount_key = if exact_fiat, do: "exactFiatAmount", else: "exactTokenAmount"
    # Curator represents both fiat and USDC at six decimals. Contract USD uses cents.
    body = %{
      "fiatCurrency" => intent.fiat["currency"],
      "user" => context.user,
      "recipient" => intent.recipient,
      "destinationChainId" => 8453,
      "destinationToken" => @usdc,
      "escrowAddresses" => [ABI.address("escrowV2")],
      amount_key => request_amount(intent),
      "quotePreference" => "EXCLUSIVE_BUYER_TEE"
    }

    options = [
      method: :post,
      url: "https://api.zkp2p.xyz/v3/quote/" <> endpoint,
      json: body,
      headers: [{"cache-control", "no-cache, no-store"}],
      retry: false,
      redirect: false,
      receive_timeout: 5_000,
      connect_options: [timeout: 5_000],
      decode_body: false
    ]

    case Req.request(Keyword.merge(options, Map.get(context, :req_options, []))) do
      {:ok, %{status: 200} = response} ->
        if session_required?(response.body), do: {:error, :setup_required}, else: {:ok, response}

      {:ok, %{status: status}} when status in [401, 403] ->
        {:error, :setup_required}

      {:ok, response} ->
        if session_required?(response.body),
          do: {:error, :setup_required},
          else: {:error, :provider_unavailable}

      _ ->
        {:error, :provider_unavailable}
    end
  end

  # Classify only a bounded message in memory; never retain upstream text.
  defp session_required?(body) do
    with {:ok, %{"message" => message}} <- decode_body(body),
         true <- is_binary(message) do
      Regex.match?(
        ~r/privy|wallet.{0,32}link|unauthenticated|unauthorized|authentication required/i,
        String.slice(message, 0, 512)
      )
    else
      _ -> false
    end
  end

  defp normalize(response, intent, context) do
    now = Map.get(context, :now, &DateTime.utc_now/0).()

    with true <- fresh_response?(response, now),
         {:ok, body} <- decode_body(response.body),
         %{"success" => true, "responseObject" => data} <- body,
         true <- valid_corridor?(data, intent, context),
         {:ok, deadline} <- quote_deadline(data["quoteExpiresAt"], now),
         platforms when is_list(platforms) and length(platforms) <= 128 <- data["platformQuotes"] do
      data = Map.put(data, "quoteExpiresAt", deadline)
      entries = Enum.map(platforms, &normalize_platform(&1, data, intent, now, context))

      collect_offers(Enum.reject(entries, &is_nil/1))
    else
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp quote_deadline(value, now) when is_binary(value) do
    with {:ok, expiry, _offset} <- DateTime.from_iso8601(value),
         :gt <- DateTime.compare(expiry, now) do
      limit = DateTime.add(now, 300, :second)
      deadline = if DateTime.compare(expiry, limit) == :gt, do: limit, else: expiry
      {:ok, DateTime.to_iso8601(deadline, :extended, 0)}
    end
  end

  defp quote_deadline(_, _), do: :error

  defp collect_offers(entries) do
    with false <- :error in entries,
         ids = Enum.map(entries, fn {offer, _, _} -> offer.offer_id end),
         true <- Enum.uniq(ids) == ids do
      {:ok, entries}
    else
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp decode_body(body) when is_binary(body) and byte_size(body) <= 262_144,
    do: Jason.decode(body)

  defp decode_body(_), do: :error

  defp fresh_response?(response, now) do
    with [date] <- Req.Response.get_header(response, "date"),
         {:ok, observed} <- Req.Utils.parse_http_date(date) do
      Req.Response.get_header(response, "age") in [[], ["0"]] and
        abs(DateTime.diff(now, observed)) <= 30
    else
      _ -> false
    end
  end

  defp valid_corridor?(d, i, c) do
    fiat_code?(d["fiat"]["currencyCode"], i.fiat["currency"]) and
      d["token"]["chainId"] == 8453 and d["token"]["decimals"] == 6 and
      String.downcase(d["token"]["token"]) == @usdc and
      String.downcase(d["orchestratorAddress"]) == String.downcase(c.orchestrator) and
      v3_quote_mode?(d)
  end

  # Both v3 best-by-platform operations declare hashed fiat and no mode.
  defp fiat_code?(code, iso) do
    code == iso or LiveReads.same?(code, ABI.config()["currencyHash"])
  end

  defp v3_quote_mode?(data), do: Map.fetch(data, "mode") in [:error, {:ok, "eligible"}]

  defp normalize_platform(%{"supported" => false}, _, _, _, _), do: nil
  defp normalize_platform(%{"supported" => true, "available" => false}, _, _, _, _), do: nil

  defp normalize_platform(
         %{"supported" => true, "available" => true, "platform" => rail, "bestQuote" => q},
         data,
         intent,
         now,
         context
       )
       when is_binary(rail) and is_map(q) do
    rail = canonical_method(rail)

    cond do
      rail == "" ->
        :error

      rail in Map.get(context, :ready_rails, []) ->
        normalize_ready_quote(q, rail, data, intent, now)

      true ->
        nil
    end
  end

  defp normalize_platform(_, _, _, _, _), do: :error

  defp normalize_ready_quote(q, rail, data, intent, now) do
    legacy? = legacy_quote?(q, data)

    with %{"paymentMethodHash" => method_hash} <- ABI.config()["rails"][rail],
         true <- valid_quote?(q, rail, method_hash, intent, data, legacy?),
         {:ok, fee} <- quote_fee(q, legacy?),
         {:ok, values} <- quote_values(q, intent, fee),
         terms = OnrampReads.quote_terms(q, method_hash, intent.fiat["currency"]),
         true <- usable_quote_terms?(terms, q, legacy?),
         {:ok, terms} <- economic_terms(terms, q, intent.exact["side"], legacy?),
         {:ok, offer} <- offer_message(rail, values, terms, data, intent, now) do
      {offer, values, terms}
    else
      _ -> :error
    end
  end

  defp legacy_quote?(quote, data) do
    data["mode"] == "eligible" and data["fiat"]["currencyCode"] == "USD" and
      quote["intent"]["fiatCurrencyCode"] == "USD"
  end

  defp usable_quote_terms?(terms, _, _) when is_map(terms), do: true

  defp usable_quote_terms?(nil, quote, true) do
    not (Map.has_key?(quote, "signalIntentAmount") and Map.has_key?(quote["intent"], "amount"))
  end

  defp usable_quote_terms?(nil, _, false), do: false

  # Historical envelopes retain read-only compatibility.
  defp economic_terms(terms, _, _, true), do: {:ok, terms}

  defp economic_terms(terms, quote, "fiat", false) do
    fiat = LiveReads.uint!(quote["fiatAmount"])

    if terms.signal_amount == div(fiat * @rate_scale, terms.conversion_rate),
      do: {:ok, Map.put(terms, :economics_validated, true)},
      else: :error
  end

  # Exact-token payable fiat cannot be independently checked before signaling.
  defp economic_terms(terms, _, "crypto", false), do: {:ok, terms}

  # SDK 0.17.0 compares trimmed, lowercase names and the registered method hash.
  defp canonical_method(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp canonical_method(_), do: nil

  defp valid_quote?(q, rail, method_hash, i, d, legacy?) do
    exact_key = if i.exact["side"] == "fiat", do: "fiatAmount", else: "tokenAmount"

    q[exact_key] == request_amount(i) and
      canonical_method(q["intent"]["processorName"]) == rail and
      canonical_method(q["paymentMethod"]) in [rail, method_hash] and
      fiat_code?(q["intent"]["fiatCurrencyCode"], i.fiat["currency"]) and
      q["intent"]["chainId"] == "8453" and
      String.downcase(q["intent"]["toAddress"]) == String.downcase(i.recipient) and
      bound_deployment?(q["intent"], d, legacy?) and
      eligible_quote?(q, legacy?)
  end

  defp bound_deployment?(intent, data, legacy?) do
    intent_orchestrator?(intent, data["orchestratorAddress"]) and intent_escrow?(intent, legacy?)
  end

  # normalize/3 has already matched the required envelope to the trusted pin.
  defp intent_orchestrator?(intent, orchestrator) do
    case Map.fetch(intent, "orchestratorAddress") do
      :error ->
        true

      {:ok, address} when is_binary(address) ->
        String.downcase(address) == String.downcase(orchestrator)

      _ ->
        false
    end
  end

  defp intent_escrow?(intent, legacy?) do
    case Map.fetch(intent, "escrowAddress") do
      {:ok, address} -> LiveReads.same?(address, ABI.address("escrowV2"))
      :error -> legacy?
    end
  end

  defp eligible_quote?(q, legacy?) do
    default_groups = if legacy?, do: []

    q["whitelistEnabled"] == false and q["disputeProtectionRequiresStake"] == false and
      Map.get(q, "allowedGroupIds", default_groups) == [] and
      is_nil(q["intent"]["whitelistHookAddress"]) and is_nil(q["intent"]["preIntentHookAddress"])
  end

  defp quote_fee(q, true), do: {:ok, q["totalFeeAmount"]}

  defp quote_fee(q, false) do
    gross = LiveReads.uint!(q["intent"]["amount"])
    net = LiveReads.uint!(q["tokenAmount"])
    protocol_fee = LiveReads.uint!(q["zkp2pFeeAmount"])

    with true <- no_referral_fee?(q),
         bps when is_integer(bps) and bps in 0..10_000 <- q["serviceFeeBps"],
         true <- protocol_fee == div(gross * bps, 10_000),
         true <- net == gross - protocol_fee,
         {:ok, display_fee} <- display_fee(q, protocol_fee) do
      {:ok, Integer.to_string(display_fee)}
    end
  end

  # Curator charges caller referral fees only on trusted Peer Pay requests.
  defp no_referral_fee?(q) do
    Map.get(q, "takerReferralFeeAmount", "0") == "0" and
      Map.get(q, "takerReferralFeeBps", 0) === 0
  end

  # Manager fees are already reflected in the conversion rate. Only the protocol
  # fee reduces gross on these public requests; the display total includes both.
  defp display_fee(q, protocol_fee) do
    total = optional_amount(q, "totalFeeAmount")
    manager = optional_amount(q, "managerFeeAmount")
    rate = optional_amount(q["intent"], "managerFee")

    with true <- is_nil(rate) or rate <= @max_manager_fee,
         {:ok, manager_fee} <- manager_component(manager, rate, total, protocol_fee),
         expected = protocol_fee + manager_fee,
         true <- is_nil(total) or total == expected do
      {:ok, expected}
    end
  end

  defp manager_component(nil, 0, _, _), do: {:ok, 0}

  defp manager_component(nil, _, total, protocol_fee)
       when is_integer(total) and total >= protocol_fee,
       do: {:ok, total - protocol_fee}

  defp manager_component(manager, rate, _, _)
       when is_integer(manager) and (rate != 0 or manager == 0),
       do: {:ok, manager}

  defp manager_component(_, _, _, _), do: :error

  defp optional_amount(record, field) do
    case Map.fetch(record, field) do
      {:ok, amount} -> LiveReads.uint!(amount)
      :error -> nil
    end
  end

  defp quote_values(q, intent, fee) do
    amounts = [q["fiatAmount"], q["tokenAmount"], fee]

    if Enum.all?(amounts, &Ramp.atomic?/1) and q["tokenAmount"] != "0" and
         rem(String.to_integer(q["fiatAmount"]), 10_000) == 0 do
      {:ok,
       %{
         "pay" => %{
           "asset" => intent.fiat,
           "atomic" => to_string(div(String.to_integer(q["fiatAmount"]), 10_000))
         },
         "receive" => %{"asset" => intent.crypto, "atomic" => q["tokenAmount"]},
         "fees" => [
           %{
             "code" => "provider_fee",
             "money" => %{"asset" => intent.crypto, "atomic" => fee}
           }
         ]
       }}
    else
      :error
    end
  end

  defp offer_message(rail, values, terms, data, intent, now) do
    exact = intent.exact
    ref = digest(%{"intent" => Ramp.to_wire(intent), "rail" => rail})

    revision =
      digest(%{
        "values" => values,
        "signal_terms" => terms,
        "rail" => rail,
        "requirements" => ["peer_extension"],
        "orchestrator" => String.downcase(data["orchestratorAddress"])
      })

    Ramp.decode(%{
      "contract_version" => "ramp/1",
      "kind" => "offer",
      "provider_id" => "peer",
      "offer_id" => ref,
      "capability_revision" => revision,
      "direction" => intent.direction,
      "fiat" => intent.fiat,
      "crypto" => intent.crypto,
      "rail" => %{"id" => rail, "label" => rail},
      "bounds" => %{
        "measured_in" => exact["side"],
        "minimum" => exact["money"],
        "maximum" => exact["money"]
      },
      "interaction" => %{"presentation" => "popup", "requirement_codes" => ["peer_extension"]},
      "availability" => %{"state" => "available", "valid_until" => data["quoteExpiresAt"]},
      "disclosures" => @disclosures,
      "observed_at" => DateTime.to_iso8601(now)
    })
  end

  defp preview_message(offer, values, intent) do
    Ramp.decode(
      Map.merge(values, %{
        "contract_version" => "ramp/1",
        "kind" => "preview",
        "operation_id" => "op_" <> random_ref(),
        "quote_id" => "quote_" <> random_ref(),
        "offer_id" => offer.offer_id,
        "capability_revision" => offer.capability_revision,
        "request_digest" => "0x" <> digest(Ramp.to_wire(intent)),
        "leg_order" => ["peer"],
        "expires_at" => offer.availability["valid_until"],
        "disclosures" => @disclosures
      })
    )
  end

  # Deterministic Erlang encoding is local only; no digest preimage leaves here.
  defp digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp random_ref, do: :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
  defp address?(v), do: is_binary(v) and Regex.match?(~r/\A0x[0-9a-fA-F]{40}\z/, v)
end
