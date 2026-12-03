defmodule Raxol.Broker.JournalReports do
  @moduledoc false

  alias Raxol.Agent.Journal.FileStore
  alias Raxol.Agent.Journal.FileStore.Writer
  alias Raxol.Broker.{Journal, Redact}

  @filter __MODULE__
  @admission_timeout 5_000
  @own_fields [:pid, :registered_name, :initial_call, :message_queue_len]

  def install! do
    case :logger.add_primary_filter(@filter, {&__MODULE__.filter/2, nil}) do
      :ok -> :ok
      {:error, {:already_exist, @filter}} -> :ok
    end
  end

  def open_store(session, opts) do
    Process.put(@filter, :opening_writer)

    with {:ok, handle} <- FileStore.open(session, opts),
         :ok <- mark_writer(handle.writer) do
      {:ok, handle}
    end
  after
    Process.delete(@filter)
  end

  # Broker recovery, verify and status use FileStore's local-PID flush.
  # A global registration can resolve outside that supported boundary.
  defp mark_writer(pid) when node(pid) != node(), do: {:error, :remote_writer_unsupported}

  defp mark_writer(pid) do
    # Mark the Writer before the Journal sends it any records, including
    # when FileStore.open/2 joined a Writer started by a different caller.
    deadline = System.monotonic_time(:millisecond) + @admission_timeout

    :sys.replace_state(
      pid,
      fn state ->
        # A timed-out system call can still be queued in a busy Writer.
        true = System.monotonic_time(:millisecond) < deadline

        # Confirm the installed filter from the process that will emit reports.
        {@filter, {filter, nil}} =
          :logger.get_primary_config().filters |> List.keyfind(@filter, 0)

        true = filter == (&__MODULE__.filter/2)
        Process.put(@filter, :writer)
        state
      end,
      @admission_timeout
    )

    :ok
  catch
    _, _reason -> {:error, :writer_report_protection_unconfirmed}
  end

  @doc false
  def filter(
        %{msg: {:report, %{label: {:gen_server, :terminate}} = report}, meta: %{pid: pid}} = event,
        _
      )
      when pid == self() do
    if broker_writer?() do
      safe = %{
        report
        | name: pid,
          state: :redacted,
          last_message: Redact.shape(report.last_message),
          reason: reason(report.reason),
          client_info: :undefined,
          process_label: :undefined,
          log: []
      }

      %{event | msg: {:report, safe}}
    else
      :ignore
    end
  end

  def filter(
        %{
          msg: {:report, %{label: {:proc_lib, :crash}, report: [own, _]} = report},
          meta: %{pid: pid}
        } = event,
        _
      )
      when pid == self() do
    if journal?() or broker_writer?() do
      {class, failure, _stack} = Keyword.fetch!(own, :error_info)

      safe =
        own
        |> Keyword.take(@own_fields)
        |> Keyword.put(:error_info, {class, reason(failure), []})

      %{event | msg: {:report, %{report | report: [safe, []]}}}
    else
      :ignore
    end
  end

  def filter(_, _), do: :ignore

  defp journal?, do: match?({Journal, :init, 1}, Process.get(:"$initial_call"))

  defp broker_writer? do
    match?({Writer, :init, 1}, Process.get(:"$initial_call")) and
      (Process.get(@filter) == :writer or started_by_journal?())
  end

  # Before the Writer acknowledges startup, the Journal is still waiting
  # for it. proc_lib records a registered parent by name.
  defp started_by_journal? do
    case Process.get(:"$ancestors", []) do
      [parent | _] when is_atom(parent) -> journal_parent?(Process.whereis(parent))
      [parent | _] when is_pid(parent) -> journal_parent?(parent)
      _ -> false
    end
  end

  defp journal_parent?(pid) when is_pid(pid) do
    :erlang.process_info(pid, {:dictionary, @filter}) ==
      {{:dictionary, @filter}, :opening_writer}
  end

  defp journal_parent?(_), do: false

  defp reason({:journal_writer_down, tag}) when is_atom(tag), do: {:journal_writer_down, tag}
  defp reason({:writer_stalled, ms}) when is_integer(ms), do: {:writer_stalled, ms}

  defp reason(term) do
    case Redact.collapse(term) do
      {tag, _detail} -> tag
      tag -> tag
    end
  end
end
