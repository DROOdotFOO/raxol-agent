defmodule Raxol.Broker.HostedReadsTest do
  use ExUnit.Case, async: true

  alias Raxol.Broker.MCP.HostedReads
  alias Raxol.Broker.Tools.Catalog

  @tool "get_equity_quotes"
  @notification %{"jsonrpc" => "2.0", "method" => "notifications/message", "params" => %{}}

  test "one complete JSON or SSE reply authorizes a read despite unrelated notifications" do
    for mode <- [:json, :sse] do
      {exchange, mode_state} = fixture()
      Agent.update(mode_state, fn _ -> mode end)
      assert {:ok, response} = invoke(exchange, HostedReads.list_args())
      scope = scope(response)
      assert {:ok, _response} = invoke(exchange, HostedReads.read_args(%{}, scope))
      assert_receive :read_sent
    end
  end

  test "ambiguous or incomplete listings refuse advertisement and outbound reads" do
    for mode <- [
          :conflict,
          :split_error,
          :both,
          :duplicate,
          :duplicate_field,
          :cursor,
          :wrong_id,
          :wrong_session
        ] do
      {exchange, mode_state} = fixture()
      assert {:ok, response} = invoke(exchange, HostedReads.list_args())
      scope = scope(response)
      Agent.update(mode_state, fn _ -> mode end)
      assert {:error, :hosted_read_refused} = invoke(exchange, HostedReads.list_args())
      assert {:error, :hosted_read_refused} = invoke(exchange, HostedReads.read_args(%{}, scope))
      refute_received :read_sent
    end
  end

  defp fixture do
    test = self()
    {:ok, mode} = Agent.start_link(fn -> :json end)

    serve = fn _target, request, _bounds ->
      case Jason.decode!(IO.iodata_to_binary(request.body)) do
        %{"method" => "tools/list", "id" => id} ->
          listed(id, Agent.get(mode, & &1))

        %{"method" => "tools/call"} ->
          send(test, :read_sent)
          {:ok, :read_result}

        %{"method" => "initialize"} ->
          {:ok, :initialized}
      end
    end

    exchange = HostedReads.wrap([exchange: serve], HostedReads.new())[:exchange]
    assert {:ok, :initialized} = exchange.(:target, %{body: ~s({"method":"initialize"})}, [])
    {exchange, mode}
  end

  defp listed(id, mode) do
    tool = Enum.find(Catalog.recorded_tools(), &(&1["name"] == @tool))
    result = %{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => [tool]}}
    fixture_response(mode, result, tool)
  end

  defp fixture_response(:json, result, _tool), do: response(result)
  defp fixture_response(:sse, result, _tool), do: sse([@notification, result])

  defp fixture_response(:conflict, result, _tool),
    do: sse([result, put_in(result, ["result", "tools"], [])])

  defp fixture_response(:split_error, %{"id" => id} = result, _tool),
    do: sse([result, %{"jsonrpc" => "2.0", "id" => id, "error" => error()}])

  defp fixture_response(:both, result, _tool), do: response(Map.put(result, "error", error()))

  defp fixture_response(:duplicate, result, tool),
    do: response(put_in(result, ["result", "tools"], [tool, tool]))

  defp fixture_response(:duplicate_field, result, _tool) do
    {:ok, wire} = response(result)
    {:ok, %{wire | body: ~s({"result":{"tools":[]},) <> String.trim_leading(wire.body, "{")}}
  end

  defp fixture_response(:cursor, result, _tool),
    do: response(put_in(result, ["result", "nextCursor"], "more"))

  defp fixture_response(:wrong_id, result, _tool), do: response(%{result | "id" => "other"})

  defp fixture_response(:wrong_session, result, _tool),
    do: response(result, [{"mcp-session-id", "other"}])

  defp error, do: %{"code" => -32_600, "message" => "Fixture refusal"}

  defp response(body, headers \\ []) do
    {:ok,
     %{
       status: 200,
       headers: [{"content-type", "application/json"} | headers],
       body: Jason.encode!(body)
     }}
  end

  defp sse(messages) do
    body = Enum.map_join(messages, fn item -> "data: " <> Jason.encode!(item) <> "\n\n" end)
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp invoke(exchange, args) do
    rpc = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => @tool, "arguments" => args}
    }

    exchange.(:target, %{headers: [{"mcp-session-id", "fixture"}], body: Jason.encode!(rpc)}, [])
  end

  defp scope(response) do
    %{"result" => %{"content" => [%{"text" => text}]}} = Jason.decode!(response.body)
    %{"scope" => scope, "names" => [@tool]} = Jason.decode!(text)
    scope
  end
end
