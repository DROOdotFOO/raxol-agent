defmodule Raxol.Payments.Ramp.Composition do
  @moduledoc """
  Non-atomic composition with separate trusted contexts and checkpoints.

  Hosts bind the plan and contexts to one authenticated wallet. `advance/4`
  operates one leg only; status never implicitly starts the following leg.
  Route parameters use the existing Xochi action schema. Peer parameters and
  context are never forwarded to Xochi. Stores must be durable and principal
  scoped, with shared locking on multi-node deployments.
  """
  alias Raxol.Payments.Actions.Payments.{ExecuteXochiIntent, PollXochiStatus}
  alias Raxol.Payments.Actions.SpendGate
  alias Raxol.Payments.{Assets, Checkpoint, Deployment, Failure, Ledger, Ramp, Ramps}
  alias Raxol.Payments.Ramp.{Coherence, Onramp}
  alias Raxol.Payments.Ramp.Peer.OnrampReads

  alias Raxol.Payments.Xochi.SettlementState

  @usdc "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
  @fields ~w(from_chain_id to_chain_id from_token to_token settlement recipient_address recipient_meta_address min_to_amount slippage_bps)a

  def create(id, plan, context) do
    lock(id, context, fn ->
      with true <- valid?(plan) and bound?(plan, context),
           :ok <-
             Checkpoint.put_new(context.checkpoint, key(id), %{
               plan: plan,
               peer: new_peer(plan, context),
               xochi: %{state: :ready, operation: nil, receipt: nil, attempt: 0}
             }) do
        status(id, context)
      else
        _ -> {:error, :invalid_plan_or_exists}
      end
    end)
  end

  @doc "Replace a failed, refunded, or proven undispatched Peer leg that requires a fresh quote."
  def retry_peer(id, operation, context) do
    lock(id, context, fn ->
      with {:ok, record} <- Checkpoint.fetch(context.checkpoint, key(id)),
           true <- replaceable_peer?(record, context),
           true <- operation != record.peer.operation,
           plan = %{record.plan | peer_operation: operation},
           true <- bound?(plan, context) and usable_replacement?(record, operation, context),
           updated =
             %{record | plan: plan, peer: new_peer(plan, context)}
             |> Map.update(:peer_history, [record.peer], &[record.peer | &1]),
           :ok <- Checkpoint.put(context.checkpoint, key(id), updated) do
        {:ok, view(updated)}
      else
        _ -> {:error, :reconcile_required}
      end
    end)
  end

  defp new_peer(plan, context) do
    peer = %{state: :ready, operation: plan.peer_operation, receipt: nil}

    if plan.direction == "onramp" and checkpointed?(:peer, context),
      do: Map.put(peer, :review, peer_review(context)),
      else: peer
  end

  defp peer_review(%{peer_context: %{preview: preview} = peer}) do
    {peer[:agent_id], peer[:user], OnrampReads.digest(preview)}
  end

  defp reviewed_peer?(%{peer: %{review: review}}, context), do: review == peer_review(context)
  defp reviewed_peer?(_, _), do: true

  defp replaceable_peer?(%{peer: %{state: :replacement_required}} = record, context) do
    checkpointed?(:peer, context) and record.peer[:checkpointed_child] == true and
      Onramp.status(record.peer.operation, peer_context(context)) in [
        {:error, :quote_expired},
        {:error, :fresh_quote_required}
      ]
  end

  defp replaceable_peer?(record, _context) do
    peer_state(record) in [:failed, :refunded] and record.peer.receipt.terminal == true
  end

  defp usable_replacement?(%{peer: %{state: :replacement_required}}, operation, context) do
    preview = context.peer_context.preview
    now = Map.get(context.peer_context, :now, &DateTime.utc_now/0).()

    with %{quote_id: quote, command: %{expected_revision: "0", idempotency_key: key}} <-
           context[:peer_approval],
         true <- quote == preview.quote_id and is_binary(key) and byte_size(key) in 1..128,
         expires when is_binary(expires) <- preview.expires_at,
         {:ok, expiry, 0} <- DateTime.from_iso8601(expires),
         :gt <- DateTime.compare(expiry, now),
         :ok <- OnrampReads.validate_preview(peer_context(context), operation, preview),
         :error <- Checkpoint.fetch(context.checkpoint, "peer_onramp:" <> operation),
         :error <- Checkpoint.fetch(context.checkpoint, "peer_maker:" <> operation) do
      true
    else
      _ -> false
    end
  end

  defp usable_replacement?(_, _, _), do: true

  def status(id, context) do
    with {:ok, record} <- Checkpoint.fetch(context.checkpoint, key(id)), do: {:ok, view(record)}
  end

  def advance(id, leg, action, context) when leg in [:peer, :xochi] do
    lock(id, context, fn -> advance_locked(id, leg, action, context) end)
  end

  defp advance_locked(id, leg, action, context) do
    with {:ok, record} <- Checkpoint.fetch(context.checkpoint, key(id)),
         true <- bound?(record.plan, context),
         :ok <- historical_admission(record, leg, action),
         true <- eligible?(record, leg),
         true <- reviewed_peer?(record, context),
         true <- action in [:approve, :resume, :status],
         true <- action_allowed?(record, leg, action, context) do
      record =
        if leg == :xochi and action == :approve,
          do: next_route_attempt(record),
          else: record

      run_leg(id, record, leg, action, context)
    else
      {:error, :delivery_verification_required} = error -> error
      _ -> {:error, :leg_not_ready}
    end
  end

  defp historical_admission(%{plan: %{direction: "offramp"}} = record, :peer, :approve) do
    if legacy_delivery_required?(record),
      do: {:error, :delivery_verification_required},
      else: :ok
  end

  defp historical_admission(_, _, _), do: :ok

  defp legacy_delivery_required?(record) do
    route = record.xochi

    route.state == :completed and record.peer.state == :ready and
      not Map.has_key?(route, :budget) and route[:checkpointed_child] != false and
      route[:delivery_verified] != true
  end

  defp action_allowed?(record, :xochi, :approve, _),
    do: record.xochi.state == :ready or retryable_route?(record.xochi)

  defp action_allowed?(record, leg, action, context) do
    case leg_state(record, leg) do
      :completed ->
        action == :status and bookkeeping?(record, leg, context)

      :ready ->
        action == :approve or inspect_onramp?(record, leg, action, context)

      state ->
        state not in [:refunded, :partial_success, :replacement_required] and action != :approve
    end
  end

  defp retryable_route?(%{receipt: %{delivery_unverified: true}}), do: false
  defp retryable_route?(%{state: :failed, operation: nil}), do: true

  defp retryable_route?(%{state: :failed, receipt: %{failure_code: code}}),
    do: code in [:refunded, :never_dispatched, :approval_required]

  defp retryable_route?(_), do: false

  defp bookkeeping?(record, :xochi, _),
    do:
      legacy_delivery_required?(record) or
        (Map.has_key?(record.xochi, :budget) and
           (Map.get(record.xochi, :accounting_pending, true) or
              (record.peer.state == :ready and record.xochi[:delivery_verified] != true)))

  defp bookkeeping?(record, :peer, context),
    do:
      record.plan.direction == "onramp" and checkpointed?(:peer, context) and
        record.peer[:checkpointed_child] == true

  defp run_leg(id, record, :xochi, :approve, context) do
    with :ok <- route_adapter_supported(record, context),
         {:ok, record} <- prepare_route_attempt(record, context) do
      approve_route(id, record, context)
    end
  end

  defp run_leg(id, %{xochi: %{state: :completed}} = record, :xochi, :status, context) do
    if legacy_delivery_required?(record),
      do: verify_legacy_delivery(id, record, context),
      else: reconcile_route(id, record, context)
  end

  defp run_leg(id, %{peer: %{state: :completed}} = record, :peer, :status, context) do
    safe(fn -> dispatch(id, record, :peer, :status, context) end)
    {:ok, view(record)}
  end

  defp run_leg(id, record, leg, action, context) do
    with :ok <- check_adapters(record, leg, context) do
      if action == :status and record[leg].state == :in_doubt and
           undispatched?(id, record, leg, context) do
        save_view(id, put_in(record[leg].state, :ready), context)
      else
        run_dispatched(id, record, leg, action, context)
      end
    end
  end

  defp reconcile_route(id, record, context) do
    with :ok <- route_adapter_supported(record, context) do
      result = safe(fn -> dispatch(id, record, :xochi, :status, context) end)
      updated = apply_result(record, :xochi, result)
      with :ok <- Checkpoint.put(context.checkpoint, key(id), updated), do: {:ok, view(updated)}
    end
  end

  defp verify_legacy_delivery(id, record, context) do
    route = record.xochi
    ref = route_key(id, route.attempt)
    scoped = Map.put(context.xochi_context, :checkpoint, context.checkpoint)

    with {:ok, facts} <-
           safe(fn -> PollXochiStatus.verify_legacy_delivery(scoped, route.operation, ref) end),
         true <- SettlementState.spendable_delivery?(facts, record.plan.route) do
      verified = route_receipt(route, route.operation, :completed, route.receipt || %{}, facts)
      save_view(id, put_in(record.xochi, verified), context)
    else
      _ -> {:error, :delivery_verification_required}
    end
  end

  defp approve_route(id, record, context) do
    if safe(fn -> confirm_route(record, context) end) == :approve do
      with {:ok, admitted} <- prepare_route_attempt(record, context) do
        run_dispatched(id, admitted, :xochi, :approve, context)
      end
    else
      receipt = %{failure_code: :approval_required}
      xochi = %{record.xochi | state: :failed, receipt: receipt}
      save_view(id, put_in(record.xochi, xochi), context)
    end
  end

  defp route_adapter_supported(record, context) do
    built_in = record.xochi[:budget] != nil or checkpointed?(:xochi, context)

    if built_in and Map.get(context, :poll_api, PollXochiStatus) != PollXochiStatus,
      do: {:error, :unsupported_route_adapters},
      else: :ok
  end

  defp prepare_route_attempt(record, context) do
    if checkpointed?(:xochi, context) do
      with {:ok, budget} <- route_budget(context.xochi_context) do
        {:ok, put_in(record.xochi[:budget], budget)}
      end
    else
      {:ok, update_in(record.xochi, &Map.delete(&1, :budget))}
    end
  end

  defp route_budget(%{ledger: ledger} = context) when not is_nil(ledger) do
    agent = Map.get(context, :agent_id, :unknown)
    with {:ok, identity} <- Ledger.peer_identity(ledger, agent), do: {:ok, {agent, identity}}
  end

  defp route_budget(context) do
    if Deployment.production?(),
      do: {:error, :ledger_history_unavailable},
      else: {:ok, budget(context)}
  end

  defp save_view(id, record, context) do
    with :ok <- Checkpoint.put(context.checkpoint, key(id), record), do: {:ok, view(record)}
  end

  defp check_adapters(record, :xochi, context), do: route_adapter_supported(record, context)
  defp check_adapters(_, _, _), do: :ok

  defp run_dispatched(id, record, leg, action, context) do
    record =
      if action == :approve or inspect_onramp?(record, leg, action, context),
        do: record_attempt(record, leg, context),
        else: record

    pending = put_in(record[leg].state, :in_doubt)

    with :ok <- Checkpoint.put(context.checkpoint, key(id), pending) do
      result = safe(fn -> dispatch(id, record, leg, action, context) end)
      updated = apply_result(record, leg, result)
      updated = execution_failure(id, updated, leg, action, result, context)
      with :ok <- Checkpoint.put(context.checkpoint, key(id), updated), do: {:ok, view(updated)}
    end
  end

  defp record_attempt(record, leg, context) do
    put_in(record[leg][:checkpointed_child], checkpointed?(leg, context))
  end

  defp budget(context) do
    identity = if context[:ledger], do: Ledger.identity(context.ledger), else: :no_ledger
    {Map.get(context, :agent_id, :unknown), identity}
  end

  defp clean_route_budget(id, record, context) do
    current = context.xochi_context

    case {record.xochi[:budget], safe(fn -> budget(current) end)} do
      {{agent, :no_ledger}, {agent, :no_ledger}} ->
        :ok

      {{agent, identity}, {agent, identity}} ->
        safe(fn ->
          SpendGate.release_peer_by_intent(
            Map.put(current, :ledger_identity, identity),
            route_key(id, record.xochi.attempt)
          )
        end)

      _ ->
        {:error, :ledger_history_unavailable}
    end
  end

  defp checkpointed?(:xochi, context),
    do: Map.get(context, :execute_api, ExecuteXochiIntent) == ExecuteXochiIntent

  defp checkpointed?(:peer, context),
    do:
      Map.get(context, :peer_api, Ramps) == Ramps and
        Map.get(context.peer_context, :ramp_provider, Raxol.Payments.Ramp.Peer) ==
          Raxol.Payments.Ramp.Peer

  defp inspect_onramp?(record, :peer, :status, context) do
    checkpointed?(:peer, context) and record.plan.direction == "onramp" and
      onramp_status_needed?(record, context)
  end

  defp inspect_onramp?(_, _, _, _), do: false

  defp onramp_status_needed?(record, context) do
    case Checkpoint.fetch(context.checkpoint, "peer_onramp:" <> record.peer.operation) do
      {:ok, %{phase: phase}} -> phase in [:pre_dispatch, :expired, :replacement_required]
      :error -> expired_peer_review?(record, context)
      _ -> false
    end
  end

  defp expired_peer_review?(%{peer: %{review: _}} = record, context) do
    now = Map.get(context.peer_context, :now, &DateTime.utc_now/0).()

    with true <- reviewed_peer?(record, context),
         expires when is_binary(expires) <- context.peer_context.preview.expires_at,
         {:ok, expiry, 0} <- DateTime.from_iso8601(expires) do
      DateTime.compare(expiry, now) != :gt
    else
      _ -> false
    end
  end

  defp expired_peer_review?(_, _), do: false

  defp undispatched?(id, record, :xochi, context) do
    record.xochi[:checkpointed_child] == true and is_nil(record.xochi.operation) and
      Checkpoint.fetch(context.checkpoint, route_key(id, record.xochi.attempt)) == :error and
      clean_route_budget(id, record, context) == :ok
  end

  defp undispatched?(_, record, :peer, context) do
    record.peer[:checkpointed_child] == true and
      not inspect_onramp?(record, :peer, :status, context) and
      peer_not_dispatched?(context.checkpoint, record.peer.operation)
  end

  defp peer_not_dispatched?(store, operation) do
    onramp = Checkpoint.fetch(store, "peer_onramp:" <> operation)
    maker = Checkpoint.fetch(store, "peer_maker:" <> operation)

    case {onramp, maker} do
      {:error, :error} -> true
      {{:ok, %{phase: :pre_dispatch}}, :error} -> true
      {:error, {:ok, %{initializing: true}}} -> true
      _ -> false
    end
  end

  defp dispatch(_, record, :peer, action, context) do
    api = Map.get(context, :peer_api, Ramps)
    peer = peer_context(context)

    case action do
      :approve -> api.run(record.peer.operation, context.peer_approval, peer)
      :resume -> api.resume(record.peer.operation, peer)
      :status -> api.status(record.peer.operation, peer)
    end
  end

  defp dispatch(id, record, :xochi, action, context) do
    clean =
      context.xochi_context
      |> Map.take([
        :wallet,
        :xochi_config,
        :policy,
        :ledger,
        :agent_id,
        :on_confirm,
        :clock,
        :price_fn
      ])
      |> Map.merge(%{
        checkpoint: context.checkpoint,
        require_checkpoint: true,
        require_policy: true,
        idempotency_key: route_key(id, record.xochi.attempt)
      })

    clean = put_route_budget(clean, record.xochi[:budget], id)

    if action == :approve,
      do: execute_route(record, clean, context),
      else: poll_route(record, clean, context)
  end

  defp put_route_budget(clean, {_, identity}, id) do
    Map.merge(clean, %{
      composition_attempt_ref: clean.idempotency_key,
      composition_id: id,
      composition_budget_id: identity,
      ledger_identity: identity
    })
  end

  defp put_route_budget(clean, _, _), do: clean

  defp peer_context(context), do: Map.put(context.peer_context, :checkpoint, context.checkpoint)

  defp execute_route(record, clean, context) do
    clean = Map.put(clean, :on_confirm, fn _, _ -> :approve end)
    api = Map.get(context, :execute_api, ExecuteXochiIntent)

    params =
      Map.take(record.plan.route, @fields)
      |> Map.put(:amount, Decimal.to_string(route_amount(record), :normal))

    clean =
      if api == ExecuteXochiIntent,
        do: Map.put(clean, :retain_dispatch_checkpoint, true),
        else: clean

    api.run(params, clean)
  end

  defp confirm_route(record, context),
    do: context.xochi_context.on_confirm.(route_amount(record), "xochi")

  defp route_amount(record),
    do: Decimal.new(1, String.to_integer(record.plan.atomic), -record.plan.decimals)

  defp poll_route(record, clean, context) do
    operation = record.xochi.operation || recover_reference(clean)

    if operation do
      api = Map.get(context, :poll_api, PollXochiStatus)

      case api.run(%{intent_id: operation, timeout_ms: 0}, clean) do
        {:error, %Failure{detail: {:never_dispatched, ^operation}}}
        when is_map_key(clean, :composition_attempt_ref) ->
          {:terminal_failure, operation, :never_dispatched}

        {:error, %Failure{detail: {:composition_terminal, status, delivery}}}
        when is_map_key(clean, :composition_attempt_ref) ->
          {:terminal_failure, operation, status, delivery}

        {:error, %Failure{detail: {:composition_terminal, status}}}
        when is_map_key(clean, :composition_attempt_ref) ->
          {:terminal_failure, operation, status}

        {:error, %Failure{reason: reason}} when reason in [:refunded, :expired] ->
          {:terminal_failure, operation, reason}

        other ->
          other
      end
    else
      {:error, :reconciliation_required}
    end
  end

  defp apply_result(
         %{peer: %{checkpointed_child: true}} = record,
         :peer,
         {:error, reason}
       )
       when reason in [:quote_expired, :fresh_quote_required],
       do: put_in(record.peer.state, :replacement_required)

  defp apply_result(record, :peer, {:requires_user, action, snapshot}) do
    updated = apply_result(record, :peer, {:ok, snapshot})
    put_in(updated.peer, Map.put(updated.peer, :action, Map.take(action, [:action_ref, :code])))
  end

  defp apply_result(record, :peer, {:ok, snapshot}) do
    %{
      record
      | peer: %{
          Map.delete(record.peer, :action)
          | state: classify_peer(snapshot, record.plan.direction),
            receipt: snapshot
        }
    }
  end

  defp apply_result(record, :xochi, {:ok, %{intent_id: operation} = receipt}) do
    observed = observed_delivery(record, receipt)
    delivered = record.xochi.state == :completed or spendable_delivery?(record, observed)
    finished = receipt[:terminal] == true and Map.has_key?(record.xochi, :budget)
    state = route_state(delivered, finished, receipt[:reconciling])

    facts =
      Map.take(receipt, [
        :intent_id,
        :status,
        :settlement_confirmed,
        :settlement_chain_id,
        :settlement_type,
        :terminal
      ])

    delivery = established_delivery(record, observed)
    xochi = route_receipt(record.xochi, operation, state, facts, delivery)
    put_in(record.xochi, put_accounting(xochi, delivered and not finished))
  end

  defp apply_result(record, :xochi, {:terminal_failure, operation, reason}),
    do: apply_result(record, :xochi, {:terminal_failure, operation, reason, %{}})

  defp apply_result(record, :xochi, {:terminal_failure, operation, reason, observed}) do
    delivered = record.xochi.state == :completed or spendable_delivery?(record, observed)
    state = if delivered, do: :completed, else: :failed
    receipt = %{intent_id: operation, failure_code: reason}

    receipt =
      if observed == :unverified_delivery,
        do: Map.put(receipt, :delivery_unverified, true),
        else: receipt

    delivery = established_delivery(record, observed)
    xochi = route_receipt(record.xochi, operation, state, receipt, delivery)
    put_in(record.xochi, put_accounting(xochi, false))
  end

  defp apply_result(%{xochi: %{state: :completed}} = record, :xochi, _), do: record

  defp apply_result(%{xochi: %{state: :failed, operation: operation}} = record, :xochi, _)
       when is_binary(operation),
       do: record

  defp apply_result(record, leg, _), do: put_in(record[leg].state, :in_doubt)

  defp observed_delivery(%{xochi: %{budget: _}}, receipt), do: receipt[:delivery] || %{}
  defp observed_delivery(_, receipt), do: receipt

  defp established_delivery(%{xochi: %{delivery_verified: true, delivery: delivery}}, _),
    do: delivery

  defp established_delivery(record, observed), do: delivery_facts(record, observed)

  defp delivery_facts(record, receipt) do
    if Map.has_key?(record.xochi, :budget) and spendable_delivery?(record, receipt) do
      receipt |> Map.put_new(:legs_withheld, false) |> SettlementState.delivery_facts()
    end
  end

  defp route_receipt(xochi, operation, state, receipt, nil),
    do: %{xochi | operation: operation, state: state, receipt: receipt}

  defp route_receipt(xochi, operation, state, receipt, delivery) do
    updated = route_receipt(xochi, operation, state, Map.merge(receipt, delivery), nil)
    Map.merge(updated, %{delivery: delivery, delivery_verified: true})
  end

  defp spendable_delivery?(%{xochi: %{budget: _}, plan: %{route: route}}, receipt),
    do: SettlementState.spendable_delivery?(receipt, route)

  defp spendable_delivery?(record, receipt) do
    confirmed = receipt[:settlement_confirmed] == true and receipt[:legs_withheld] != true

    confirmed and
      (record.plan.direction == "onramp" or
         (receipt[:settlement_type] == "public" and receipt[:settlement_chain_id] == 8453))
  end

  defp route_state(true, _, _), do: :completed
  defp route_state(_, true, _), do: :failed
  defp route_state(_, _, true), do: :in_doubt
  defp route_state(_, _, _), do: :pending

  defp put_accounting(xochi, pending) do
    if Map.has_key?(xochi, :budget),
      do: Map.put(xochi, :accounting_pending, pending),
      else: xochi
  end

  defp classify_peer(%{terminal: true, peer: %{"state" => "refunded"}}, _), do: :refunded

  defp classify_peer(%{terminal: true, peer: %{"partial_result" => split}}, _) when is_map(split),
    do: :partial_success

  defp classify_peer(%{peer: %{"state" => "completed"}}, "offramp"), do: :completed

  defp classify_peer(%{peer: %{"state" => "completed", "payout_state" => "released"}}, _),
    do: :completed

  defp classify_peer(%{peer: %{"state" => "failed"}}, _), do: :failed
  defp classify_peer(%{peer: %{"state" => "in_doubt"}}, _), do: :in_doubt
  defp classify_peer(_, _), do: :pending

  defp eligible?(%{plan: %{direction: "onramp"}}, :peer), do: true
  defp eligible?(%{plan: %{direction: "offramp"}}, :xochi), do: true

  defp eligible?(record, :peer) do
    route = record.xochi
    custom = route[:checkpointed_child] == false and not Map.has_key?(route, :budget)

    route.state == :completed and
      (custom or record.peer.state != :ready or route[:delivery_verified] == true)
  end

  defp eligible?(record, :xochi), do: record.peer.state == :completed

  defp valid?(plan) do
    Enum.sort(Map.keys(plan)) ==
      Enum.sort([
        :direction,
        :peer_operation,
        :route,
        :atomic,
        :decimals,
        :recipient,
        :peer_atomic
      ]) and
      Assets.fetch_decimals(plan.route.from_chain_id, plan.route.from_token) ==
        {:ok, plan.decimals} and
      plan.direction in ["onramp", "offramp"] and is_binary(plan.peer_operation) and
      is_integer(plan.decimals) and plan.decimals in 0..36 and positive?(plan.atomic) and
      Enum.all?(Map.keys(plan.route), &(&1 in @fields)) and boundary?(plan)
  rescue
    _ -> false
  end

  defp boundary?(%{direction: "offramp"} = plan),
    do:
      plan.route[:to_chain_id] == 8453 and plan.route[:to_token] == @usdc and
        plan.route[:settlement] == "public" and plan.route[:recipient_address] == plan.recipient and
        positive?(plan.route[:min_to_amount]) and positive?(plan.peer_atomic) and
        String.to_integer(plan.route.min_to_amount) >= String.to_integer(plan.peer_atomic)

  defp boundary?(plan),
    do:
      plan.route[:from_chain_id] == 8453 and plan.route[:from_token] == @usdc and
        plan.decimals == 6

  defp positive?(value), do: is_binary(value) and Regex.match?(~r/\A[1-9][0-9]*\z/, value)

  defp peer_state(%{peer: %{receipt: %{terminal: true, peer: %{"state" => "refunded"}}}}),
    do: :refunded

  defp peer_state(record), do: record.peer.state

  defp leg_state(record, :peer), do: peer_state(record)
  defp leg_state(record, :xochi), do: record.xochi.state

  defp view(record) do
    peer = %{public_leg(record.peer) | state: peer_state(record)}
    states = [peer.state, record.xochi.state]
    failures = [:failed, :refunded, :replacement_required]

    state =
      cond do
        Enum.all?(states, &(&1 == :completed)) ->
          :completed

        :partial_success in states or
            (:completed in states and
               Enum.any?(states, &(&1 in [:in_doubt | failures]))) ->
          :partial_success

        Enum.any?(states, &(&1 in failures)) ->
          :failed

        :in_doubt in states ->
          :in_doubt

        true ->
          :pending
      end

    %{
      peer: peer,
      xochi: public_leg(record.xochi),
      state: state,
      peer_history: history(record, :peer_history),
      xochi_history: history(record, :xochi_history)
    }
  end

  defp history(record, key),
    do: Enum.map(Map.get(record, key, []), &public_leg/1)

  defp public_leg(leg),
    do: Map.drop(leg, [:checkpointed_child, :budget, :review, :delivery_verified])

  defp bound?(plan, context) do
    preview = context.peer_context.preview
    intent = context.peer_context.intent
    money = if plan.direction == "offramp", do: preview.pay, else: preview.receive
    wallet = context.xochi_context.wallet

    match?(%Ramp.Preview{}, preview) and match?(%Ramp.Intent{}, intent) and
      preview.operation_id == plan.peer_operation and intent.direction == plan.direction and
      intent.recipient == plan.recipient and
      String.downcase(wallet.address()) == String.downcase(plan.recipient) and
      settlement_bound?(plan, money)
  rescue
    _ -> false
  end

  defp settlement_bound?(plan, money) do
    money["atomic"] == plan.peer_atomic and
      money["asset"]["chain_id"] == "eip155:8453" and money["asset"]["decimals"] == 6 and
      Coherence.address(money["asset"]) == @usdc and
      (plan.direction == "offramp" or
         String.to_integer(plan.atomic) <= String.to_integer(plan.peer_atomic))
  end

  defp recover_reference(clean) do
    case Checkpoint.fetch(clean.checkpoint, clean.idempotency_key) do
      {:ok, %{intent_id: operation}} -> operation
      _ -> nil
    end
  end

  defp execution_failure(
         id,
         record,
         :xochi,
         :approve,
         {:error, %Failure{reason: reason}},
         context
       ) do
    # The existing execute action writes before submission and clears only
    # proven local/clean rejection failures. An absent record proves retry safe.
    if Checkpoint.fetch(context.checkpoint, route_key(id, record.xochi.attempt)) == :error and
         route_failure_cleared?(id, record, context) do
      %{record | xochi: %{record.xochi | state: :failed, receipt: %{failure_code: reason}}}
    else
      record
    end
  end

  defp execution_failure(_, record, :xochi, :approve, {:error, :approval_required}, _),
    do: put_in(record.xochi.state, :failed)

  defp execution_failure(_, record, :peer, :status, {:error, :approval_required}, context) do
    if inspect_onramp?(record, :peer, :status, context),
      do: put_in(record.peer.state, :ready),
      else: record
  end

  defp execution_failure(_, record, :peer, :approve, {:error, reason}, context)
       when reason in [
              :invalid_request,
              :approval_required,
              :setup_required,
              :capability_changed,
              :session_conflict,
              :ledger_history_unavailable
            ] do
    if peer_not_dispatched?(context.checkpoint, record.peer.operation) and
         not inspect_onramp?(record, :peer, :status, context),
       do: put_in(record.peer.state, :ready),
       else: record
  end

  defp execution_failure(_, record, _, _, _, _), do: record

  defp route_failure_cleared?(id, %{xochi: %{checkpointed_child: true}} = record, context),
    do: clean_route_budget(id, record, context) == :ok

  defp route_failure_cleared?(_, _, _), do: true

  defp next_route_attempt(record) do
    updated = %{
      record
      | xochi:
          Map.drop(%{record.xochi | attempt: record.xochi.attempt + 1, operation: nil}, [
            :budget,
            :delivered,
            :accounting_pending,
            :delivery,
            :delivery_verified
          ])
    }

    if record.xochi.attempt > 0,
      do: Map.update(updated, :xochi_history, [record.xochi], &[record.xochi | &1]),
      else: updated
  end

  defp route_key(id, attempt), do: Checkpoint.derive_key(["ramp-route", id, attempt])

  defp key(id), do: "ramp_composition:" <> id

  defp safe(fun) do
    fun.()
  rescue
    _ -> {:error, :in_doubt}
  catch
    _, _ -> {:error, :in_doubt}
  end

  defp lock(id, %{checkpoint: {_, _}} = context, fun),
    do: :global.trans({{__MODULE__, context.checkpoint, id}, self()}, fun)

  defp lock(_, _, _), do: {:error, :checkpoint_required}
end
