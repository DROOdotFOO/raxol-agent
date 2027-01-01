defmodule Raxol.Payments.Xochi.Capabilities.PrivateCache do
  @moduledoc false

  @limit 64

  @type key :: {:private, <<_::256>>}
  @type entry :: {:ok | :failed, map(), integer()}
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

  @spec fresh(entry() | :miss, {integer(), integer(), integer()}) :: {:ok, map()} | :stale
  def fresh({:ok, caps, at}, {ttl, _failure_ttl, now}) when now - at < ttl, do: {:ok, caps}

  def fresh({:failed, caps, at}, {_ttl, failure_ttl, now}) when now - at < failure_ttl,
    do: {:ok, caps}

  def fresh(_entry, _ttls), do: :stale

  @doc "Write only over the revision the caller read, so a late result cannot replace a newer one."
  @spec put(slot(), :ok | :failed, map()) :: boolean()
  def put({table, key, nil}, state, caps) do
    prune(table)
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

  @spec delete(:ets.table(), key()) :: :ok
  def delete(table, key) do
    :ets.delete(table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp entry(state, caps), do: {state, caps, System.monotonic_time(:millisecond)}

  # A request that differs on every call never finds its copy again.
  defp prune(table) do
    held =
      :ets.select(table, [{{{:private, :"$1"}, :_, {:_, :_, :"$2"}}, [], [{{:"$1", :"$2"}}]}])

    held
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.drop(@limit - 1)
    |> Enum.each(fn {digest, _at} -> :ets.delete(table, {:private, digest}) end)
  end
end
