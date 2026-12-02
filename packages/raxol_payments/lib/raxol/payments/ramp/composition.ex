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
  alias Raxol.Payments.{Assets, Checkpoint, Failure, Ledger, Ramp, Ramps}
  alias Raxol.Payments.Actions.SpendGate
  alias Raxol.Payments.Ramp.{Coherence, Onramp}

  @usdc "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
  @fields ~w(from_chain_id to_chain_id from_token to_token settlement recipient_address recipient_meta_address min_to_amount slippage_bps)a

  def create(id, plan, context) do
    lock(id, context, fn ->
      with true <- valid?(plan) and bound?(plan, context),
           :ok <-
             Checkpoint.put_new(context.checkpoint, key(id), %{
               plan: plan,
               peer: %{state: :ready, operation: plan.peer_operation, receipt: nil},
               xochi: %{state: :ready, operation: nil, receipt: nil, attempt: 0}
             }) do
        status(id, context)
      else
        _ -> {:error, :invalid_plan_or_exists}
      end
    end)
  end

  @doc "Replace a failed, refunded, or proven undispatched expired Peer leg."
  def retry_peer(id, operation, context) do
    lock(id, context, fn ->
      with {:ok, record} <- Checkpoint.fetch(context.checkpoint, key(id)),
           true <- replaceable_peer?(record, context),
           true <- operation != record.peer.operation,
           plan = %{record.plan | peer_operation: operation},
           true <- bound?(plan, context) and usable_replacement?(record, operation, context),
           updated =
             %{record | plan: plan, peer: %{state: :ready, operation: operation, receipt: nil}}
             |> Map.update(:peer_history, [record.peer], &[record.peer | &1]),
           :ok <- Checkpoint.put(context.checkpoint, key(id), updated) do
        {:ok, view(updated)}
      else
        _ -> {:error, :reconcile_required}
      end
    end)
  end

  defp replaceable_peer?(%{peer: %{state: :replacement_required}} = record, context) do
    checkpointed?(:peer, context) and record.peer[:checkpointed_child] == true and
      Onramp.status(record.peer.operation, peer_context(context)) == {:error, :quote_expired}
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
         {:ok, expiry, 0} <- DateTime.from_iso8601(preview.expires_at),
         :gt <- DateTime.compare(expiry, now),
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
         true <- eligible?(record, leg) and bound?(record.plan, context),
         true <- action in [:approve, :resume, :status],
         true <-
           leg_state(record, leg) not in [
             :completed,
             :refunded,
             :partial_success,
             :replacement_required
           ],
         true <-
           action == :approve or record[leg].state != :ready or
             inspect_onramp?(record, leg, action, context),
         true <-
           action != :approve or record[leg].state == :ready or
             (leg == :xochi and record.xochi.state == :failed) do
      record =
        if leg == :xochi and action == :approve,
          do: next_route_attempt(record),
          else: record

      run_leg(id, record, leg, action, context)
    else
      _ -> {:error, :leg_not_ready}
    end
  end

  defp run_leg(id, record, :xochi, :approve, context) do
    # Until consent returns, the existing parent state is sufficient proof that
    # the child was never called. Keep the attempt until dispatch is possible.
    if safe(fn -> confirm_route(record, context) end) == :approve do
      run_dispatched(id, record, :xochi, :approve, context)
    else
      updated = put_in(record.xochi.state, :failed)
      with :ok <- Checkpoint.put(context.checkpoint, key(id), updated), do: {:ok, view(updated)}
    end
  end

  defp run_leg(id, record, leg, action, context) do
    if action == :status and record[leg].state == :in_doubt and
         undispatched?(id, record, leg, context) do
      updated = put_in(record[leg].state, :ready)
      with :ok <- Checkpoint.put(context.checkpoint, key(id), updated), do: {:ok, view(updated)}
    else
      run_dispatched(id, record, leg, action, context)
    end
  end

  defp run_dispatched(id, record, leg, action, context) do
    record = if action == :approve, do: record_attempt(record, leg, context), else: record

    pending = put_in(record[leg].state, :in_doubt)

    with :ok <- Checkpoint.put(context.checkpoint, key(id), pending) do
      result = safe(fn -> dispatch(id, record, leg, action, context) end)
      updated = apply_result(record, leg, result)
      updated = execution_failure(id, updated, leg, action, result, context)
      with :ok <- Checkpoint.put(context.checkpoint, key(id), updated), do: {:ok, view(updated)}
    end
  end

  defp record_attempt(record, leg, context) do
    checkpointed = checkpointed?(leg, context)
    child = Map.put(record[leg], :checkpointed_child, checkpointed)

    child =
      if leg == :xochi and checkpointed,
        do: Map.put(child, :budget, budget(context.xochi_context)),
        else: Map.delete(child, :budget)

    Map.put(record, leg, child)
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
    checkpointed?(:peer, context) and record.peer[:checkpointed_child] == true and
      match?(
        {:ok, %{phase: phase}} when phase in [:pre_dispatch, :expired],
        Checkpoint.fetch(context.checkpoint, "peer_onramp:" <> record.peer.operation)
      )
  end

  defp inspect_onramp?(_, _, _, _), do: false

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

    clean = put_route_budget(clean, record.xochi[:budget])

    if action == :approve,
      do: execute_route(record, clean, context),
      else: poll_route(record, clean, context)
  end

  defp put_route_budget(clean, {_, identity}) do
    Map.merge(clean, %{
      composition_attempt_ref: clean.idempotency_key,
      composition_budget_id: identity,
      ledger_identity: identity
    })
  end

  defp put_route_budget(clean, _), do: clean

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
      api =
        if clean[:composition_attempt_ref],
          do: PollXochiStatus,
          else: Map.get(context, :poll_api, PollXochiStatus)

      case api.run(%{intent_id: operation, timeout_ms: 0}, clean) do
        {:error, %Failure{detail: {:never_dispatched, ^operation}}}
        when is_map_key(clean, :composition_attempt_ref) ->
          {:terminal_failure, operation, :never_dispatched}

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
         {:error, :quote_expired}
       ),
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
    confirmed = receipt[:settlement_confirmed] == true and receipt[:legs_withheld] != true

    spendable =
      record.plan.direction == "onramp" or
        (receipt[:settlement_type] == "public" and receipt[:settlement_chain_id] == 8453)

    completed = confirmed and spendable

    state =
      cond do
        completed -> :completed
        receipt[:reconciling] == true -> :in_doubt
        true -> :pending
      end

    %{
      record
      | xochi: %{
          record.xochi
          | operation: operation,
            state: state,
            receipt:
              Map.take(receipt, [
                :intent_id,
                :status,
                :settlement_confirmed,
                :settlement_chain_id,
                :settlement_type
              ])
        }
    }
  end

  defp apply_result(record, :xochi, {:terminal_failure, operation, reason}),
    do: %{
      record
      | xochi: %{
          record.xochi
          | state: :failed,
            operation: operation,
            receipt: %{intent_id: operation, failure_code: reason}
        }
    }

  defp apply_result(record, leg, _), do: put_in(record[leg].state, :in_doubt)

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
  defp eligible?(record, :peer), do: record.xochi.state == :completed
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
    peer = %{Map.delete(record.peer, :checkpointed_child) | state: peer_state(record)}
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

  defp public_leg(leg), do: Map.drop(leg, [:checkpointed_child, :budget])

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
              :session_conflict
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
      | xochi: %{record.xochi | attempt: record.xochi.attempt + 1, operation: nil}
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
