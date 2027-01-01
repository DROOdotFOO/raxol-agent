defmodule Raxol.Broker.AgentTurn.Provenance do
  @moduledoc false

  @quote_tool "get_equity_quotes"
  @external_tools ~w(
    get_sec_filing get_sec_filing_index get_sec_filing_facts get_sec_filing_facts_catalog
    get_alert_log get_alerts get_scans get_scanner_datapoints get_scanner_filter_specs
    preview_scan run_scan
  )
  @tools [@quote_tool | @external_tools]

  @type t :: {:model_turn, String.t(), [String.t()]}

  def tools, do: @tools
  def external?(tool), do: tool in @external_tools

  def start, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # The framework ReAct worker executes tools in order, in one process. Its
  # private state lives only as long as that worker and is keyed by host turn.
  def record(turn, tool) when tool in @tools do
    key = {__MODULE__, turn}
    {count, sources} = Process.get(key, {0, []})
    source = "#{tool}:#{count + 1}"
    Process.put(key, {count + 1, [source | sources]})
    source
  end

  def snapshot(turn) do
    {_count, sources} = Process.get({__MODULE__, turn}, {0, []})
    {:model_turn, turn, Enum.reverse(sources)}
  end

  def validate({:model_turn, turn, sources} = value) when is_binary(turn) and is_list(sources) do
    if Regex.match?(~r/\A[a-f0-9]{32}\z/, turn) and valid_sources?(sources, 1),
      do: {:ok, value},
      else: :error
  end

  def validate(_value), do: :error

  def untrusted?(sources), do: Enum.any?(sources, &(tool(&1) in @external_tools))

  defp valid_sources?([], _ordinal), do: true

  defp valid_sources?([source | rest], ordinal) when is_binary(source) do
    name = tool(source)
    name in @tools and source == "#{name}:#{ordinal}" and valid_sources?(rest, ordinal + 1)
  end

  defp valid_sources?(_sources, _ordinal), do: false

  defp tool(source), do: source |> String.split(":", parts: 2) |> hd()
end
