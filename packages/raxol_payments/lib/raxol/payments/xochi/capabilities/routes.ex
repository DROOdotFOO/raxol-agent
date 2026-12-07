defmodule Raxol.Payments.Xochi.Capabilities.Routes do
  @moduledoc false

  @legacy_path Path.expand("../../../../../priv/xochi/legacy_routes.json", __DIR__)
  @external_resource @legacy_path
  @legacy @legacy_path |> File.read!() |> Jason.decode!()
  @legacy_classes Map.fetch!(@legacy, "legacy_route_classes")
  @legacy_networks @legacy |> Map.fetch!("legacy_networks") |> Map.values()
  @stealth_destinations Map.fetch!(@legacy, "legacy_stealth_destinations")

  @modes ~w(public stealth shielded)
  @settlements ~w(inventory liquidate_then_pay provider_route escrow quote_through)
  @quotes ~w(firm preview none)
  @evm_asset ~r/\A0x[0-9a-fA-F]{40}\z/
  @evm_native "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

  @type endpoint :: %{
          chain_id: pos_integer() | nil,
          asset_id: String.t() | nil,
          token: String.t()
        }
  @type t :: %{
          index: non_neg_integer(),
          origin: endpoint(),
          destination: required_destination(),
          privacy_modes: [String.t()],
          settlement: String.t() | nil,
          quote: String.t(),
          execute: boolean(),
          basis: :explicit | :legacy_implied
        }
  @type required_destination :: %{
          chain_id: pos_integer() | nil,
          asset_id: String.t() | nil,
          token: String.t(),
          kind: String.t()
        }

  @spec parse(map(), boolean()) :: [t()]
  def parse(%{"spec_version" => "0.15.0", "routes" => rows} = doc, true)
      when is_list(rows) do
    parse_rows(rows, catalog(doc), explicit_conflicts(rows), &explicit/2)
  end

  def parse(%{"spec_version" => "0.14.0", "routes" => rows} = doc, _negotiated?)
      when is_list(rows) do
    parse_rows(rows, catalog(doc), MapSet.new(), &legacy/2)
  end

  def parse(_doc, _negotiated?), do: []

  @type outcome ::
          :firm_executable
          | :firm_not_executable
          | :preview_only
          | :listed_unquotable
          | :unavailable

  @spec lookup([t()], tuple(), tuple(), String.t()) :: outcome()
  def lookup(routes, {origin_chain, from_asset}, {kind, dest_chain, to_asset}, mode)
      when is_binary(from_asset) and is_binary(to_asset) do
    matches =
      Enum.filter(routes, fn %{origin: origin, destination: destination} ->
        origin.chain_id == origin_chain and asset_key(origin.asset_id) == asset_key(from_asset) and
          destination.kind == kind and destination.chain_id == dest_chain and
          asset_key(destination.asset_id) == asset_key(to_asset)
      end)

    case matches do
      [row] -> if mode in row.privacy_modes, do: outcome(row), else: :unavailable
      _ -> :unavailable
    end
  end

  def lookup(_routes, _origin, _destination, _mode), do: :unavailable

  defp outcome(%{quote: "firm", execute: true}), do: :firm_executable
  defp outcome(%{quote: "firm"}), do: :firm_not_executable
  defp outcome(%{quote: "preview"}), do: :preview_only
  defp outcome(%{quote: "none"}), do: :listed_unquotable

  defp parse_rows(rows, catalog, conflicts, eligibility) do
    rows
    |> Enum.with_index()
    |> Enum.flat_map(fn {row, index} ->
      with {:ok, base} <- base_route(row),
           {:ok, verdict} <- eligibility.(row, base),
           {:ok, origin} <- resolve(base.origin, catalog, conflicts, verdict.basis),
           {:ok, destination} <- resolve(base.destination, catalog, conflicts, verdict.basis) do
        [
          Map.merge(verdict, %{
            index: index,
            origin: origin,
            destination: destination,
            privacy_modes: base.privacy_modes
          })
        ]
      else
        :error -> []
      end
    end)
  end

  defp base_route(%{"origin" => origin, "destination" => destination, "privacy_modes" => modes})
       when is_list(modes) and modes != [] do
    with true <- Enum.all?(modes, &(&1 in @modes)) and Enum.uniq(modes) == modes,
         {:ok, origin} <- chain_endpoint(origin),
         {:ok, destination} <- destination(destination) do
      {:ok, %{origin: origin, destination: destination, privacy_modes: modes}}
    else
      _ -> :error
    end
  end

  defp base_route(_row), do: :error

  defp chain_endpoint(%{"chain_id" => id, "token" => token} = wire)
       when is_integer(id) and id > 0 and is_binary(token) and token != "",
       do: {:ok, %{chain_id: id, token: token, asset_id: wire["asset_id"]}}

  defp chain_endpoint(_endpoint), do: :error

  defp destination(%{"kind" => "zk_money", "token" => token} = wire)
       when is_binary(token) and token != "" and not is_map_key(wire, "chain_id"),
       do: {:ok, %{kind: "zk_money", chain_id: nil, token: token, asset_id: wire["asset_id"]}}

  defp destination(%{"kind" => "chain"} = wire) do
    with {:ok, endpoint} <- chain_endpoint(wire), do: {:ok, Map.put(endpoint, :kind, "chain")}
  end

  defp destination(_wire), do: :error

  defp explicit(%{"settlement" => settlement, "quote" => quote, "execute" => execute}, base)
       when settlement in @settlements and quote in @quotes and is_boolean(execute) do
    if (quote == "firm" or not execute) and public_mode?(settlement, base.privacy_modes) and
         asset?(base.origin.asset_id) and asset?(base.destination.asset_id) do
      {:ok, %{settlement: settlement, quote: quote, execute: execute, basis: :explicit}}
    else
      :error
    end
  end

  defp explicit(_row, _base), do: :error

  defp public_mode?(settlement, modes) when settlement in ~w(provider_route liquidate_then_pay),
    do: modes == ["public"]

  defp public_mode?(_settlement, _modes), do: true

  defp legacy(row, base) do
    if not expanded?(row) and Enum.any?(@legacy_classes, &legacy_class?(&1, base)) do
      {:ok, %{settlement: nil, quote: "firm", execute: true, basis: :legacy_implied}}
    else
      :error
    end
  end

  defp expanded?(%{"origin" => origin, "destination" => destination} = row) do
    Enum.any?(~w(settlement quote execute), &Map.has_key?(row, &1)) or
      Map.has_key?(origin, "asset_id") or Map.has_key?(destination, "asset_id")
  end

  defp legacy_class?(class, %{origin: origin, destination: destination, privacy_modes: modes}) do
    origin.chain_id in Map.get(class["origin_endpoints"], origin.token, []) and
      class["destination_kind"] == destination.kind and
      legacy_destination?(class, destination, origin.chain_id) and
      symbol_relation?(class["symbols"], origin.token, destination.token) and
      Enum.all?(modes, &(&1 in class["privacy_modes"])) and
      ("stealth" not in modes or destination.chain_id in @stealth_destinations)
  end

  defp legacy_destination?(class, %{kind: "zk_money", token: token}, origin_id) do
    token in class["destination_symbols"] and same_network?(origin_id, origin_id)
  end

  defp legacy_destination?(class, %{kind: "chain", chain_id: id, token: token}, origin_id) do
    id in Map.get(class["destination_endpoints"], token, []) and same_network?(id, origin_id) and
      (class["chains"] == "any" or (class["chains"] == "cross_chain" and id != origin_id))
  end

  defp symbol_relation?("any", _origin, _destination), do: true
  defp symbol_relation?("same", origin, destination), do: origin == destination
  defp symbol_relation?("different", origin, destination), do: origin != destination

  defp same_network?(id, other), do: Enum.any?(@legacy_networks, &(id in &1 and other in &1))

  defp catalog(%{"chains" => chains, "tokens" => tokens})
       when is_list(chains) and is_list(tokens) do
    chain_vms =
      for %{"chain_id" => id} = chain <- chains, is_integer(id), id > 0 do
        {id, Map.get(chain, "vm_type", "evm")}
      end

    token_rows = for %{"symbol" => symbol} = token <- tokens, do: {symbol, token}

    {Enum.group_by(chain_vms, &elem(&1, 0), &elem(&1, 1)),
     Enum.group_by(token_rows, &elem(&1, 0), &elem(&1, 1))}
  end

  defp catalog(_doc), do: {%{}, %{}}

  defp explicit_conflicts(rows) do
    ids =
      for %{"origin" => origin, "destination" => destination} <- rows,
          wire <- [origin, destination],
          {:ok, endpoint} <- [chain_endpoint(wire)],
          asset?(endpoint.asset_id),
          reduce: %{} do
        acc ->
          key = {endpoint.chain_id, endpoint.token}
          id = asset_key(endpoint.asset_id)
          Map.update(acc, key, MapSet.new([id]), &MapSet.put(&1, id))
      end

    MapSet.new(for {key, assets} <- ids, MapSet.size(assets) > 1, do: key)
  end

  defp resolve(
         %{kind: "zk_money", token: token} = endpoint,
         {_chains, tokens},
         _conflicts,
         _basis
       ) do
    if Map.has_key?(tokens, token), do: {:ok, endpoint}, else: :error
  end

  defp resolve(%{chain_id: id, token: symbol} = endpoint, {chains, tokens}, conflicts, basis) do
    with [vm] <- chains |> Map.get(id, []) |> Enum.uniq(),
         false <- MapSet.member?(conflicts, {id, symbol}),
         [{listed, native?}] <- addresses(tokens, symbol, id),
         true <- native_asset?(asset_key(listed), native?, vm),
         true <- basis == :legacy_implied or asset_key(endpoint.asset_id) == asset_key(listed) do
      {:ok, %{endpoint | asset_id: endpoint.asset_id || listed}}
    else
      _ -> :error
    end
  end

  defp addresses(tokens, symbol, id) do
    tokens
    |> Map.get(symbol, [])
    |> Enum.flat_map(fn
      %{"addresses" => addresses} = token when is_map(addresses) ->
        address = Map.get(addresses, Integer.to_string(id))
        if asset?(address), do: [{address, token["native"] == true}], else: []

      _ ->
        []
    end)
    |> Enum.uniq_by(fn {address, native?} -> {asset_key(address), native?} end)
  end

  defp native_asset?(@evm_native, true, "evm"), do: true
  defp native_asset?("native", true, vm) when vm != "evm", do: true
  defp native_asset?(asset, false, _vm), do: asset not in [@evm_native, "native"]
  defp native_asset?(_asset, _native?, _vm), do: false

  defp asset?(id), do: is_binary(id) and id != ""

  defp asset_key(id) when is_binary(id) do
    if Regex.match?(@evm_asset, id), do: String.downcase(id, :ascii), else: id
  end

  defp asset_key(id), do: id
end
