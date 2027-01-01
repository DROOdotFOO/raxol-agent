defmodule Raxol.Payments.Xochi.Capabilities.PrivateCache do
  @moduledoc false

  @limit 64
  @copies [:ok, :failed]

  @type key :: {:private, <<_::256>>}
  @type state :: :ok | :failed | :unavailable
  @type entry :: {state(), map(), integer()}
  @type slot :: {:ets.table(), key(), reference() | nil}

  @doc "Identify the effective request, including credentials, headers and steps."
  @spec key(Req.Request.t()) :: key()
  def key(%Req.Request{} = req),
    do: {:private, :crypto.hash(:sha256, :erlang.term_to_binary(req, [:deterministic]))}

  @spec fetch(:ets.table(), key()) :: {reference() | nil, entry() | :miss}
  def fetch(table, key) do
    case :ets.lookup(table, key) do
      [{^key, revision, entry}] -> {revision, entry}
      [] -> {nil, :miss}
    end
  rescue
    ArgumentError -> {nil, :miss}
  end

  @spec fresh(entry() | :miss, {integer(), integer(), integer()}) ::
          {:ok, map()} | {:parked, map()} | :stale
  def fresh({:ok, caps, at}, {ttl, _failure_ttl, now}) when now - at < ttl, do: {:ok, caps}

  def fresh({state, caps, at}, {_ttl, failure_ttl, now})
      when state in [:failed, :unavailable] and now - at < failure_ttl,
      do: {:parked, caps}

  def fresh(_entry, _ttls), do: :stale

  @doc "The last live document held, whether fresh, expired or parked behind a failure."
  @spec copy(entry() | :miss) :: {:ok, map()} | :none
  def copy({state, caps, _at}) when state in @copies, do: {:ok, caps}
  def copy(_entry), do: :none

  @doc "Write only over the revision the caller read, so a late result cannot replace a newer one."
  @spec put(slot(), state(), map()) :: boolean()
  def put({table, key, nil}, state, caps) do
    prune(table, state in @copies)
    :ets.insert_new(table, {key, make_ref(), entry(state, caps)})
  rescue
    ArgumentError -> false
  end

  def put({table, key, revision}, state, caps) do
    next = if state == :ok, do: make_ref(), else: revision

    :ets.select_replace(table, [
      {{:"$1", revision, :_}, [{:"=:=", :"$1", {:const, key}}],
       [{{:"$1", {:const, next}, {:const, entry(state, caps)}}}]}
    ]) == 1
  rescue
    ArgumentError -> false
  end

  @doc "Drop the row the caller read and leave one written since."
  @spec delete(slot()) :: :ok
  def delete({_table, _key, nil}), do: :ok

  def delete({table, key, revision}) do
    :ets.select_delete(table, [{{:"$1", revision, :_}, [{:"=:=", :"$1", {:const, key}}], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp entry(state, caps), do: {state, caps, System.monotonic_time(:millisecond)}

  # A request that differs on every call never finds its row again. Copies
  # and parked failures are bounded apart, so failing callers cannot push out
  # a copy another caller needs in the same outage.
  defp prune(table, copies?) do
    table
    |> :ets.select([{{{:private, :"$1"}, :_, {:"$2", :_, :"$3"}}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.filter(fn {_digest, state, _at} -> state in @copies == copies? end)
    |> Enum.sort_by(&elem(&1, 2), :desc)
    |> Enum.drop(@limit - 1)
    |> Enum.each(fn {digest, _state, _at} -> :ets.delete(table, {:private, digest}) end)
  end
end
