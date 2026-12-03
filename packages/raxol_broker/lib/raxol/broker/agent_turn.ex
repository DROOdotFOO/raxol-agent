defmodule Raxol.Broker.AgentTurn do
  @moduledoc """
  Runs one fresh Agent ReAct turn with catalogued market and research reads and
  the guarded equity proposal Action. The host binds the read client,
  executor, account and logical order ID. Pass a new prompt for each turn.
  """

  alias Raxol.Agent.{Stream, ToolPolicy}
  alias Raxol.Broker.Actions.ProposeEquity
  alias Raxol.Broker.AgentTurn.{Meter, Provenance, Reads}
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

    with false <- Stream.native_tool_loop?(stream_opts),
         {:ok, live} <- available_reads(client) do
      run_framework(prompt, binding, live, stream_opts, opts)
    else
      true -> [{:error, :native_tool_loop_unsupported}]
      {:error, reason} -> [{:error, reason}]
    end
  end

  defp available_reads(client) do
    Client.list_tools(client)
  catch
    :exit, _reason -> {:error, :read_client_unavailable}
  end

  defp run_framework(prompt, binding, live, stream_opts, opts) do
    reads = Reads.actions(binding.client, live)
    turn = Provenance.start()
    meter = Keyword.get(opts, :meter)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @default_timeout)

    context = %{
      broker_proposal: Map.take(binding, [:executor, :account_number, :intent_id]),
      broker_turn: turn,
      tool_authorizer: authorize(reads, deadline),
      tool_turn_usage_sink: &Meter.record(meter, &1)
    }

    prompt
    |> Stream.react(stream_opts ++ [actions: [ProposeEquity | reads], context: context])
    |> Enum.map(&tap(&1, fn event -> record_completion(meter, event) end))
  end

  defp record_completion(meter, {:done, info}), do: Meter.record(meter, info)

  defp record_completion(_meter, {:error, reason})
       when reason in [:max_iterations_reached, :no_backend],
       do: :ok

  defp record_completion(_meter, {:error, {:invalid_backend, _reason}}), do: :ok
  defp record_completion(meter, {:error, _reason}), do: Meter.record(meter, %{})
  defp record_completion(_meter, _event), do: :ok

  defp authorize(reads, deadline) do
    permitted =
      ToolPolicy.allowlist([ProposeEquity.__action_meta__().name | Enum.map(reads, & &1.name)])

    fn action, params, context ->
      if System.monotonic_time(:millisecond) < deadline,
        do: permitted.(action, params, context),
        else: {:deny, :turn_deadline}
    end
  end
end
