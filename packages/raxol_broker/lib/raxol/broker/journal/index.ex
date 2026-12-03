defmodule Raxol.Broker.Journal.Index do
  @moduledoc false

  # The journal's query table, named after the server. Keys:
  #
  #   :status                        what recovery found
  #   {:order, at_us, group_id}      a counted order's recorded notional
  #   {:fill, at_us, offset}         a fill's realized P&L
  #   {:intent_placing, intent_id}   the group that placed it without failing
  #
  #   {:emit, intent_id}            a pending intent and its strategy
  #   {:strategy, strategy_id}      an active strategy spec
  #
  # Only recorded notionals are read, never recomputed, so the live index
  # and the one rebuilt on start agree.

  alias Raxol.Broker.Executor.ProposalEvidence
  alias Raxol.Broker.Journal.Groups

  @minute_us 60_000_000

  @type table :: atom()

  @spec new(atom()) :: table()
  def new(name),
    do: :ets.new(name, [:named_table, :ordered_set, :protected, read_concurrency: true])

  @spec put_status(table(), term()) :: true
  def put_status(table, status), do: :ets.insert(table, {:status, status})

  @spec status(table()) :: {:ok, term()} | :error
  def status(table) do
    case :ets.lookup(table, :status) do
      [{:status, status}] -> {:ok, status}
      [] -> :error
    end
  end

  @doc "Sum of `tag` (`:order` or `:fill`) values at or after `from_us`."
  @spec sum(table(), :order | :fill, integer()) :: Decimal.t()
  def sum(table, tag, from_us) do
    table
    |> :ets.select([{{{tag, :"$1", :_}, :"$2"}, [{:>=, :"$1", from_us}], [:"$2"]}])
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  @doc "Counted orders in the 60 seconds ending at `to_us` (exclusive start)."
  @spec orders_last_minute(table(), integer()) :: non_neg_integer()
  def orders_last_minute(table, to_us) do
    from = to_us - @minute_us
    spec = [{{{:order, :"$1", :_}, :_}, [{:>, :"$1", from}, {:"=<", :"$1", to_us}], [true]}]
    :ets.select_count(table, spec)
  end

  @spec proposal_binding(table(), String.t()) :: String.t() | nil
  def proposal_binding(table, id) do
    case :ets.lookup(table, {:proposal_binding, id}) do
      [{_, fingerprint}] -> fingerprint
      [] -> nil
    end
  end

  @spec ordinary_owner?(table(), String.t()) :: boolean()
  def ordinary_owner?(table, id), do: :ets.member(table, {:ordinary_owner, id})

  @spec remember_ordinary(table(), String.t(), map()) :: :ok
  def remember_ordinary(table, id, placing) do
    unless placing["proposal_only"] == true, do: :ets.insert(table, {{:ordinary_owner, id}, true})
    :ok
  end

  @spec confirmed_proposal(table(), String.t()) :: true
  def confirmed_proposal(table, group_id),
    do: :ets.insert(table, {{:proposal_resolution, group_id}, "placed"})

  @spec proposal_resolution(table(), String.t()) :: String.t() | nil
  def proposal_resolution(table, group_id) do
    case :ets.lookup(table, {:proposal_resolution, group_id}) do
      [{_, resolution}] -> resolution
      [] -> nil
    end
  end

  @spec intent_placing(table(), String.t()) :: String.t() | nil
  def intent_placing(table, intent_id) do
    case :ets.lookup(table, {:intent_placing, intent_id}) do
      [{_key, group_id}] -> group_id
      [] -> nil
    end
  end

  @spec pending_emissions(table(), String.t()) :: [{map(), term()}]
  def pending_emissions(table, strategy_id) do
    match =
      {{{:emit, :_}, :"$1", :"$2", :"$3", :"$4"}, [{:==, :"$2", {:const, strategy_id}}],
       [{{:"$1", {{:"$3", :"$4"}}}}]}

    table |> :ets.select([match]) |> ordered_values()
  end

  @spec strategies(table()) :: [map()]
  def strategies(table) do
    table
    |> :ets.select([{{{:strategy, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> ordered_values()
  end

  defp ordered_values(entries),
    do: entries |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))

  # Events are indexed in journal order, so a later record wins. Each entry
  # carries a monotonic sequence number for ordered listings.
  @spec event(table(), map()) :: true
  def event(table, %{"kind" => "broker", "type" => "intent", "intent" => %{"id" => id}})
      when is_binary(id) do
    if is_nil(proposal_binding(table, id)), do: remember_ordinary(table, id, %{})
    true
  end

  def event(table, %{"kind" => "broker", "type" => "emit"} = record) do
    case record do
      %{"intent" => %{"id" => id} = intent, "strategy_id" => strategy}
      when is_binary(id) and is_binary(strategy) ->
        :ets.insert(table, {{:emit, id}, seq(), strategy, intent, record["at"]})

      _malformed ->
        true
    end
  end

  def event(table, %{"kind" => "broker", "type" => "dispatch", "intent_id" => id})
      when is_binary(id),
      do: :ets.delete(table, {:emit, id})

  def event(
        table,
        %{"kind" => "broker", "type" => "strategy", "strategy_id" => id} = record
      )
      when is_binary(id) do
    case record do
      %{"action" => "add", "spec" => %{"id" => ^id} = spec} ->
        :ets.insert(table, {{:strategy, id}, seq(), spec})

      %{"action" => "stop"} ->
        :ets.delete(table, {:strategy, id})

      _malformed ->
        true
    end
  end

  def event(table, %{"kind" => "broker", "type" => "mode"} = record) do
    if is_binary(record["halt_id"]), do: :ets.insert(table, {:halt_incomplete, record["halt_id"]})
    if record["mode"] == "armed", do: :ets.delete(table, {:pause, :drawdown_halt})
    :ets.insert(table, [{:mode, record}, {:arm_generation, make_ref()}])
  end

  def event(table, %{
        "kind" => "broker",
        "type" => "halt",
        "reason" => "kill",
        "complete" => true,
        "halt_id" => id
      })
      when is_binary(id) do
    :ets.delete_object(table, {:halt_incomplete, id})
    true
  end

  def event(table, %{"kind" => "broker", "type" => "halt", "reason" => "drawdown_halt"}),
    do: :ets.insert(table, {{:pause, :drawdown_halt}, true})

  def event(table, %{"kind" => "broker", "type" => "halt", "reason" => "dead_man_pause"}),
    do: :ets.insert(table, {{:pause, :dead_man}, true})

  def event(table, %{"kind" => "broker", "type" => "halt", "reason" => "dead_man_resume"}),
    do: :ets.delete(table, {:pause, :dead_man})

  def event(table, %{
        "kind" => "broker",
        "type" => "reconcile_issue",
        "group_id" => id,
        "reason" => "ambiguous_approval_identity"
      }) do
    key = {:unresolved, id}

    case :ets.lookup(table, key) do
      [{^key, entry}] ->
        :ets.insert(
          table,
          {key, Map.put(entry, "reconcile_issue", "ambiguous_approval_identity")}
        )

      _ ->
        true
    end
  end

  def event(table, %{
        "kind" => "broker",
        "type" => "proposal_binding",
        "intent_id" => id,
        "fingerprint" => fingerprint
      })
      when is_binary(id) and is_binary(fingerprint),
      do: :ets.insert_new(table, {{:proposal_binding, id}, fingerprint})

  def event(table, %{"kind" => "broker", "type" => "resolve", "group_id" => id} = record) do
    if resolution_allowed?(table, record) do
      case :ets.take(table, {:unresolved, id}) do
        [{_, entry}] -> resolve(table, id, entry, record["resolution"])
        [] -> :ok
      end
    else
      :ok
    end
  end

  def event(_table, _record), do: true

  @spec resolution_allowed?(table(), map()) :: boolean()
  def resolution_allowed?(table, %{"group_id" => id} = record) do
    case :ets.lookup(table, {:unresolved, id}) do
      [{_, %{"proposal_only" => true, "approval_id" => approval, "proposal_args" => args}}] ->
        ProposalEvidence.resolution?(record, approval, args)

      _ ->
        true
    end
  end

  @spec proposal_decision(table(), {tuple(), map()}) :: map()
  def proposal_decision(table, {_key, %{"group_id" => id} = decision}) do
    case {proposal_resolution(table, id), :ets.lookup(table, {:unresolved, id})} do
      {resolution, _} when is_binary(resolution) ->
        Map.put(decision, "outcome", resolution)

      {nil, [{_, %{"proposal_only" => true, "status" => status}}]} ->
        Map.put(decision, "outcome", status)

      _ ->
        decision
    end
  end

  defp resolve(table, id, %{"intent_id" => intent_id} = entry, resolution) do
    cond do
      resolution in ~w(approved placed declined expired) and
          entry["proposal_only"] == true ->
        :ets.insert(table, {{:proposal_resolution, id}, resolution})

        if resolution in ~w(declined expired), do: uncount(table, id, entry), else: :ok

      resolution in ~w(absent declined expired) ->
        failed(table, intent_id, id, entry)

      true ->
        :ok
    end
  end

  defp seq, do: System.unique_integer([:monotonic])

  @doc "Count a `placing` record written live for group `id`."
  @spec placed(table(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def placed(table, intent_id, id, placing) do
    remember_ordinary(table, intent_id, placing)
    :ets.insert(table, {{:intent_placing, intent_id}, id})
    count(table, id, placing)
  end

  @doc "Uncount a group whose order failed, freeing its intent for a retry."
  @spec failed(table(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def failed(table, intent_id, id, %{"at" => at}) do
    :ets.delete_object(table, {{:intent_placing, intent_id}, id})
    uncount(table, id, %{"at" => at})
  end

  defp uncount(table, id, %{"at" => at}) do
    with {:ok, us} <- parse_us(at, {:unindexable_group, id, :at}) do
      :ets.delete(table, {:order, us, id})
      :ok
    end
  end

  @spec put_fill(table(), integer(), term(), Decimal.t()) :: true
  def put_fill(table, at_us, offset, pnl), do: :ets.insert(table, {{:fill, at_us, offset}, pnl})

  @doc "Rebuild the index from the groups and fill records read on start."
  @spec build(table(), [Groups.t()], [map()]) :: :ok | {:error, term()}
  def build(table, groups, fills) do
    with :ok <- each(Enum.filter(groups, &Groups.counts?/1), &count(table, &1.id, &1.placing)),
         :ok <- each(groups, &index_intent(table, &1)),
         do: each(fills, &index_fill(table, &1))
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp index_intent(_table, %Groups{placing: nil}), do: :ok

  defp index_intent(table, %Groups{
         order: %{"status" => "failed"},
         intent: %{"id" => id},
         placing: placing
       }),
       do: remember_ordinary(table, id, placing)

  defp index_intent(table, %Groups{intent: %{"id" => intent_id}, id: id, placing: placing})
       when is_binary(intent_id) do
    remember_ordinary(table, intent_id, placing)
    :ets.insert(table, {{:intent_placing, intent_id}, id})
    :ok
  end

  defp index_intent(_table, %Groups{id: id}), do: {:error, {:unindexable_group, id, :intent}}

  defp index_fill(table, record) do
    unindexable = {:unindexable_fill, record["id"]}

    with %{"id" => offset, "at" => at, "fill" => %{"realized_pnl" => pnl}} <- record,
         {:ok, pnl} <- parse_decimal(pnl, unindexable),
         {:ok, us} <- parse_us(at, unindexable) do
      put_fill(table, us, offset, pnl)
      :ok
    else
      {:error, _} = error -> error
      _malformed -> {:error, unindexable}
    end
  end

  # An order counts at its `placing` record's time and recorded notional; a
  # cancel records none and never counts.
  defp count(_table, _id, %{"notional" => nil}), do: :ok

  defp count(table, id, %{"notional" => notional, "at" => at}) do
    with {:ok, notional} <- parse_decimal(notional, {:unindexable_group, id, :notional}),
         {:ok, us} <- parse_us(at, {:unindexable_group, id, :at}) do
      :ets.insert(table, {{:order, us, id}, notional})
      :ok
    end
  end

  defp count(_table, id, _placing), do: {:error, {:unindexable_group, id, :placing}}

  @spec to_us(DateTime.t()) :: integer()
  def to_us(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  defp parse_us(at, error) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, datetime, _offset} -> {:ok, to_us(datetime)}
      {:error, _} -> {:error, error}
    end
  end

  defp parse_us(_at, error), do: {:error, error}

  defp parse_decimal(value, error) when is_binary(value) do
    case Decimal.parse(value) do
      {%Decimal{} = decimal, ""} -> {:ok, decimal}
      _ -> {:error, error}
    end
  end

  defp parse_decimal(_value, error), do: {:error, error}
end
