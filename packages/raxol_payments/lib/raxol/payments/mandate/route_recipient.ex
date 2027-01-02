defmodule Raxol.Payments.Mandate.RouteRecipient do
  @moduledoc """
  Encodes destination recipients into the bytes signed by RouteMandate v2.
  Bitcoin accepts mainnet SegWit v0 and Taproot addresses.
  """

  import Bitwise

  alias Raxol.Payments.EIP712
  alias Raxol.Payments.Mandate.Route

  @base58 ~c"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
  @bech32 ~c"qpzry9x8gf2tvdw0s3jn54khce6mua7l"
  @generators [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
  @bc_hrp [3, 3, 0, 2, 3]

  @doc "Encode an address, or a chain-bound ERC-6538 meta-address for stealth."
  @spec encode(String.t(), 0..2, String.t() | map()) ::
          {:ok, String.t()} | {:error, term()}
  def encode(network, mode, recipient) do
    with :ok <- Route.recipient_policy(network, mode),
         {:ok, bytes} <- decode(network, mode, recipient) do
      {:ok, "0x" <> Base.encode16(bytes, case: :lower)}
    end
  end

  defp decode("eip155:" <> _chain, 0, address) do
    if EIP712.address?(address) do
      address |> binary_part(2, 40) |> Base.decode16(case: :mixed)
    else
      {:error, :invalid_recipient_address}
    end
  end

  defp decode(network, 1, %{"chain_id" => id, "meta_address" => meta}) do
    decode(network, 1, %{chain_id: id, meta_address: meta})
  end

  defp decode("eip155:" <> chain, 1, %{chain_id: id, meta_address: "st:eth:0x" <> hex})
       when is_integer(id) and id > 0 and byte_size(hex) == 132 do
    with true <- chain == Integer.to_string(id),
         {:ok, <<spend::binary-size(33), view::binary-size(33)>> = keys} <-
           Base.decode16(hex, case: :mixed),
         {:ok, _} <- ExSecp256k1.public_key_decompress(spend),
         {:ok, _} <- ExSecp256k1.public_key_decompress(view) do
      {:ok, keys}
    else
      _ -> {:error, :invalid_meta_address}
    end
  end

  defp decode("bitcoin-mainnet", 0, address)
       when is_binary(address) and byte_size(address) in [42, 62] do
    with true <- address == String.downcase(address) or address == String.upcase(address),
         "bc1" <> data <- String.downcase(address),
         {:ok, [version | values]} <- alphabet_values(data, @bech32),
         {program, _checksum} <- Enum.split(values, -6),
         true <- polymod(@bc_hrp ++ [version | values]) == witness_checksum(version),
         {:ok, bytes} <- witness_program(program),
         true <- witness_size?(version, byte_size(bytes)) do
      opcode = if version == 0, do: 0, else: 0x51
      {:ok, <<opcode, byte_size(bytes), bytes::binary>>}
    else
      _ -> {:error, :invalid_bitcoin_recipient}
    end
  end

  defp decode("solana-mainnet", 0, address)
       when is_binary(address) and byte_size(address) in 32..44 do
    with {:ok, values} <- alphabet_values(address, @base58) do
      leading_zeroes = values |> Enum.take_while(&(&1 == 0)) |> length()
      number = Enum.reduce(values, 0, &(&2 * 58 + &1))
      suffix = if number == 0, do: <<>>, else: :binary.encode_unsigned(number)
      bytes = <<0::size(8 * leading_zeroes), suffix::binary>>

      if byte_size(bytes) == 32, do: {:ok, bytes}, else: {:error, :invalid_solana_recipient}
    end
  end

  defp decode(_network, _mode, _address), do: {:error, :invalid_recipient_address}

  defp alphabet_values(string, alphabet) do
    string
    |> :binary.bin_to_list()
    |> Enum.reduce_while({:ok, []}, fn character, {:ok, values} ->
      case Enum.find_index(alphabet, &(&1 == character)) do
        nil -> {:halt, {:error, :invalid_recipient_address}}
        value -> {:cont, {:ok, [value | values]}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp witness_checksum(0), do: 1
  defp witness_checksum(1), do: 0x2BC830A3
  defp witness_checksum(_version), do: :unsupported

  defp witness_size?(0, size), do: size in [20, 32]
  defp witness_size?(1, size), do: size == 32

  defp witness_program(values) do
    bits = for value <- values, into: <<>>, do: <<value::5>>

    case bits do
      <<program::binary-size(20)>> -> {:ok, program}
      <<program::binary-size(32), 0::4>> -> {:ok, program}
      _ -> {:error, :invalid_witness_program}
    end
  end

  defp polymod(values), do: Enum.reduce(values, 1, &polymod_step/2)

  defp polymod_step(value, checksum) do
    high = checksum >>> 25
    base = bxor((checksum &&& 0x1FFFFFF) <<< 5, value)

    @generators
    |> Enum.with_index()
    |> Enum.reduce(base, fn {generator, index}, next ->
      if (high &&& 1 <<< index) != 0, do: bxor(next, generator), else: next
    end)
  end
end
