defmodule Raxol.Agent.StreamDeadlineTest do
  use ExUnit.Case, async: true

  alias Raxol.Agent.Backend.Mock
  alias Raxol.Agent.Stream, as: AgentStream

  defmodule Held do
    use Raxol.Agent.Action,
      name: "held",
      description: "Wait for the test",
      schema: [input: []]

    @impl true
    def run(_params, %{test: test} = context) do
      send(test, {:held, self(), Map.get(context, :batch)})
      receive do: (:proceed -> {:ok, %{done: true}})
    end
  end

  @call %{"id" => "one", "name" => "held", "arguments" => %{}}
  @wait 5_000

  defp react(context, opts \\ []) do
    AgentStream.react(
      "Hold.",
      Keyword.merge(
        [
          backend: Mock,
          backend_opts: [tool_calls: [@call], response: "done"],
          actions: [Held],
          context: Map.put(context, :test, self())
        ],
        opts
      )
    )
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  test "closing the stream stops a worker that is still inside a tool" do
    worker =
      Enum.find_value(react(%{}), fn
        {:tool_use, %{name: "held"}} ->
          assert_receive {:held, worker, nil}, @wait
          worker

        _event ->
          nil
      end)

    assert is_pid(worker)
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, @wait
  end

  test "a deadline that has passed ends the turn before any model call" do
    test = self()
    Process.flag(:trap_exit, true)

    stream =
      react(%{completion_observer: &send(test, {:attempt, &1})},
        deadline: deadline(0),
        backend_opts: [
          tool_calls_fn: fn ->
            send(test, :model_called)
            [@call]
          end
        ]
      )

    assert_receive {:EXIT, _worker, :normal}, @wait
    assert [{:error, :timeout}] = Enum.to_list(stream)
    refute_received :model_called
    refute_received {:attempt, _event}
    refute_received {:held, _worker, _batch}
  end

  test "a deadline reached during a tool ends the stream and stops the worker" do
    stream = react(%{}, deadline: deadline(1_000))
    assert_receive {:held, worker, nil}, @wait
    ref = Process.monitor(worker)

    assert {:error, :timeout} = stream |> Enum.to_list() |> List.last()
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, @wait
  end

  test "each model attempt is observed once and a batch hook sees the requested calls" do
    observed = self()

    context = %{
      completion_observer: &send(observed, {:attempt, &1}),
      tool_batch_context: fn context, calls -> Map.put(context, :batch, length(calls)) end
    }

    stream = react(context, max_iterations: 1)
    assert_receive {:held, worker, 1}, @wait
    send(worker, :proceed)

    assert {:error, :max_iterations_reached} = stream |> Enum.to_list() |> List.last()
    assert_received {:attempt, :started}
    assert_received {:attempt, {:finished, %{model: "mock-1", usage: %{input_tokens: _}}}}
    refute_received {:attempt, _event}
  end
end
