defmodule Raxol.Broker.Executor.Place do
  @moduledoc """
  The only module that names an order-writing tool (`place_equity_order`,
  `cancel_equity_order`, `decline_trade_approval`) or sends one.
  `Raxol.Broker.Executor.StructureTest` checks this from compiled code: only
  `Raxol.Broker.Executor` calls `run/4` and `run_many/3`, only this module,
  `Raxol.Broker.Executor.Review` and `Raxol.Broker.Executor.Read` call
  `Raxol.Broker.Executor.Port.call/4`, and no module in the app uses dynamic
  dispatch.

  `run/4` re-checks everything itself, whatever its caller checked. Steps 1
  and 2 catch bugs inside the executor; step 3 is the access control:

    1. the `Raxol.Broker.Executor.ReviewReceipt` verifies, for this whole
       intent and this group id, under `env.key`, the key the executor
       generated in `init/1`; otherwise nothing is journaled or sent;
    2. the intent has an order tool (equity orders, cancels and trade approval declines), and that
       tool is `:write` in the session's `Raxol.Broker.Tools.Catalog`
       classes (`env.catalog`), so a tool the capture lacks or one whose
       schema changed is refused with `{:error, {:tool_refused, tool, class}}`;
    3. `{:placing}` is journaled. The journal refuses it unless this process
       holds the journal's claim (which only an executor process can take),
       the group was reviewed and allowed (or approved), and no other live
       group placed the same intent id, so a receipt cannot be spent twice.
       Any journal error means no call. The append waits as long as the
       journal takes (`:infinity`): a caller-side timeout would leave a
       queued `placing` landing after the executor gave up on it;
    4. the tool is called once, with `ref_id` (a UUID derived from the intent
       id) on a place, which Robinhood deduplicates on (an order placed after
       an owner approval carries the approval id instead);
    5. the response is journaled as `{:order, status, response}`, also with
       no caller-side timeout.

  ## Threat model

  The guarantee is that no path through public APIs sends an order tool
  without the executor's review pipeline. A caller with a key of its own can
  mint a receipt that verifies, so what stops it is step 3: only the
  journal's claimant may write `placing`, and only a process started as the
  executor may claim. The BEAM cannot stop code that deliberately writes
  into another module's private state: a process that sets the executor's
  `:"$initial_call"` in its own process dictionary (as
  `Raxol.Broker.Test.ExecutorIdentity` does in the tests), or that uses
  `:sys.replace_state/2` on the executor, can impersonate it.

  ## Status

    * `:placed`: a result without `isError`;
    * `:pending_approval`: a place result without `isError` when the review
      said `customer_approval_required` (`env.customer_approval_required`,
      read by `Raxol.Broker.Executor.Review`). Robinhood then holds a
      proposal the owner approves or declines in the app; no order exists
      yet. It keeps counting toward the caps and its intent is not placed
      again, because it can still become an order. A cancel or a decline is
      never pending;
    * `:failed`: a result with `isError`, a JSON-RPC error that says the
      request was never acted on (parse error, invalid request, unknown
      method, invalid params), or a client refusal made before anything was
      sent (the response then carries `"not_sent" => true`);
    * `:unknown`: everything else (timeout, transport failure, port exit, any
      other server error). The order may exist, and it keeps counting.
  """

  alias Raxol.Agent.Secret
  alias Raxol.Broker.AgentTurn.Lease
  alias Raxol.Broker.{Intent, Journal}
  alias Raxol.Broker.Executor.{Port, ProposalEvidence, Review, ReviewReceipt}
  alias Raxol.Broker.Executor.Port.ProposalSession
  alias Raxol.Broker.Tools.Catalog

  @failed_codes [-32_700, -32_600, -32_601, -32_602]

  @type env :: %{
          optional(:proposal_only) => boolean(),
          optional(:deadline) => integer(),
          optional(:session_token) => String.t(),
          port: Port.t(),
          catalog: Catalog.session(),
          journal: Journal.server(),
          account: String.t(),
          key: Secret.t(),
          timeout: timeout(),
          customer_approval_required: boolean()
        }
  @type status :: :placed | :pending_approval | :failed | :unknown
  @type outcome ::
          {:ok, status(), map()}
          | {:error, :invalid_receipt}
          | {:error, {:order_unjournaled, status(), map(), term()}}
          | {:error, term()}

  @doc """
  Place (or cancel) `intent` for journal group `group_id` with `receipt`.

  The receipt is verified under `env.key`, a `Raxol.Agent.Secret`.

  `{:ok, status, response}` once the order call ran and its response is
  journaled. `{:error, :invalid_receipt}` and any other `{:error, reason}`
  mean nothing was sent, except
  `{:error, {:order_unjournaled, status, response, reason}}`: the order WAS
  sent and its response could not be journaled.
  """
  @spec run(ReviewReceipt.t(), Intent.t(), String.t(), env()) :: outcome()
  def run(receipt, %Intent{} = intent, group_id, env) do
    with :ok <- Lease.check(env[:lease]),
         :ok <- verify(receipt, env.key, intent, group_id),
         {:ok, tool, args} <- permitted_call(intent, env),
         :ok <- journal(group_id, placing_entry(env), env.journal) do
      {status, response} = guarded_send(tool, args, intent, env)

      case journal(group_id, {:order, status, response}, env.journal) do
        :ok -> {:ok, status, response}
        {:error, reason} -> {:error, {:order_unjournaled, status, response, reason}}
      end
    end
  end

  @halt_concurrency 16

  @doc """
  Send many cancels and declines at once, each checked and journaled as
  `run/4` does: `items` are `{receipt, intent, group_id}`. Every receipt and
  tool is checked and every `placing` journaled first, in order; then the
  calls go out with at most #{@halt_concurrency} in flight, each bounded
  by `bound` milliseconds, and each
  response is journaled. A call still running at the bound is
  `{:unknown, %{"error" => ":timeout"}}`. Anything but a cancel or a
  decline is `{:error, {:not_a_halt, kind}}` and is not sent.

  Returns `[{group_id, outcome}]` in the order of `items`, the outcomes as
  `run/4` gives them.
  """
  @spec run_many([{ReviewReceipt.t(), Intent.t(), String.t()}], env(), pos_integer()) ::
          [{String.t(), outcome()}]
  def run_many(items, env, bound) when is_list(items) and is_integer(bound) and bound > 0 do
    env = %{env | timeout: bound, customer_approval_required: false}

    prepared =
      Enum.map(items, fn {receipt, intent, group_id} ->
        with :ok <- verify(receipt, env.key, intent, group_id),
             :ok <- halt_kind(intent),
             {:ok, tool, args} <- permitted_call(intent, env),
             :ok <- journal(group_id, {:placing}, env.journal) do
          {group_id, {:send, tool, args, intent}}
        else
          {:error, reason} -> {group_id, {:error, reason}}
        end
      end)

    sent =
      prepared
      |> Enum.filter(&match?({_group_id, {:send, _, _, _}}, &1))
      |> Task.async_stream(
        fn {_group_id, {:send, tool, args, intent}} -> send_order(tool, args, intent, env) end,
        timeout: bound + 1_000,
        on_timeout: :kill_task,
        max_concurrency: @halt_concurrency
      )
      |> Enum.zip(Enum.filter(prepared, &match?({_group_id, {:send, _, _, _}}, &1)))
      |> Map.new(fn {result, {group_id, {:send, tool, _args, _intent}}} ->
        {group_id, finish(group_id, sent_result(result, tool), env)}
      end)

    Enum.map(prepared, fn
      {group_id, {:send, _, _, _}} -> {group_id, Map.fetch!(sent, group_id)}
      {group_id, {:error, _} = refused} -> {group_id, refused}
    end)
  end

  defp halt_kind(%Intent{kind: kind}) when kind in [:cancel, :decline], do: :ok
  defp halt_kind(%Intent{kind: kind}), do: {:error, {:not_a_halt, kind}}

  defp sent_result({:ok, classified}, _tool), do: classified

  defp sent_result({:exit, :timeout}, tool),
    do: {:unknown, %{"tool" => tool, "error" => ":timeout"}}

  defp sent_result({:exit, reason}, tool),
    do: {:unknown, %{"tool" => tool, "error" => text(reason)}}

  defp finish(group_id, {status, response}, env) do
    case journal(group_id, {:order, status, response}, env.journal) do
      :ok -> {:ok, status, response}
      {:error, reason} -> {:error, {:order_unjournaled, status, response, reason}}
    end
  end

  # Wrapped so the key prints redacted if `env` ever reaches a crash report.
  defp verify(receipt, %Secret{} = key, intent, group_id),
    do: ReviewReceipt.verify(receipt, Secret.reveal(key), intent, group_id)

  defp verify(_receipt, _key, _intent, _group_id), do: {:error, :invalid_receipt}

  defp placing_entry(%{proposal_only: true} = env), do: {:proposal_placing, env[:deadline]}
  defp placing_entry(_env), do: {:placing}

  defp guarded_send(_tool, _args, _intent, %{proposal_only: true} = env)
       when not is_map_key(env, :session_token) or not is_binary(env.session_token),
       do: {:failed, %{"reason" => "proposal_session_changed", "not_sent" => true}}

  defp guarded_send(tool, args, intent, env) do
    cond do
      Lease.check(env[:lease]) != :ok ->
        {:failed, %{"reason" => "turn_deadline", "not_sent" => true}}

      is_integer(env[:deadline]) and System.monotonic_time(:millisecond) >= env.deadline ->
        {:failed, %{"reason" => "ask_timeout", "not_sent" => true}}

      true ->
        send_order(tool, args, intent, env)
    end
  end

  defp order_outcome({:placed, response}, args, _intent, %{proposal_only: true}),
    do: ProposalEvidence.placement(response, args)

  defp order_outcome(classified, _args, intent, env),
    do: awaiting_owner(classified, intent, env.customer_approval_required)

  defp send_order(tool, args, intent, env) do
    env.port
    |> Port.call(
      tool,
      ProposalSession.place_args(args, env[:session_token], env[:deadline]),
      env.timeout
    )
    |> classify(tool)
    |> order_outcome(args, intent, env)
  end

  # A place the review marked `customer_approval_required` reaches Robinhood
  # as a proposal for the owner, not as an order.
  defp awaiting_owner({:placed, response}, %Intent{kind: kind}, true)
       when kind not in [:cancel, :decline],
       do: {:pending_approval, response}

  defp awaiting_owner(classified, _intent, required) when is_boolean(required), do: classified

  # The order tool for `intent`, only if it is `:write` for this session.
  defp permitted_call(intent, env) do
    with {:ok, tool, _args} = call <- call_for(intent, env.account),
         :ok <- Catalog.permit(env.catalog, tool, :write),
         do: call
  end

  defp call_for(%Intent{kind: :cancel} = intent, account),
    do: {:ok, "cancel_equity_order", Review.order_args(intent, account)}

  defp call_for(%Intent{kind: :decline, order_id: approval_id}, account),
    do:
      {:ok, "decline_trade_approval",
       %{"account_number" => account, "approval_id" => approval_id}}

  defp call_for(%Intent{kind: kind} = intent, account) do
    if Review.equity?(intent) do
      args = equity_args(intent, account)
      {:ok, "place_equity_order", args}
    else
      {:error, {:no_adapter, kind}}
    end
  end

  defp journal(group_id, entry, journal) do
    Journal.append_to_group(group_id, entry, journal, :infinity)
  catch
    :exit, reason -> {:error, {:journal_down, reason}}
  end

  @doc false
  # Public for the classification tests; `run/4` is the only caller in lib.
  @spec classify({:ok, map()} | {:error, term()}, String.t()) :: {status(), map()}
  def classify({:ok, %{is_error: false, content: content}}, tool),
    do: {:placed, %{"tool" => tool, "is_error" => false, "content" => content}}

  def classify({:ok, %{is_error: true, content: content}}, tool),
    do: {:failed, %{"tool" => tool, "is_error" => true, "content" => content}}

  def classify({:error, %{"code" => code} = error}, tool) when code in @failed_codes,
    do: {:failed, %{"tool" => tool, "error" => error}}

  def classify({:error, %{"code" => code} = error}, tool) when is_integer(code),
    do: {:unknown, %{"tool" => tool, "error" => error}}

  def classify({:error, reason}, tool) do
    if not_sent?(reason),
      do: {:failed, %{"tool" => tool, "not_sent" => true, "error" => text(reason)}},
      else: {:unknown, %{"tool" => tool, "error" => text(reason)}}
  end

  def classify(other, tool), do: {:unknown, %{"tool" => tool, "error" => text(other)}}

  # The reason can hold any term the client or the network produced; a
  # struct's Inspect implementation must not run in the executor.
  defp text(term), do: inspect(term, structs: false)

  # Refusals `Raxol.MCP.Client` and its HTTP transport return before a
  # request is written: the client not ready or never connected, a full
  # queue, the spend gate, the breaker, the target policy, a bad spec.
  # `{:noproc, _}`: the client was already gone when the call was made
  # (`GenServer.call/3` exits `{:noproc, {GenServer, :call, _}}`), so no
  # request was written.
  defp not_sent?(reason) when reason in [:proposal_session_changed, :ask_timeout, :turn_deadline],
    do: true

  defp not_sent?({:port_down, {:noproc, _call}}), do: true
  defp not_sent?({:not_ready, _status}), do: true
  defp not_sent?({:connect_failed, _reason}), do: true
  defp not_sent?({:blocked, _reason}), do: true
  defp not_sent?({:invalid_spec, _spec}), do: true
  defp not_sent?({:unknown_price, _tool}), do: true

  defp not_sent?(reason),
    do: reason in [:busy, :unmetered_call, :breaker_open, :dns_failed, :no_http_client]

  @doc false
  @spec equity_args(Intent.t(), String.t()) :: map()
  def equity_args(intent, account),
    do: Map.put(Review.order_args(intent, account), "ref_id", ref_id(intent.id))

  @doc """
  The `ref_id` sent with a place: a version-8 UUID from the SHA-256 of the
  intent id, so every attempt at one intent carries the same key.
  """
  @spec ref_id(String.t()) :: String.t()
  def ref_id(intent_id) when is_binary(intent_id) do
    <<a::48, _v::4, b::12, _r::2, c::62, _rest::binary>> =
      :crypto.hash(:sha256, "raxol.broker.ref_id:" <> intent_id)

    <<a::48, 8::4, b::12, 2::2, c::62>>
    |> Base.encode16(case: :lower)
    |> then(fn <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> ->
      Enum.join([p1, p2, p3, p4, p5], "-")
    end)
  end
end
