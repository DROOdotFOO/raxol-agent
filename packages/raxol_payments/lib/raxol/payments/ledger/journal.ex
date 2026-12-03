defmodule Raxol.Payments.Ledger.Journal do
  @moduledoc false

  def provision(path, history) do
    with true <- Enum.all?(history, &historical_debit?/1),
         :ok <- File.mkdir(path),
         :ok <- File.chmod(path, 0o700),
         {:ok, log} <- open_log(path) do
      id = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      try do
        :ok = :disk_log.log_terms(log, [{:ledger, 1, id} | Enum.map(history, &{:spend, &1, nil})])
        :ok = :disk_log.sync(log)
        {:ok, id}
      after
        :disk_log.close(log)
      end
    else
      false -> {:error, :invalid_history}
      error -> error
    end
  end

  def open(path, id, replay) when is_binary(path) and is_binary(id) do
    with {:ok, %{type: :directory, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o077) == 0,
         {:ok, %{type: :regular}} <- File.lstat(file(path)),
         {:ok, log} <- open_log(path) do
      restore(log, id, replay)
    else
      _ -> {:error, :ledger_history_unavailable}
    end
  end

  def open(_, _, _), do: {:error, :ledger_history_unavailable}

  def append!(nil, _), do: :ok

  def append!(log, event) do
    :ok = :disk_log.log(log, event)
    :ok = :disk_log.sync(log)
  end

  defp restore(log, id, replay) do
    case :disk_log.chunk(log, :start) do
      {next, [{:ledger, 1, ^id} | events]} ->
        Enum.each(events, replay)
        restore_events(log, next, replay)
        {:ok, log}

      _ ->
        :disk_log.close(log)
        {:error, :ledger_history_unavailable}
    end
  end

  defp restore_events(log, next, replay) do
    case :disk_log.chunk(log, next) do
      :eof ->
        :ok

      {next, events} when is_list(events) ->
        Enum.each(events, replay)
        restore_events(log, next, replay)

      _ ->
        raise "ledger history unavailable"
    end
  end

  defp open_log(path) do
    # Give a given path one owner within this VM. The same journal must never be
    # opened for writing by multiple nodes or independent VMs.
    name = {:payments_ledger, Path.expand(path)}

    :global.trans(
      {{__MODULE__, name}, self()},
      fn ->
        case :disk_log.info(name) do
          {:error, :no_such_log} ->
            :disk_log.open(
              name: name,
              file: file(path) |> String.to_charlist(),
              type: :halt,
              format: :internal,
              repair: false
            )

          _ ->
            {:error, :ledger_already_open}
        end
      end,
      [node()]
    )
  end

  defp file(path), do: Path.join(path, "spend.log")

  defp historical_debit?(%{
         agent_id: _,
         amount: %Decimal{coef: coef} = amount,
         currency: currency,
         timestamp_ms: timestamp,
         metadata: metadata
       })
       when is_integer(coef) and is_binary(currency) and is_integer(timestamp) and
              is_map(metadata),
       do: Decimal.compare(amount, 0) == :gt

  defp historical_debit?(_), do: false
end
