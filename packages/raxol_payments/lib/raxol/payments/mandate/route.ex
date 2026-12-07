defmodule Raxol.Payments.Mandate.Route do
  @moduledoc """
  Local RouteMandate v2 signing and validation for the offline Xochi contract.
  The signed route uses destination atomic units and decoded recipient bytes.
  """

  alias Raxol.Payments.EIP712

  @common_fields [
    {"human_wallet", "address"},
    {"agent_wallet", "address"},
    {"scopes", "string[]"},
    {"max_amount_usd", "uint256"},
    {"max_calls", "uint256"},
    {"expires_at", "uint256"},
    {"nonce", "bytes32"}
  ]
  @route_fields [
    {"origin_chain_id", "uint256"},
    {"origin_token", "address"},
    {"origin_amount", "uint256"},
    {"dest_network", "string"},
    {"dest_asset", "string"},
    {"recipient_mode", "uint8"},
    {"recipient", "bytes"},
    {"min_net_out", "uint256"},
    {"max_slippage_bps", "uint16"}
  ]
  @fields @common_fields ++ @route_fields
  @common_keys Enum.map(@common_fields, &elem(&1, 0))
  @route_keys Enum.map(@route_fields, &elem(&1, 0))
  @keys Enum.map(@fields, &elem(&1, 0))
  @identity_keys @route_keys -- ~w(min_net_out max_slippage_bps)
  @max_uint256 Integer.pow(2, 256) - 1
  @half_order 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0

  @doc "Validate a route mandate wire message and convert unsigned fields to integers."
  @spec parse_message(map()) :: {:ok, map()} | {:error, term()}
  def parse_message(%{} = message) do
    with true <- Enum.sort(Map.keys(message)) == Enum.sort(@keys),
         {:ok, typed} <- parse_fields(message),
         :ok <- validate_terms(typed) do
      {:ok, typed}
    else
      false -> {:error, :invalid_route_message_fields}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec split_message(map()) :: {map(), map()}
  def split_message(message), do: Map.split(message, @route_keys)

  @doc false
  @spec typed_data(map(), map(), map()) :: {map(), map(), map()}
  def typed_data(domain, legacy_message, route) do
    message = Map.merge(Map.take(legacy_message, @common_keys), Map.take(route, @route_keys))
    {%{domain | version: "2"}, %{"RouteMandate" => @fields}, message}
  end

  @doc false
  @spec valid_fields?(term()) :: boolean()
  def valid_fields?(route) when is_map(route),
    do: Enum.sort(Map.keys(route)) === Enum.sort(@route_keys)

  def valid_fields?(_route), do: false

  @doc false
  @spec matches_identity?(map(), term()) :: boolean()
  def matches_identity?(signed, identity) do
    Map.take(signed, @identity_keys) === identity
  end

  @doc false
  @spec wire_message(map()) :: map()
  def wire_message(message) do
    Map.new(message, fn
      {key, value} when is_integer(value) -> {key, Integer.to_string(value)}
      entry -> entry
    end)
  end

  @doc false
  @spec recover_signer(binary(), term()) :: {:ok, String.t()} | {:error, term()}
  def recover_signer(digest, signature) do
    with {:ok, {r, s, recovery_id}} <- signature_parts(signature),
         {:ok, pubkey} <- ExSecp256k1.recover(digest, r, s, recovery_id) do
      {:ok, EIP712.address_from_pubkey(pubkey)}
    end
  end

  @doc false
  @spec signature_parts(term()) :: {:ok, {binary(), binary(), 0 | 1}} | {:error, term()}
  def signature_parts(signature) do
    case hex(signature, 65) do
      {:ok, <<r::binary-size(32), s::256, v>>}
      when s > 0 and s <= @half_order and v in [27, 28] ->
        {:ok, {r, <<s::256>>, v - 27}}

      _ ->
        {:error, :invalid_signature_format}
    end
  end

  defp parse_fields(message) do
    Enum.reduce_while(@fields, {:ok, %{}}, fn {key, type}, {:ok, acc} ->
      case parse_field(type, Map.fetch!(message, key)) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :error -> {:halt, {:error, {:invalid_route_field, key}}}
      end
    end)
  end

  defp parse_field("uint256", value), do: uint(value, @max_uint256)
  defp parse_field("uint8", value), do: uint(value, 255)
  defp parse_field("uint16", value), do: uint(value, 65_535)
  defp parse_field("address", value), do: check_hex(value, 20)
  defp parse_field("bytes32", value), do: check_hex(value, 32)
  defp parse_field("bytes", value) when is_binary(value), do: {:ok, value}
  defp parse_field("string", value) when is_binary(value), do: {:ok, value}

  defp parse_field("string[]", scopes) when is_list(scopes) do
    if scopes != [] and Enum.all?(scopes, &(&1 in ["quote", "execute"])) and
         Enum.uniq(scopes) == scopes,
       do: {:ok, scopes},
       else: :error
  end

  defp parse_field(_type, _value), do: :error

  defp uint(value, max) when is_binary(value) and byte_size(value) <= 78 do
    with true <- Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, value),
         {integer, ""} when integer <= max <- Integer.parse(value) do
      {:ok, integer}
    else
      _ -> :error
    end
  end

  defp uint(_value, _max), do: :error

  defp validate_terms(message) do
    with :ok <- recipient_policy(message["dest_network"], message["recipient_mode"]),
         true <- positive_terms?(message),
         true <- message["max_slippage_bps"] <= 9999,
         :ok <- validate_destination(message) do
      :ok
    else
      false -> {:error, :invalid_route_terms}
      {:error, _} = error -> error
    end
  end

  defp positive_terms?(message) do
    ~w(max_calls expires_at origin_chain_id origin_amount min_net_out)
    |> Enum.all?(&(message[&1] > 0))
  end

  @doc "Check the privacy mode on a local route request."
  @spec check_recipient_policy(term()) :: :ok | {:error, term()}
  def check_recipient_policy(%{"dest_network" => network, "recipient_mode" => mode})
      when mode in [0, 1, 2, "0", "1", "2"] do
    mode = if is_binary(mode), do: String.to_integer(mode), else: mode
    recipient_policy(network, mode)
  end

  def check_recipient_policy(_route), do: {:error, :invalid_route}

  @doc "Reject unsupported privacy modes before accessing the network."
  @spec recipient_policy(term(), term()) :: :ok | {:error, term()}
  def recipient_policy(network, mode)
      when network in ["bitcoin-mainnet", "solana-mainnet"] and mode in [1, 2],
      do: {:error, {:http, 422, :public_recipient_required}}

  def recipient_policy(_network, 2), do: {:error, :shielded_route_unsupported}
  def recipient_policy(_network, _mode), do: :ok

  defp validate_destination(%{"dest_network" => network, "dest_asset" => asset} = message) do
    recipient = message["recipient"]
    mode = message["recipient_mode"]

    if valid_destination?(network, asset, mode, recipient),
      do: :ok,
      else: {:error, :invalid_route_destination}
  end

  defp valid_destination?("eip155:" <> chain, asset, mode, recipient) do
    match?({:ok, id} when id > 0, uint(chain, @max_uint256)) and
      evm_asset?(asset) and evm_recipient?(mode, recipient)
  end

  defp valid_destination?("solana-mainnet", "native", 0, recipient),
    do: match?({:ok, _}, hex(recipient, 32))

  defp valid_destination?("bitcoin-mainnet", "native", 0, recipient) do
    case hex(recipient, :witness) do
      {:ok, <<0, size, program::binary>>} when size in [20, 32] -> byte_size(program) == size
      {:ok, <<0x51, 32, _::binary-size(32)>>} -> true
      _ -> false
    end
  end

  defp valid_destination?(_network, _asset, _mode, _recipient), do: false

  defp evm_asset?("native"), do: true
  defp evm_asset?("erc20:" <> address), do: match?({:ok, _}, hex(address, 20))
  defp evm_asset?(_), do: false

  defp evm_recipient?(0, recipient), do: match?({:ok, _}, hex(recipient, 20))

  defp evm_recipient?(1, recipient) do
    with {:ok, <<spend::binary-size(33), view::binary-size(33)>>} <- hex(recipient, 66),
         {:ok, _} <- ExSecp256k1.public_key_decompress(spend),
         {:ok, _} <- ExSecp256k1.public_key_decompress(view) do
      true
    else
      _ -> false
    end
  end

  defp evm_recipient?(_mode, _recipient), do: false

  defp check_hex(value, size) do
    case hex(value, size) do
      {:ok, _} -> {:ok, value}
      :error -> :error
    end
  end

  defp hex("0x" <> value, size) when byte_size(value) == 2 * size,
    do: Base.decode16(value, case: :lower)

  defp hex("0x" <> value, :witness) when byte_size(value) in [44, 68],
    do: Base.decode16(value, case: :lower)

  defp hex(_value, _size), do: :error
end
