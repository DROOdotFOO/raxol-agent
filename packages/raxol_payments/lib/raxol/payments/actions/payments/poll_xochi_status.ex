defmodule Raxol.Payments.Actions.Payments.PollXochiStatus do
  @moduledoc """
  Agent Action that polls a Xochi intent until it reaches a terminal status.

  It never signs or moves funds, so it does not authorize a spend. It does
  reconcile the execute-time budget reservation at a terminal status: a refund
  releases it (`SpendGate.release_by_intent/2`, idempotent), any other terminal
  status forgets the tag while the spend stands. Pass the same `:ledger` and
  `:agent_id` used for the execute for this to take effect; without them it is a
  no-op and the reservation is left untouched.

  ## Context keys

  * `:xochi_config` -- `%{base_url:, auth:}` for `Xochi.Client` (e.g.
    `auth: {:mandate, agent_wallet}`; see `Xochi.Client` for all auth modes).
  * `:ledger`, `:agent_id` -- optional; the `Ledger` and key from the execute, so
    a refund releases that reservation. Atom and binary `:agent_id` values also
    select the same private ownership principal as the execute. Without one, the
    wallet module or address in `:wallet` supplies the principal. See `SpendGate`.
  * `:checkpoint` -- optional private checkpoint store used by the execute
    Action. It proves that this principal owns the dispatched intent and supplies
    the intent's read token. A terminal summary (never the token) is retained for
    a bounded replay window under the API origin, principal, and intent id.
  * `:poll_clock` -- optional `t:Raxol.Payments.Poll.clock/0` the poll loop
    reads the time from and waits with (`Poll.system_clock/0` by default).
    Distinct from `:clock`, the wall-clock seconds checkpoint deadlines use.

  The execute Action stores the read token outside its model-visible result, in
  private checkpoint state keyed by the API origin, executing principal, and
  `intent_id`. Pass the same `:checkpoint` store and `:xochi_config` in this
  Action's context and it presents the token automatically in the
  `X-Xochi-Read-Token` header. A checkpointed poll without matching ownership is
  rejected before any request, so a model cannot poll someone else's intent or
  present their token. With no checkpoint configured, polling remains anonymous.

  The token is kept only while the owned intent is non-terminal. Completed,
  failed, expired, and refunded terminal results commit a bounded summary first
  and then delete the token. An anonymous (`legs_withheld`) answer stays
  non-terminal and retains the token for a later owner-view poll.

  A poll that times out on a non-terminal status whose destination fill is
  confirmed (`settlement_confirmed`) returns `{:ok, summary}` with
  `terminal: false` instead of reporting the intent stranded. That marker never
  releases, refunds or re-executes anything; poll again for the terminal status.
  """

  @compile {:no_warn_undefined, Raxol.Agent.Action}

  use Raxol.Agent.Action,
    name: "payment_poll_xochi_status",
    description:
      "Poll a Xochi intent by id until it reaches a terminal status (completed, failed, expired, refunded). Returns the final status and settlement details.",
    schema: [
      input: [
        intent_id: [type: :string, required: true],
        timeout_ms: [type: :integer, description: "Max wait (default 120000)"],
        interval_ms: [type: :integer, description: "Poll interval (default 2000)"]
      ],
      output: [
        intent_id: [type: :string],
        status: [type: :string],
        terminal: [type: :boolean],
        tx_hash: [type: :string],
        settlement_type: [type: :string],
        settlement_speed: [type: :string],
        note_commitment: [type: :string],
        nullifier_hash: [type: :string],
        l2_tx_hash: [type: :string],
        substatus: [type: :string],
        substatus_message: [
          type: :string,
          description:
            "Solver-supplied detail on the current/terminal status (e.g. the reconcile reason behind an in-doubt settlement). Present when the worker forwards one."
        ],
        receiving_tx_hash: [type: :string],
        settlement_tx_hash: [type: :string],
        settlement_chain_id: [type: :integer],
        settlement_confirmed: [
          type: :boolean,
          description:
            "The destination fill is confirmed, even if the top-level status is still settling."
        ],
        legs_withheld: [
          type: :boolean,
          description:
            "The worker answered with the anonymous view of a private settlement; tx hashes are withheld."
        ]
      ]
    ]

  alias Raxol.Payments.Actions.SpendGate
  alias Raxol.Payments.{Checkpoint, Failure, Ledger, Poll}
  alias Raxol.Payments.Protocols.Xochi
  alias Raxol.Payments.Xochi.{Client, ReadTokenStore, SettlementState, SwapAnnouncer}
  alias Raxol.Payments.Xochi.Schemas.IntentStatus

  @spec run(map(), map()) :: {:ok, map()} | {:error, Failure.t()}
  @impl true
  def run(%{intent_id: intent_id} = params, context) do
    case Map.fetch(context, :xochi_config) do
      {:ok, config} ->
        case Client.validate_route_transport(config, :read) do
          :ok -> run_authorized(params, context, config, intent_id)
          {:error, reason} -> {:error, Failure.from(reason)}
        end

      :error ->
        {:error, Failure.from({:missing_context, :xochi_config})}
    end
  end

  defp run_authorized(params, context, config, intent_id) do
    principal = SettlementState.principal(context)

    case authorize_poll(context, config, principal, intent_id) do
      {:ok, owner} ->
        context = Map.put(context, :composition_budget, owner && owner[:composition])
        poll_owned(params, context, config, principal, owner, intent_id)

      {:error, %Failure{} = failure} ->
        {:error, failure}
    end
  end

  defp poll_owned(params, %{composition_budget: {ref, _, _}} = ctx, config, principal, owner, id) do
    key =
      Checkpoint.derive_key([
        :xochi_delivery,
        ReadTokenStore.origin(config.base_url),
        principal,
        ref,
        id
      ])

    :global.trans({{__MODULE__, ctx.checkpoint, ref}, self()}, fn ->
      ctx = Map.put(ctx, :delivery_key, key)
      ctx = Map.put(ctx, :delivery_route, delivery_route(ctx, id))

      params
      |> poll_or_replay(ctx, config, principal, owner, id)
      |> with_delivery(ctx, id)
    end)
  end

  defp poll_owned(params, context, config, principal, owner, id),
    do: poll_or_replay(params, context, config, principal, owner, id)

  defp poll_or_replay(params, context, config, principal, owner, intent_id) do
    case committed_terminal(context, config, principal, intent_id) do
      {:ok, %{status: :never_dispatched} = terminal} ->
        if absence_safe?(context, intent_id),
          do: replay_terminal(context, principal, intent_id, terminal),
          else: poll_provider(params, context, config, principal, owner, intent_id)

      {:ok, terminal} ->
        with :ok <- refresh_legacy_delivery(params, context, config, principal, intent_id),
             do: replay_terminal(context, principal, intent_id, terminal)

      :error ->
        poll_provider(params, context, config, principal, owner, intent_id)
    end
  end

  defp poll_provider(params, context, config, principal, owner, intent_id) do
    opts = poll_opts(params, context, principal, intent_id)
    budget = Keyword.get(opts, :budget_ms, Poll.default_budget_ms())
    result = Xochi.poll_status_timed(config, intent_id, opts)
    handle_result(result, context, principal, owner, intent_id, budget)
  end

  @doc false
  def verify_legacy_delivery(%{checkpoint: store, xochi_config: config} = ctx, id, ref) do
    principal = SettlementState.principal(ctx)

    with {:ok, %{dispatch_key: ^ref}} <-
           SettlementState.owner(store, config.base_url, principal, id, now(ctx)),
         {:ok, %{intent_id: ^id}} <- Checkpoint.fetch(store, ref),
         facts when is_map(facts) <- fresh_delivery(%{timeout_ms: 0}, ctx, config, principal, id) do
      {:ok, facts}
    else
      _ -> {:error, :delivery_verification_required}
    end
  end

  defp refresh_legacy_delivery(params, %{delivery_key: _} = ctx, config, principal, id) do
    with {:ok, %{state: :completed, operation: ^id} = leg, route, :ready} <-
           composition_leg(ctx, id),
         false <- leg[:delivery_verified] == true or spendable_observation?(ctx, route) do
      remember_delivery(ctx, fresh_delivery(params, ctx, config, principal, id))
    else
      _ -> :ok
    end
  end

  defp refresh_legacy_delivery(_, _, _, _, _), do: :ok

  defp spendable_observation?(ctx, route) do
    case read_delivery(ctx) do
      {:ok, facts} -> SettlementState.spendable_delivery?(facts, route)
      :error -> false
    end
  end

  defp fresh_delivery(params, ctx, config, principal, id) do
    opts = poll_opts(params, ctx, principal, id)

    case Xochi.poll_status_timed(config, id, opts) do
      {:ok, %IntentStatus{intent_id: ^id, status: :completed} = observed, _} ->
        observed |> summary(0, 0) |> SettlementState.delivery_facts()

      {:error, {:timeout, %IntentStatus{intent_id: ^id} = observed}} ->
        observed |> summary(0, 0) |> SettlementState.delivery_facts()

      _ ->
        nil
    end
  end

  defp composition_leg(
         %{composition_id: composition, composition_budget: {ref, identity, agent}} = ctx,
         id
       )
       when is_binary(composition) do
    with {:ok,
          %{
            plan: %{route: route},
            peer: %{state: peer_state},
            xochi: %{attempt: attempt, budget: {^agent, ^identity}} = leg
          }} <-
           Checkpoint.fetch(ctx.checkpoint, "ramp_composition:" <> composition),
         ^ref <- Checkpoint.derive_key(["ramp-route", composition, attempt]),
         true <- leg.operation in [nil, id] do
      {:ok, leg, route, peer_state}
    else
      _ -> :error
    end
  end

  defp composition_leg(_, _), do: :error

  defp delivery_route(ctx, id) do
    case composition_leg(ctx, id) do
      {:ok, _, route, _} -> route
      :error -> %{}
    end
  end

  defp absence_safe?(%{delivery_key: key} = ctx, id) do
    Checkpoint.fetch(ctx.checkpoint, key) == :error and
      match?({:ok, %{state: state}, _, _} when state != :completed, composition_leg(ctx, id))
  end

  defp absence_safe?(_, _), do: true

  defp remember_delivery(_, nil), do: :ok

  defp remember_delivery(%{delivery_key: key, checkpoint: store, delivery_route: route}, observed) do
    observation = %{proven_observation: observed}

    case Checkpoint.fetch(store, key) do
      :error ->
        Checkpoint.put_new(store, key, observation)

      {:ok, %{proven_observation: established}} ->
        if SettlementState.spendable_delivery?(observed, route) and
             not SettlementState.spendable_delivery?(established, route),
           do: Checkpoint.put(store, key, observation),
           else: :ok

      {:ok, _legacy} ->
        # Older flat rows can protect the charge, but might combine fields
        # from different observations. Only a new whole view can supersede them.
        if SettlementState.spendable_delivery?(observed, route),
          do: Checkpoint.put(store, key, observation),
          else: :ok
    end
  end

  defp remember_delivery(_, _), do: :ok

  defp read_delivery(ctx) do
    case Checkpoint.fetch(ctx.checkpoint, ctx.delivery_key) do
      {:ok, %{proven_observation: facts}} -> {:ok, facts}
      _ -> :error
    end
  end

  defp with_delivery({:ok, receipt}, ctx, _id) do
    case read_delivery(ctx) do
      {:ok, facts} -> {:ok, Map.put(receipt, :delivery, facts)}
      :error -> {:ok, receipt}
    end
  end

  defp with_delivery({:error, %Failure{detail: :conflicting_absence}} = error, ctx, id) do
    case read_delivery(ctx) do
      {:ok, facts} ->
        {:ok,
         %{intent_id: id, status: "in_doubt", terminal: false, delivery: facts, reconciling: true}}

      :error ->
        error
    end
  end

  defp with_delivery(
         {:error, %Failure{detail: {:composition_terminal, status}} = failure},
         ctx,
         _
       ) do
    case Checkpoint.fetch(ctx.checkpoint, ctx.delivery_key) do
      {:ok, %{proven_observation: facts}} ->
        {:error, %{failure | detail: {:composition_terminal, status, facts}}}

      {:ok, legacy} ->
        if SettlementState.spendable_delivery?(
             Map.get(legacy, :observation, legacy),
             ctx.delivery_route
           ),
           do:
             {:error, %{failure | detail: {:composition_terminal, status, :unverified_delivery}}},
           else: {:error, failure}

      :error ->
        {:error, failure}
    end
  end

  defp with_delivery(result, _, _), do: result

  defp authorize_poll(
         %{checkpoint: store, composition_attempt_ref: ref} = context,
         config,
         principal,
         intent_id
       )
       when is_binary(ref) and is_binary(principal) do
    origin = ReadTokenStore.origin(config.base_url)
    agent = Map.get(context, :agent_id, :unknown)

    case Checkpoint.fetch(store, ref) do
      {:ok,
       %{
         composition_origin: ^origin,
         composition: {^ref, _, ^agent},
         principal: ^principal,
         intent_id: ^intent_id
       } = record} ->
        {:ok, record}

      _ ->
        {:error, Failure.from({:intent_not_owned, intent_id})}
    end
  end

  defp authorize_poll(%{checkpoint: store} = context, config, principal, intent_id)
       when not is_nil(store) do
    case SettlementState.owner(store, config.base_url, principal, intent_id, now(context)) do
      {:ok, owner} -> {:ok, owner}
      :error -> {:error, Failure.from({:intent_not_owned, intent_id})}
    end
  end

  defp authorize_poll(_context, _config, _principal, _intent_id), do: {:ok, nil}

  defp handle_result({:ok, %IntentStatus{intent_id: actual}, _}, %{delivery_key: _}, _, _, id, _)
       when actual != id,
       do: {:error, Failure.from(:invalid_status_reference)}

  defp handle_result(
         {:error, {:timeout, %IntentStatus{intent_id: actual}}},
         %{delivery_key: _},
         _,
         _,
         id,
         _
       )
       when actual != id,
       do: {:error, Failure.from(:invalid_status_reference)}

  defp handle_result(
         {:ok, %IntentStatus{status: :completed} = status, elapsed_ms},
         ctx,
         principal,
         _owner,
         id,
         budget
       ) do
    receipt = summary(status, elapsed_ms, budget)

    with :ok <- remember_delivery(ctx, SettlementState.delivery_facts(receipt)) do
      terminal_result(ctx, principal, id, status, {:ok, receipt})
    end
  end

  defp handle_result(
         {:ok, %IntentStatus{} = status, _elapsed_ms},
         ctx,
         principal,
         _owner,
         id,
         _budget
       ) do
    reason = status.error || status.refund_reason || status.substatus_message
    result = {:error, Failure.from({:settlement, status.status, reason})}
    terminal_result(ctx, principal, id, status, result)
  end

  defp handle_result(
         {:error, {:timeout, %IntentStatus{} = last}},
         ctx,
         _principal,
         _owner,
         id,
         budget
       ) do
    if IntentStatus.settlement_confirmed?(last) do
      receipt = %{summary(last, 0, budget) | settlement_speed: nil}

      with :ok <- remember_delivery(ctx, SettlementState.delivery_facts(receipt)),
           do: {:ok, receipt}
    else
      stranded(ctx, id, last)
    end
  end

  defp handle_result(
         {:error, {:timeout, nil}},
         ctx,
         _principal,
         _owner,
         id,
         _budget
       ),
       do: stranded(ctx, id, nil)

  defp handle_result(
         {:error, {:http, 404, _body}} = error,
         ctx,
         principal,
         owner,
         id,
         _budget
       ) do
    if owner && expired?(owner.deadline, now(ctx)) do
      never_dispatched(ctx, principal, owner, id)
    else
      {:error, Failure.from(elem(error, 1))}
    end
  end

  defp handle_result({:error, reason}, _ctx, _principal, _owner, _id, _budget) do
    {:error, Failure.from(reason)}
  end

  defp never_dispatched(%{composition_budget: {_, _, _}} = ctx, principal, _owner, id) do
    if absence_safe?(ctx, id) do
      status = %IntentStatus{intent_id: id, status: :never_dispatched, terminal: true}
      terminal_result(ctx, principal, id, status, {:error, Failure.from({:never_dispatched, id})})
    else
      {:error, Failure.from(:conflicting_absence)}
    end
  end

  defp never_dispatched(ctx, principal, owner, id) do
    SpendGate.release_by_intent(ctx, id)
    delete_dispatch_checkpoint(ctx.checkpoint, owner)
    SettlementState.forget(ctx.checkpoint, ctx.xochi_config.base_url, principal, id)
    ReadTokenStore.delete(ctx.checkpoint, ctx.xochi_config.base_url, principal, id)
    {:error, Failure.from({:never_dispatched, id})}
  end

  defp delete_dispatch_checkpoint(store, %{dispatch_key: key}) when is_binary(key),
    do: Checkpoint.delete(store, key)

  defp delete_dispatch_checkpoint(_store, _owner), do: :ok

  defp stranded(ctx, id, last) do
    :telemetry.execute([:raxol, :payments, :xochi, :intent_stranded], %{}, %{
      intent_id: id,
      status: last && to_string(last.status),
      settlement_confirmed: false,
      legs_withheld: (last && last.legs_withheld) || false
    })

    SwapAnnouncer.announce_stranded(ctx, id)
    {:error, Failure.from({:stranded, id})}
  end

  defp terminal_result(ctx, principal, id, status, result) do
    record = %{status: status.status, return: result}
    proof = if ctx[:composition_budget], do: compact_terminal(record), else: record

    with :ok <- commit_terminal(ctx, principal, id, proof),
         :ok <- compact_dispatch(ctx, id),
         :ok <- reconcile_terminal(ctx, id, proof.status) do
      announce_terminal_result(ctx, id, status)
      terminal_return(proof, id)
    end
  end

  defp commit_terminal(ctx, principal, id, proof) do
    SettlementState.commit_terminal(
      Map.get(ctx, :checkpoint),
      ctx.xochi_config.base_url,
      principal,
      id,
      proof,
      now(ctx),
      retain: not is_nil(ctx[:composition_budget])
    )
  end

  defp committed_terminal(ctx, config, principal, id) do
    SettlementState.terminal(
      Map.get(ctx, :checkpoint),
      config.base_url,
      principal,
      id,
      now(ctx),
      retain_token: not is_nil(ctx[:composition_budget])
    )
  end

  defp replay_terminal(ctx, principal, id, %{return: _} = old) do
    if ctx[:composition_budget] do
      proof = compact_terminal(old)

      with :ok <- commit_terminal(ctx, principal, id, proof),
           do: replay_disposition(ctx, id, proof)
    else
      replay_disposition(ctx, id, old)
    end
  end

  defp replay_terminal(ctx, _principal, id, proof), do: replay_disposition(ctx, id, proof)

  defp replay_disposition(ctx, id, %{status: status} = proof) do
    with :ok <- retire_token(ctx, id),
         :ok <- compact_dispatch(ctx, id),
         :ok <- reconcile_terminal(ctx, id, status) do
      announce_terminal_result(ctx, id, %IntentStatus{
        intent_id: id,
        status: status,
        terminal: true
      })

      terminal_return(proof, id)
    end
  end

  defp retire_token(%{composition_budget: {_, _, _}} = ctx, id) do
    ReadTokenStore.delete(
      ctx.checkpoint,
      ctx.xochi_config.base_url,
      SettlementState.principal(ctx),
      id
    )
  end

  defp retire_token(_, _), do: :ok

  defp compact_dispatch(%{composition_budget: {ref, _, _} = scope, checkpoint: store}, id) do
    case Checkpoint.fetch(store, ref) do
      {:ok, %{composition: ^scope, intent_id: ^id, summary: _} = old} ->
        Checkpoint.put(store, ref, Map.delete(old, :summary))

      _ ->
        :ok
    end
  end

  defp compact_dispatch(_, _), do: :ok

  defp compact_terminal(%{status: :completed, return: {:ok, receipt}}) do
    chain = receipt[:settlement_chain_id]
    type = receipt[:settlement_type]

    %{
      status: :completed,
      settlement_confirmed: receipt[:settlement_confirmed] == true,
      legs_withheld: receipt[:legs_withheld] == true,
      settlement_chain_id: if(is_integer(chain) and chain in 1..9_007_199_254_740_991, do: chain),
      settlement_type: if(type in ["public", "stealth", "shielded"], do: type)
    }
  end

  defp compact_terminal(%{status: status})
       when status in [:refunded, :expired, :never_dispatched],
       do: %{status: status}

  defp compact_terminal(_), do: %{status: :failed}

  defp terminal_return(%{return: result}, _id), do: result

  defp terminal_return(%{status: :completed} = proof, id),
    do: {:ok, Map.merge(proof, %{intent_id: id, terminal: true, status: "completed"})}

  defp terminal_return(%{status: :never_dispatched}, id),
    do: {:error, Failure.from({:never_dispatched, id})}

  defp terminal_return(%{status: status}, _id) do
    failure = Failure.from({:settlement, status, {:composition_terminal, status}})

    if status == :expired do
      {:error,
       %{
         failure
         | retryable?: false,
           message: "The route expired. Its reservation is not available for retry."
       }}
    else
      {:error, failure}
    end
  end

  defp announce_terminal_result(_ctx, _id, %{status: :never_dispatched}), do: :ok
  defp announce_terminal_result(ctx, id, status), do: announce_terminal(ctx, id, status)

  defp reconcile_terminal(%{composition_budget: {ref, identity, agent}} = ctx, _id, status) do
    if (Map.get(ctx, :agent_id, :unknown) == agent and ctx[:ledger]) &&
         Ledger.identity(ctx.ledger) == identity do
      ctx = Map.put(ctx, :ledger_identity, identity)

      disposition =
        if status in [:refunded, :never_dispatched],
          do: SpendGate.release_peer_by_intent(ctx, ref),
          else: SpendGate.forget_peer_by_intent(ctx, ref)

      case disposition do
        :ok -> :ok
        _ -> {:error, Failure.from(:ledger_history_unavailable)}
      end
    else
      {:error, Failure.from(:ledger_history_unavailable)}
    end
  end

  defp reconcile_terminal(ctx, id, :refunded) do
    SpendGate.release_by_intent(ctx, id)
    :ok
  end

  defp reconcile_terminal(ctx, id, _status), do: SpendGate.forget_reservation(ctx, id)

  defp announce_terminal(context, intent_id, status) do
    SwapAnnouncer.announce_terminal(context, intent_id, status)
    :ok
  end

  defp poll_opts(params, context, principal, intent_id) do
    [last_status_on_timeout: true]
    |> maybe_put(:timeout_ms, Map.get(params, :timeout_ms))
    |> maybe_put(:slow_interval_ms, Map.get(params, :interval_ms))
    |> maybe_put(:budget_ms, Map.get(params, :budget_ms))
    |> maybe_put(:clock, Map.get(context, :poll_clock))
    |> maybe_put(
      :read_token,
      ReadTokenStore.fetch(
        Map.get(context, :checkpoint),
        context.xochi_config.base_url,
        principal,
        intent_id,
        now(context)
      )
    )
  end

  defp expired?(deadline, now) when is_integer(deadline), do: now >= deadline
  defp expired?(_deadline, _now), do: false

  defp now(context) do
    context
    |> Map.get(:clock, fn -> System.system_time(:second) end)
    |> then(fn clock -> clock.() end)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp summary(%IntentStatus{} = status, elapsed_ms, budget_ms) do
    %{
      intent_id: status.intent_id,
      status: to_string(status.status),
      terminal: IntentStatus.terminal?(status),
      tx_hash: status.tx_hash,
      receiving_tx_hash: status.receiving_tx_hash,
      settlement_tx_hash: status.settlement_tx_hash,
      settlement_chain_id: status.settlement_chain_id,
      settlement_confirmed: IntentStatus.settlement_confirmed?(status),
      legs_withheld: status.legs_withheld,
      settlement_type: status.settlement_type && to_string(status.settlement_type),
      settlement_speed: speed(elapsed_ms, budget_ms),
      # Shielded (Aztec) settlements are note-based: the note commitment,
      # nullifier, and L2 tx surface here at terminal status in place of an
      # on-chain stealth address. nil for public/stealth settlements, where a
      # present-nil is treated as absent by the output schema.
      note_commitment: status.note_commitment,
      nullifier_hash: status.nullifier_hash,
      l2_tx_hash: status.l2_tx_hash,
      # Solver-supplied progress detail, when forwarded by the worker. Lets a
      # caller see why a settlement is where it is (e.g. an in-doubt reconcile
      # note) instead of only the coarse status. nil when none is present.
      substatus: status.substatus,
      substatus_message: status.substatus_message
    }
  end

  # within_budget: settled inside the sub-3s window. slow: settled, but past it.
  defp speed(elapsed_ms, budget_ms) when elapsed_ms <= budget_ms, do: "within_budget"
  defp speed(_elapsed_ms, _budget_ms), do: "slow"
end
