defmodule Raxol.Payments.Ramp.Onramp do
  @moduledoc """
  Approval-gated coordinator for the trusted Xochi widget.

  The widget owns all Peer interaction and wallet signatures. The injected
  `:widget` function accepts only an operation, revision and bounded stage and
  returns `:ready`, `:held`, `:released`, `:pending` or `:setup_required`.
  It must authenticate the user and bind the operation to the approved preview.
  `:interaction_ready` must attest the desktop extension or Peer app is ready.
  No provider payload is accepted here. First dispatch requires a validated
  preview saved by the built-in Peer adapter. Use the same durable checkpoint
  store for preview, approval and recovery, scoped to the authenticated
  principal. Public action references identify operations without granting access.

  Every stage is checkpointed before dispatch. An interrupted dispatch is never
  retried; recovery belongs to status reconciliation. Local commands are
  serialized; multi-node stores must provide the same shared lock semantics.
  """
  alias Raxol.Payments.Actions.SpendGate
  alias Raxol.Payments.{Checkpoint, Deployment, Ledger, Ramp, SpendingPolicy}
  alias Raxol.Payments.Ramp.{Coherence, Recovery}
  alias Raxol.Payments.Ramp.Peer.OnrampReads

  @stages [:intent_signaling, :external_interaction, :proof_finalization, :onchain_submission]

  def approve(operation, quote, command, context) do
    locked(operation, context, fn -> start(operation, quote, command, context) end)
  end

  def resume(operation, action_ref, command, context) do
    locked(operation, context, fn ->
      with {:ok, record} <- Checkpoint.fetch(context.checkpoint, key(operation)),
           true <- owned?(record, context) do
        resume_record(record, action_ref, command, context)
      else
        _ -> {:error, :operation_not_found}
      end
    end)
  end

  def status(operation, context) do
    locked(operation, context, fn ->
      case Checkpoint.fetch(context.checkpoint, key(operation)) do
        {:ok, %{phase: :pre_dispatch} = record} -> pre_dispatch_status(record, context)
        {:ok, record} -> status_record(record, context)
        :error -> expire_unstarted(operation, context)
      end
    end)
  end

  defp expire_unstarted(operation, context) do
    with %Ramp.Preview{quote_id: quote} <- context[:preview],
         {:ok, preview} <- reviewed_preview(operation, quote, context),
         {:ok, principal} <- principal(context),
         false <- unexpired?(preview, context) do
      close_unstarted(preview, principal, :expired, context)
    else
      _ -> {:error, :operation_not_found}
    end
  end

  defp close_unstarted(preview, principal, phase, context) do
    operation = preview.operation_id

    with :ok <- Recovery.reserve(context, operation, "onramp"),
         :ok <-
           Checkpoint.put_new(context.checkpoint, key(operation), %{
             phase: phase,
             principal: principal
           }) do
      closed_result(phase)
    end
  end

  defp closed_result(:expired), do: {:error, :quote_expired}
  defp closed_result(:replacement_required), do: {:error, :fresh_quote_required}

  defp status_record(%{phase: phase} = record, context)
       when phase in [:expired, :replacement_required] do
    if owned?(record, context), do: closed_result(phase), else: {:error, :operation_not_found}
  end

  defp status_record(record, context) do
    cond do
      not owned?(record, context) -> {:error, :operation_not_found}
      record.snapshot.terminal -> completed_result(record, context)
      true -> reconcile(record, context)
    end
  end

  defp resume_record(%{phase: phase}, _, _, _) when phase in [:expired, :replacement_required],
    do: closed_result(phase)

  defp resume_record(%{phase: :pre_dispatch}, _, _, _), do: {:error, :approval_required}

  defp resume_record(record, ref, command, context) do
    if ref == record.action_ref and valid_command?(command) do
      resume_current(record, ref, command, context)
    else
      Recovery.conflict(record)
    end
  end

  defp resume_current(record, ref, command, context) do
    cond do
      command[:expected_revision] != record.snapshot.revision ->
        Recovery.conflict(record)

      record.dispatched or record.snapshot.terminal ->
        result(record)

      record[:signal_verified] != true ->
        uncertain(record, context)

      true ->
        claim_resume(record, ref, command, context)
    end
  end

  defp claim_resume(record, ref, command, context) do
    if funded?(record, context) do
      case Recovery.claim(context, record.snapshot.operation_id, {:resume, ref}, command) do
        :new -> advance(record, context)
        :replayed -> result(record)
        :conflict -> Recovery.conflict(record)
      end
    else
      {:error, :ledger_history_unavailable}
    end
  end

  defp reconcile(record, context) do
    reader = Map.get(context, :onramp_reader, {OnrampReads, context})
    {module, handle} = reader
    # Status never invokes the widget, signs, or replays a submitted stage.
    case module.reconcile(handle, record.snapshot.operation_id) do
      {:ok, :completed} ->
        reconciled(record, "completed", "released", context)

      {:ok, :held} ->
        reconciled(record, "processing", "held", context)

      {:ok, :processing} ->
        reconciled(record, "processing", nil, context)

      {:ok, :signaled} when record.stage == 0 ->
        updated = %{
          record
          | stage: 1,
            dispatched: false,
            snapshot:
              snapshot(
                record.snapshot.operation_id,
                next_revision(record),
                "action_required",
                context
              )
        }

        verified = Map.put(updated, :signal_verified, true)
        with :ok <- save(verified, context), do: result(verified)

      _ ->
        uncertain(record, context)
    end
  rescue
    _ -> uncertain(record, context)
  catch
    _, _ -> uncertain(record, context)
  end

  defp reconciled(record, state, payout, context) do
    snap = snapshot(record.snapshot.operation_id, next_revision(record), state, context)
    snap = if payout, do: %{snap | peer: Map.put(snap.peer, "payout_state", payout)}, else: snap
    updated = %{record | dispatched: true, snapshot: snap}
    with :ok <- save(updated, context), do: status_result(updated, context)
  end

  defp status_result(%{snapshot: %{terminal: true}} = record, context),
    do: completed_result(record, context)

  defp status_result(record, _), do: result(record)

  defp completed_result(record, context) do
    # The durable terminal snapshot remains truthful even if the ledger is
    # temporarily unavailable. The next status call can retire the index.
    if budget_matches?(record, context),
      do: SpendGate.forget_peer_by_intent(budget_context(record, context), record.action_ref)

    result(record)
  rescue
    _ -> result(record)
  catch
    _, _ -> result(record)
  end

  defp uncertain(%{dispatched: false, signal_verified: true} = record, _context),
    do: result(record)

  defp uncertain(record, context), do: reconciled(record, "in_doubt", nil, context)

  defp locked(operation, %{checkpoint: {_, _}} = context, fun) do
    :global.trans({{__MODULE__, context.checkpoint, operation}, self()}, fun)
  rescue
    _ -> {:error, :coordination_unavailable}
  catch
    _, _ -> {:error, :coordination_unavailable}
  end

  defp locked(_, _, _), do: {:error, :checkpoint_required}

  defp start(operation, quote, command, context) do
    case Checkpoint.fetch(context.checkpoint, key(operation)) do
      {:ok, record} -> replay(record, quote, command, context)
      :error -> begin(operation, quote, command, context)
    end
  end

  defp replay(record, quote, command, context) do
    if owned?(record, context),
      do: replay_owned(record, quote, command, context),
      else: {:error, :operation_not_found}
  end

  defp replay_owned(%{phase: phase}, _, _, _) when phase in [:expired, :replacement_required],
    do: closed_result(phase)

  defp replay_owned(record, quote, command, context) do
    cond do
      record.quote_id != quote or record.command != command ->
        Recovery.conflict(record)

      record[:phase] == :pre_dispatch ->
        retry_initial(record, context)

      record.dispatched or record.snapshot.terminal or record[:signal_verified] == true ->
        result(record)

      true ->
        uncertain(record, context)
    end
  end

  defp begin(operation, quote, command, context) do
    with {:ok, preview} <- reviewed_preview(operation, quote, context),
         true <- command[:expected_revision] == "0" and valid_command?(command),
         {:ok, principal} <- principal(context),
         :ok <- current_review(preview, principal, context),
         :ok <- executable_review(preview, principal, context),
         {:ok, identity} <- Ledger.peer_identity(context.ledger, context.agent_id),
         :ok <- Recovery.reserve(context, operation, "onramp"),
         claim when claim in [:new, :replayed] <-
           Recovery.claim(context, operation, {:approve, quote}, command),
         :approve <- confirm(preview, context),
         :ok <- current_review(preview, principal, context),
         {:ok, ^identity} <- Ledger.peer_identity(context.ledger, context.agent_id) do
      start_approved(operation, quote, command, preview, principal, identity, context)
    else
      :conflict -> {:error, :session_conflict}
      {:error, reason} = error when reason in [:quote_expired, :fresh_quote_required] -> error
      _ -> {:error, :approval_required}
    end
  end

  defp current_review(preview, principal, context) do
    if unexpired?(preview, context),
      do: :ok,
      else: close_unstarted(preview, principal, :expired, context)
  end

  defp executable_review(preview, principal, context) do
    case OnrampReads.validate_preview(context, preview.operation_id, preview) do
      {:error, :fresh_quote_required} ->
        close_unstarted(preview, principal, :replacement_required, context)

      result ->
        result
    end
  end

  defp start_approved(operation, quote, command, preview, principal, identity, context) do
    record = %{
      quote_id: quote,
      command: command,
      principal: principal,
      budget_id: identity,
      preview_digest: OnrampReads.digest(preview),
      quote_expires_at: preview.expires_at,
      phase: :pre_dispatch,
      validated_consent: true,
      action_ref: "action_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
      stage: 0,
      dispatched: false,
      snapshot: snapshot(operation, "1", "in_doubt", context)
    }

    with :ok <- Checkpoint.put_new(context.checkpoint, key(operation), record) do
      reserve_dispatch(record, preview, context)
    end
  end

  defp retry_initial(record, context) do
    operation = record.snapshot.operation_id

    with true <- validated_consent?(record, context),
         {:ok, _} <- principal(context),
         {:ok, preview} <- valid_preview(operation, record.quote_id, context),
         true <- OnrampReads.digest(preview) == record.preview_digest do
      reserve_dispatch(record, preview, context)
    else
      _ -> pre_dispatch_status(record, context)
    end
  end

  defp pre_dispatch_status(record, context) do
    with true <- owned?(record, context),
         :ok <- release_pre_dispatch(record, context) do
      cond do
        expired?(record, context) ->
          close_pre_dispatch(record, :expired, context)

        validated_consent?(record, context) ->
          {:error, :approval_required}

        true ->
          close_pre_dispatch(record, :replacement_required, context)
      end
    else
      false -> {:error, :operation_not_found}
      error -> error
    end
  end

  defp validated_consent?(record, context) do
    record[:validated_consent] == true and
      OnrampReads.validate_binding(context, record.snapshot.operation_id, record.preview_digest) ==
        :ok
  end

  defp expired?(%{quote_expires_at: expiry}, context),
    do: not unexpired?(%{expires_at: expiry}, context)

  # Older pre-dispatch records only stored the digest. The original, matching
  # preview can still supply an authoritative expiry for those records.
  defp expired?(record, %{preview: %Ramp.Preview{} = preview} = context) do
    OnrampReads.digest(preview) == record.preview_digest and not unexpired?(preview, context)
  end

  defp expired?(_, _), do: false

  defp close_pre_dispatch(record, phase, context) do
    with :ok <- save(%{record | phase: phase}, context), do: closed_result(phase)
  end

  defp release_pre_dispatch(record, context) do
    if budget_matches?(record, context),
      do: SpendGate.release_peer_by_intent(budget_context(record, context), record.action_ref),
      else: {:error, :ledger_history_unavailable}
  end

  defp budget_context(record, context), do: Map.put(context, :ledger_identity, record[:budget_id])

  defp budget_matches?(%{budget_id: id}, %{ledger: ledger}) when not is_nil(ledger),
    do: Ledger.identity(ledger) == id

  defp budget_matches?(record, _), do: not Map.has_key?(record, :budget_id)

  defp funded?(record, context) do
    not Deployment.production?() or
      (budget_matches?(record, context) and
         Ledger.peer_reserved?(context.ledger, context.agent_id, record.action_ref))
  end

  defp reserve_dispatch(record, preview, context) do
    operation = record.snapshot.operation_id
    # The durable phase proves no widget call can have started. Clear any debit
    # left by an interrupted attempt before enforcing the current policy.
    with :ok <- release_pre_dispatch(record, context),
         :ok <- OnrampReads.reserve(context, operation, preview),
         :ok <- authorize(preview, record.action_ref, budget_context(record, context)),
         true <- unexpired?(preview, context) do
      pending = %{record | dispatched: true, phase: :dispatched}

      # A failed write can be ambiguous. Leave the debit indexed until the
      # durable phase can be read again.
      with :ok <- save(pending, context) do
        finish_stage(pending, widget(context, :intent_signaling, pending.snapshot), context)
      end
    else
      false ->
        with :ok <- release_pre_dispatch(record, context),
             do: close_pre_dispatch(record, :expired, context)

      {:error, :fresh_quote_required} ->
        pre_dispatch_status(record, context)

      error ->
        error
    end
  end

  defp principal(%{policy: %SpendingPolicy{}, ledger: ledger, agent_id: agent} = context)
       when ledger not in [nil, false] and
              ((is_binary(agent) and byte_size(agent) > 0) or
                 (is_atom(agent) and agent not in [nil, :unknown, true, false])) do
    {:ok, {agent, context[:user]}}
  end

  defp principal(_), do: {:error, :approval_required}

  defp owned?(%{principal: principal}, context),
    do: {context[:agent_id], context[:user]} == principal

  defp owned?(_, _), do: true

  defp valid_preview(operation, quote, context) do
    with {:ok, preview} <- reviewed_preview(operation, quote, context),
         true <- unexpired?(preview, context) do
      {:ok, preview}
    else
      _ -> {:error, :invalid_preview}
    end
  end

  defp reviewed_preview(operation, quote, context) do
    with true <- context[:interaction_ready] == true,
         %Ramp.Preview{} = preview <- context[:preview],
         {:ok, clean} <- Ramp.decode(Ramp.to_wire(preview)),
         true <- clean.operation_id == operation and clean.quote_id == quote,
         true <- clean.leg_order == ["peer"],
         true <- clean.pay["asset"]["kind"] == "fiat",
         true <- clean.pay["asset"]["currency"] == "USD",
         true <- base_usdc?(clean.receive["asset"]) do
      {:ok, clean}
    else
      _ -> {:error, :invalid_preview}
    end
  end

  defp unexpired?(preview, context) do
    with {:ok, expiry, 0} <- DateTime.from_iso8601(preview.expires_at),
         do: DateTime.compare(expiry, now(context)) == :gt
  end

  defp base_usdc?(asset) do
    asset["chain_id"] == "eip155:8453" and asset["decimals"] == 6 and
      Coherence.address(asset) == "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
  end

  defp amount(preview),
    do:
      Decimal.new(1, String.to_integer(preview.pay["atomic"]), -preview.pay["asset"]["decimals"])

  defp confirm(preview, %{on_confirm: confirm}) when is_function(confirm, 2),
    do: confirm.(amount(preview), "peer")

  defp confirm(_, _), do: :deny

  defp authorize(preview, reservation_ref, context) do
    # The durable initial record already captures explicit consent.
    case SpendGate.authorize(
           Map.put(context, :on_confirm, fn _, _ -> :approve end),
           amount(preview),
           asset: {:symbol, "USDC"},
           target: {:domain, "peer"},
           reservation_ref: reservation_ref,
           peer_budget: true
         ) do
      {:ok, _} -> :ok
      _ -> {:error, :approval_required}
    end
  end

  defp advance(%{stage: stage} = record, _) when stage >= 4, do: result(record)

  defp advance(record, context) do
    stage = Enum.at(@stages, record.stage)

    pending = %{
      record
      | dispatched: true,
        snapshot:
          snapshot(record.snapshot.operation_id, next_revision(record), "in_doubt", context)
    }

    with :ok <- save(pending, context) do
      finish_stage(pending, widget(context, stage, pending.snapshot), context)
    end
  end

  defp widget(context, stage, snapshot) do
    context.widget.(stage, snapshot.operation_id, snapshot.revision)
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp finish_stage(%{stage: 0} = record, :ready, context),
    do: reconcile(record, context)

  defp finish_stage(record, response, context)
       when response == :ready or (record.stage == 3 and response in [:pending, :held, :released]) do
    state = if response == :released, do: "processing", else: "action_required"

    state =
      if response in [:pending, :held] or (record.stage == 3 and response == :ready),
        do: "processing",
        else: state

    snap = snapshot(record.snapshot.operation_id, next_revision(record), state, context)
    payout = if response == :held, do: "held", else: "released"

    snap =
      if response in [:held, :released],
        do: %{snap | peer: Map.put(snap.peer, "payout_state", payout)},
        else: snap

    updated = %{record | stage: record.stage + 1, dispatched: response != :ready, snapshot: snap}
    with :ok <- save(updated, context), do: result(updated)
  end

  defp finish_stage(record, :setup_required, context) do
    updated = %{
      record
      | snapshot: %{
          record.snapshot
          | peer: Map.put(record.snapshot.peer, "failure_code", "setup_required")
        }
    }

    with :ok <- save(updated, context), do: {:error, :setup_required}
  end

  defp finish_stage(record, _, _), do: result(record)

  defp result(%{snapshot: %{peer: %{"failure_code" => "setup_required"}}}),
    do: {:error, :setup_required}

  defp result(%{snapshot: %{peer: %{"state" => "action_required"}}} = record) do
    {:requires_user,
     %{
       action_ref: record.action_ref,
       code: "complete_in_xochi_widget",
       instruction:
         "Complete this step in the trusted Xochi widget using the desktop Peer extension or Peer app."
     }, record.snapshot}
  end

  defp result(record), do: {:ok, record.snapshot}

  defp save(record, context),
    do:
      Checkpoint.put(
        context.checkpoint,
        key(record.snapshot.operation_id),
        Recovery.close(record)
      )

  defp key(operation), do: "peer_onramp:" <> to_string(operation)
  defp next_revision(record), do: to_string(String.to_integer(record.snapshot.revision) + 1)

  defp valid_command?(command) do
    is_map(command) and Enum.sort(Map.keys(command)) == [:expected_revision, :idempotency_key] and
      valid_key?(command[:idempotency_key])
  end

  defp valid_key?(key), do: is_binary(key) and byte_size(key) in 1..128
  defp now(context), do: Map.get(context, :now, &DateTime.utc_now/0).()

  defp actions("completed"), do: []
  defp actions("action_required"), do: ["interact"]
  defp actions(_), do: ["check_status"]

  defp snapshot(operation, revision, state, context) do
    %Ramp.Snapshot{
      contract_version: "ramp/1",
      kind: "snapshot",
      operation_id: operation,
      revision: revision,
      direction: "onramp",
      leg_order: ["peer"],
      peer: %{"name" => "peer", "state" => state, "recoverable" => false},
      allowed_actions: actions(state),
      updated_at: DateTime.to_iso8601(now(context)),
      terminal: state == "completed"
    }
  end
end
