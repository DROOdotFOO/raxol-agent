defmodule Raxol.Broker.AgentTurn do
  @moduledoc """
  Runs one fresh Agent ReAct turn with catalogued market and research reads and
  the guarded equity proposal Action. The host binds the read client,
  executor, account and logical order ID. Pass a new prompt for each turn.
  """

  alias Raxol.Agent.Action.ToolConverter
  alias Raxol.Agent.Backend.{HTTP, Lumo}
  alias Raxol.Agent.{Stream, ToolPolicy}
  alias Raxol.Broker.Actions.ProposeEquity
  alias Raxol.Broker.AgentTurn.{Lease, Meter, Provenance, Reads}
  alias Raxol.Broker.MCP.Client

  @default_timeout 120_000

  @doc """
  Collect the ordinary Agent stream events for a single turn.

  The binding contains `:client`, `:executor`, `:account_number` and
  `:intent_id`. Options select an explicit framework backend, backend
  options, a system prompt, the maximum iteration count and a tool deadline
  in milliseconds. Use `:meter` to record usage for the Broker dashboard.
  """
  @spec run(String.t(), map(), keyword()) :: [term()]
  def run(prompt, %{client: client, executor: _, account_number: _, intent_id: _} = binding, opts)
      when is_binary(prompt) do
    stream_opts = Keyword.take(opts, [:backend, :backend_opts, :system_prompt, :max_iterations])

    with :ok <- backend_supported(stream_opts),
         {:ok, deadline} <- turn_deadline(opts),
         {:ok, live} <- available_reads(client, deadline) do
      run_framework(prompt, binding, live, stream_opts, opts[:meter], deadline)
    else
      {:error, reason} -> [{:error, reason}]
    end
  end

  defp turn_deadline(opts) do
    case Keyword.get(opts, :timeout, @default_timeout) do
      timeout when is_integer(timeout) and timeout > 0 ->
        {:ok, System.monotonic_time(:millisecond) + min(timeout, @default_timeout)}

      _ ->
        {:error, :timeout}
    end
  end

  defp backend_supported(opts) do
    case opts[:backend] do
      HTTP ->
        if HTTP.framework_tools?(opts[:backend_opts] || []),
          do: :ok,
          else: {:error, :unsupported_broker_backend}

      Lumo ->
        {:error, :unsupported_broker_backend}

      _ ->
        if Stream.native_tool_loop?(opts), do: {:error, :native_tool_loop_unsupported}, else: :ok
    end
  end

  defp available_reads(client, deadline) do
    Client.hosted_tools(client, max(deadline - System.monotonic_time(:millisecond), 0))
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :read_client_unavailable}
  end

  defp run_framework(prompt, binding, live, stream_opts, meter, deadline) do
    reads = Reads.actions(binding.client, live)
    turn = Provenance.start()
    owner = self()
    proposal = ProposeEquity.__action_meta__().name
    names = Enum.map(reads, & &1.name)
    Meter.open(meter, turn)

    context = %{
      broker_proposal: Map.take(binding, [:executor, :account_number, :intent_id]),
      broker_turn: turn,
      broker_turn_owner: owner,
      broker_turn_deadline: deadline,
      tool_authorizer: authorize(proposal, names),
      tool_batch_context: fn context, calls ->
        Map.put(
          context,
          :broker_read_batch,
          Enum.any?(calls, &(ToolConverter.call_name(&1) in names))
        )
      end,
      completion_observer: &Meter.observe(meter, turn, &1)
    }

    try do
      prompt
      |> Stream.react(
        stream_opts ++ [actions: [ProposeEquity | reads], context: context, deadline: deadline]
      )
      |> Enum.to_list()
    after
      # The stream cleanup has stopped its worker. Only an outstanding completion
      # receipt can turn a cancellation into one call with unknown usage.
      Meter.close(meter, turn)
    end
  end

  defp authorize(proposal, names) do
    permitted = ToolPolicy.allowlist([proposal | names])

    fn action, params, context ->
      lease = {context.broker_turn_owner, self(), context.broker_turn_deadline}

      cond do
        Lease.check(lease) != :ok ->
          {:deny, :turn_deadline}

        action == ProposeEquity and context.broker_read_batch ->
          {:deny, :retry_after_read_results}

        true ->
          permitted.(action, params, context)
      end
    end
  end
end
