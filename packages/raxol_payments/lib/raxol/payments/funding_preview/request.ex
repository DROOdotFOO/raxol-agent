defmodule Raxol.Payments.FundingPreview.Request do
  @moduledoc """
  An exact-input wallet-funding estimate request.

  Use chain-specific token identifiers and positive integer strings in source
  atomic units. Pass wallet addresses explicitly for both ends of the route.
  """

  @enforce_keys [
    :from_chain_id,
    :to_chain_id,
    :from_token,
    :to_token,
    :from_amount,
    :from_address,
    :to_address
  ]
  defstruct @enforce_keys ++ [:slippage_bps]

  @type chain_id :: pos_integer() | String.t()

  @type t :: %__MODULE__{
          from_chain_id: chain_id(),
          to_chain_id: chain_id(),
          from_token: String.t(),
          to_token: String.t(),
          from_amount: String.t(),
          from_address: String.t(),
          to_address: String.t(),
          slippage_bps: non_neg_integer() | nil
        }

  @doc false
  @spec validate(t()) :: :ok | {:error, :invalid_request}
  def validate(%__MODULE__{} = request) do
    valid? =
      chain_id?(request.from_chain_id) and chain_id?(request.to_chain_id) and
        Enum.all?(
          [request.from_token, request.to_token, request.from_address, request.to_address],
          &identifier?/1
        ) and positive_atoms?(request.from_amount) and
        (is_nil(request.slippage_bps) or
           (is_integer(request.slippage_bps) and request.slippage_bps >= 0))

    if valid?, do: :ok, else: {:error, :invalid_request}
  end

  @doc false
  @spec positive_atoms?(term()) :: boolean()
  def positive_atoms?(value) when is_binary(value),
    do: Regex.match?(~r/\A[0-9]{1,78}\z/, value) and String.to_integer(value) > 0

  def positive_atoms?(_), do: false

  defp chain_id?(id) when is_integer(id), do: id > 0
  defp chain_id?(id), do: identifier?(id)

  defp identifier?(value) when is_binary(value),
    do: Regex.match?(~r/\A[^\s]+\z/u, value)

  defp identifier?(_), do: false
end
