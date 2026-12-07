defmodule Raxol.Payments.Mandate do
  @moduledoc """
  Xochi delegation envelope: an EIP-712-signed authorization from a
  Xochi Member to a specific agent wallet, scoped to particular
  endpoints with a budget.

  Per the Xochi design, a Mandate is a **per-request
  envelope** the agent presents on every protected Xochi call via
  `X-Xochi-Delegation`. Xochi's worker verifies the signature and
  decrements budget counters in KV keyed by `H(envelope)`. The agent
  never authenticates; it just holds and presents the envelope.

  Raxol issues, holds and presents legacy envelopes. It also supports offline
  signing and verification of route-scoped v2 envelopes. Xochi enforces budgets
  server-side.

  ## Wire format

      X-Xochi-Delegation: base64url(JSON({
        message: <MandateMessage>,
        signature: "0x" <> <130 hex chars>
      }))

  ## Schema

  Matches the Mandate typed data the Xochi worker verifies exactly -- the
  type hash and field ordering must agree, or signatures won't verify on the
  Xochi side.

      Mandate(
        address human_wallet,
        address agent_wallet,
        string[] scopes,
        uint256 max_amount_usd,
        uint256 max_calls,
        uint256 expires_at,
        bytes32 nonce
      )

      EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)
        name              = "Xochi Mandate"
        version           = "1"
        chainId           = 1
        verifyingContract = 0x0000000000000000000000000000000000000000

  Chain ID is pinned to mainnet by convention. The envelope is metadata,
  not a transaction; the pin keeps the type hash stable across deployments.
  """

  alias Raxol.Payments.EIP712
  alias Raxol.Payments.Mandate.Route

  @type scope :: String.t()
  @type hex_address :: String.t()
  @type hex_signature :: String.t()
  @type hex_bytes32 :: String.t()

  @type t :: %__MODULE__{
          human_wallet: hex_address(),
          agent_wallet: hex_address(),
          scopes: [scope()],
          max_amount_usd: non_neg_integer(),
          max_calls: pos_integer(),
          expires_at: pos_integer(),
          nonce: hex_bytes32(),
          route: map() | nil,
          signature: hex_signature() | nil,
          envelope_hash: <<_::256>> | nil,
          created_at: integer()
        }

  @derive {Inspect, except: [:route, :signature]}
  defstruct [
    :human_wallet,
    :agent_wallet,
    :scopes,
    :max_amount_usd,
    :max_calls,
    :expires_at,
    :nonce,
    :route,
    :signature,
    :envelope_hash,
    :created_at
  ]

  @allowed_scopes ~w(quote execute stealth_claim)
  @domain_name "Xochi Mandate"
  @domain_version "1"
  @domain_chain_id 1
  @zero_address "0x0000000000000000000000000000000000000000"

  @doc """
  Build an unsigned Mandate, validating fields against the constraints the
  Xochi worker enforces on a Mandate.

  Generates a random 32-byte nonce when omitted.
  """
  @spec build(map() | keyword()) :: {:ok, t()} | {:error, term()}
  def build(attrs) when is_list(attrs), do: build(Map.new(attrs))

  def build(%{} = attrs) do
    with {:ok, fields} <- extract_fields(attrs) do
      {:ok, struct(__MODULE__, fields)}
    end
  end

  @doc "Build an unsigned v2 mandate from its canonical wire message."
  @spec build_route(map()) :: {:ok, t()} | {:error, term()}
  def build_route(message) do
    with {:ok, typed} <- Route.parse_message(message),
         {route, legacy} <- Route.split_message(typed),
         {:ok, mandate} <- build(legacy) do
      {:ok, %{mandate | route: route}}
    end
  end

  @doc "Return the signed route terms, or nil for a legacy mandate."
  @spec route(t()) :: map() | nil
  def route(%__MODULE__{} = mandate), do: Map.get(mandate, :route)

  defp extract_fields(attrs) do
    with {:ok, addresses} <- fetch_addresses(attrs),
         {:ok, scopes} <- fetch_scopes(attrs),
         {:ok, budget} <- fetch_budget(attrs),
         {:ok, nonce} <- fetch_or_generate_nonce(attrs) do
      {human, agent} = addresses

      {:ok,
       [
         human_wallet: String.downcase(human),
         agent_wallet: String.downcase(agent),
         scopes: scopes,
         max_amount_usd: budget.max_amount_usd,
         max_calls: budget.max_calls,
         expires_at: budget.expires_at,
         nonce: nonce,
         signature: nil,
         envelope_hash: nil,
         created_at: System.system_time(:millisecond)
       ]}
    end
  end

  defp fetch_addresses(attrs) do
    with {:ok, human} <- fetch_address(attrs, :human_wallet),
         {:ok, agent} <- fetch_address(attrs, :agent_wallet) do
      {:ok, {human, agent}}
    end
  end

  defp fetch_budget(attrs) do
    with {:ok, max_amount_usd} <- fetch_non_neg_int(attrs, :max_amount_usd),
         {:ok, max_calls} <- fetch_pos_int(attrs, :max_calls),
         {:ok, expires_at} <- fetch_pos_int(attrs, :expires_at) do
      {:ok, %{max_amount_usd: max_amount_usd, max_calls: max_calls, expires_at: expires_at}}
    end
  end

  @doc """
  Return the EIP-712 typed-data tuple `{domain, types, message}` for a
  Mandate. Matches viem's `buildMandateEip712Data` output.

  Intended for inspection or external signing; `sign/2` does not call
  this -- it computes the digest directly because the `string[]` field
  needs array-aware encoding that `Raxol.Payments.EIP712` does not
  provide.
  """
  @spec typed_data(t()) :: {map(), map(), map()}
  def typed_data(%__MODULE__{} = m) do
    domain = %{
      name: @domain_name,
      version: @domain_version,
      chainId: @domain_chain_id,
      verifyingContract: @zero_address
    }

    types = %{
      "Mandate" => [
        {"human_wallet", "address"},
        {"agent_wallet", "address"},
        {"scopes", "string[]"},
        {"max_amount_usd", "uint256"},
        {"max_calls", "uint256"},
        {"expires_at", "uint256"},
        {"nonce", "bytes32"}
      ]
    }

    message = %{
      "human_wallet" => m.human_wallet,
      "agent_wallet" => m.agent_wallet,
      "scopes" => m.scopes,
      "max_amount_usd" => m.max_amount_usd,
      "max_calls" => m.max_calls,
      "expires_at" => m.expires_at,
      "nonce" => m.nonce
    }

    case route(m) do
      nil -> {domain, types, message}
      route -> Route.typed_data(domain, message, route)
    end
  end

  @doc """
  Compute the EIP-712 digest of a Mandate message via
  `Raxol.Payments.EIP712.hash/3`. The `string[]` scopes field is
  encoded per EIP-712 array rules
  (`keccak256(concat(keccak256(s_i)))`) by the shared encoder.
  """
  @spec digest(t()) :: {:ok, <<_::256>>} | {:error, term()}
  def digest(%__MODULE__{} = m) do
    with :ok <- validate_route_fields(route(m)),
         {domain, types, message} <- typed_data(m),
         :ok <- validate_digest_message(m, message) do
      EIP712.hash(domain, types, message)
    end
  end

  defp validate_route_fields(nil), do: :ok

  defp validate_route_fields(route) do
    if Route.valid_fields?(route), do: :ok, else: {:error, :invalid_route_message}
  end

  defp validate_digest_message(mandate, message) do
    if route(mandate) do
      case Route.parse_message(Route.wire_message(message)) do
        {:ok, ^message} -> :ok
        _ -> {:error, :invalid_route_message}
      end
    else
      validate_legacy_claims(message)
    end
  end

  defp validate_legacy_claims(message) do
    with {:ok, mandate} <- build(message_to_attrs(message)),
         {_domain, _types, ^message} <- typed_data(mandate) do
      :ok
    else
      _ -> {:error, :invalid_legacy_message_fields}
    end
  end

  @doc """
  Sign a Mandate with the given wallet module.

  The wallet must implement `Raxol.Payments.Wallet`. Sets
  `:signature` and `:envelope_hash` on the returned struct. The
  `:signature` is the 0x-prefixed 65-byte hex form expected by Xochi's
  Zod schema; `:envelope_hash` is `keccak256(envelope_json)`, the same
  key Xochi uses in KV for budget counters.
  """
  @spec sign(t(), module()) :: {:ok, t()} | {:error, term()}
  def sign(%__MODULE__{} = m, wallet_mod) when is_atom(wallet_mod) do
    with {:ok, digest_bytes} <- digest(m),
         {:ok, sig_bytes} <- wallet_mod.sign_hash(digest_bytes) do
      signed = %{m | signature: encode_hex_sig(sig_bytes)}

      with :ok <- verify_route_signature(signed) do
        {:ok, %{signed | envelope_hash: compute_envelope_hash(signed)}}
      end
    end
  end

  defp verify_route_signature(%__MODULE__{route: route} = mandate) when is_map(route),
    do: verify(mandate)

  defp verify_route_signature(_mandate), do: :ok

  @doc """
  Verify a signed Mandate.

  Recovers the signer's address from the signature and compares to
  `:human_wallet`. Returns `:ok` on match or `{:error, reason}`. A
  mutated field changes the digest, which changes the recovered
  signer -- so tamper detection falls out of this check.
  """
  @spec verify(t()) ::
          :ok | {:error, :unsigned | :invalid_signature | :unauthorized_signer}
  def verify(%__MODULE__{signature: nil}), do: {:error, :unsigned}

  def verify(%__MODULE__{} = m) do
    case recover_signer(m) do
      {:ok, recovered} -> compare_signer(recovered, m.human_wallet)
      {:error, reason} -> classify_verify_error(reason)
    end
  end

  defp recover_signer(%__MODULE__{route: route} = m) when is_map(route) do
    with {:ok, digest_bytes} <- digest(m), do: Route.recover_signer(digest_bytes, m.signature)
  end

  defp recover_signer(%__MODULE__{} = m) do
    with {:ok, digest_bytes} <- digest(m),
         {:ok, {r, s, v}} <- decode_signature(m.signature),
         {:ok, pubkey} <- ExSecp256k1.recover(digest_bytes, r, s, v) do
      {:ok, derive_address(pubkey)}
    end
  end

  defp compare_signer(recovered, expected) do
    if String.downcase(recovered) == String.downcase(expected),
      do: :ok,
      else: {:error, :unauthorized_signer}
  end

  defp classify_verify_error(:invalid_signature_hex), do: {:error, :invalid_signature}
  defp classify_verify_error(:invalid_signature_format), do: {:error, :invalid_signature}
  defp classify_verify_error(_), do: {:error, :unauthorized_signer}

  @doc """
  Encode a signed mandate as unpadded base64url. Route mandates require a valid
  signature and a compatible verifier before transport.
  """
  @spec to_envelope(t()) :: {:ok, String.t()} | {:error, term()}
  def to_envelope(%__MODULE__{signature: nil}), do: {:error, :unsigned}

  def to_envelope(%__MODULE__{route: route} = m) when not is_nil(route) do
    with :ok <- verify(m), do: {:ok, Base.url_encode64(envelope_json(m), padding: false)}
  end

  def to_envelope(%__MODULE__{} = m) do
    {:ok, Base.url_encode64(envelope_json(m), padding: false)}
  end

  @doc """
  Decode a base64url envelope back into a Mandate struct. Does not
  verify the signature; call `verify/1` separately if needed.
  """
  @spec from_envelope(String.t()) :: {:ok, t()} | {:error, term()}
  def from_envelope(b64) when is_binary(b64) do
    with {:ok, json} <- Base.url_decode64(b64, padding: false),
         {:ok, decoded} <- Jason.decode(json, objects: :ordered_objects),
         {:ok, envelope} <- unique_object(decoded),
         :ok <- validate_envelope_encoding(envelope, json, b64),
         {:ok, mandate, signature} <- decode_envelope(envelope) do
      signed = %{mandate | signature: signature}
      {:ok, %{signed | envelope_hash: compute_envelope_hash(signed)}}
    else
      :error -> {:error, :invalid_base64url}
      {:error, _} = error -> error
    end
  end

  defp validate_envelope_encoding(%{"version" => 2}, json, encoded) do
    if Base.url_encode64(json, padding: false) === encoded,
      do: :ok,
      else: {:error, :noncanonical_base64url}
  end

  defp validate_envelope_encoding(_envelope, _json, _encoded), do: :ok

  defp unique_object(%Jason.OrderedObject{values: pairs}) do
    object = Map.new(pairs)
    if map_size(object) == length(pairs), do: {:ok, object}, else: {:error, :duplicate_keys}
  end

  defp unique_object(_), do: {:error, :invalid_envelope_object}

  defp decode_envelope(%{"version" => 2, "message" => msg, "signature" => sig} = envelope)
       when map_size(envelope) == 3 and is_binary(sig) do
    with {:ok, message} <- unique_object(msg),
         {:ok, _parts} <- Route.signature_parts(sig),
         {:ok, mandate} <- build_route(message) do
      {:ok, mandate, sig}
    end
  end

  @legacy_message_keys ~w(human_wallet agent_wallet scopes max_amount_usd max_calls expires_at nonce)
  defp decode_envelope(%{"message" => msg, "signature" => sig} = envelope)
       when map_size(envelope) == 2 and is_binary(sig) do
    with {:ok, message} <- unique_object(msg),
         true <- Enum.sort(Map.keys(message)) == Enum.sort(@legacy_message_keys),
         {:ok, mandate} <- build(message_to_attrs(message)) do
      {:ok, mandate, sig}
    else
      false -> {:error, :invalid_legacy_message_fields}
      {:error, _} = error -> error
    end
  end

  defp decode_envelope(%{"version" => _}), do: {:error, :unsupported_envelope}
  defp decode_envelope(_), do: {:error, :missing_envelope_fields}

  @doc """
  Compute the authorization key. Legacy mandates use the keccak256 of their
  canonical envelope JSON. Route mandates use the EIP-712 digest.
  """
  @spec compute_envelope_hash(t()) :: <<_::256>>
  def compute_envelope_hash(%__MODULE__{route: route} = m) when is_map(route) do
    {:ok, hash} = digest(m)
    hash
  end

  def compute_envelope_hash(%__MODULE__{} = m), do: ExKeccak.hash_256(envelope_json(m))

  @doc "Return true when the Mandate has passed its `expires_at`."
  @spec expired?(t(), integer() | nil) :: boolean()
  def expired?(%__MODULE__{} = m, now \\ nil) do
    now = now || System.system_time(:second)
    now >= m.expires_at
  end

  @doc "Return true when the Mandate's scopes include the given scope."
  @spec covers_scope?(t(), scope()) :: boolean()
  def covers_scope?(%__MODULE__{scopes: scopes}, scope) when is_binary(scope),
    do: scope in scopes

  @doc "List the scopes Xochi recognizes."
  @spec allowed_scopes() :: [scope()]
  def allowed_scopes, do: @allowed_scopes

  # Private: validation

  defp fetch_address(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, to_string(key)) do
      nil ->
        {:error, {:missing_field, key}}

      value when is_binary(value) ->
        if Regex.match?(~r/^0x[a-fA-F0-9]{40}$/, value),
          do: {:ok, value},
          else: {:error, {:invalid_address, key}}

      _ ->
        {:error, {:invalid_address, key}}
    end
  end

  defp fetch_scopes(attrs) do
    case Map.get(attrs, :scopes) || Map.get(attrs, "scopes") do
      nil ->
        {:error, {:missing_field, :scopes}}

      [] ->
        {:error, {:invalid_scopes, :empty}}

      scopes when is_list(scopes) ->
        validate_scopes(scopes)

      _ ->
        {:error, {:invalid_scopes, :not_a_list}}
    end
  end

  defp validate_scopes(scopes) do
    all_strings = Enum.all?(scopes, &is_binary/1)
    all_known = Enum.all?(scopes, &(&1 in @allowed_scopes))
    unique = length(scopes) == scopes |> Enum.uniq() |> length()

    cond do
      not all_strings -> {:error, {:invalid_scopes, :non_string_element}}
      not all_known -> {:error, {:invalid_scopes, :unknown_scope}}
      not unique -> {:error, {:invalid_scopes, :duplicate}}
      true -> {:ok, scopes}
    end
  end

  defp fetch_non_neg_int(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, to_string(key)) do
      n when is_integer(n) and n >= 0 -> {:ok, n}
      nil -> {:error, {:missing_field, key}}
      _ -> {:error, {:invalid_integer, key}}
    end
  end

  defp fetch_pos_int(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, to_string(key)) do
      n when is_integer(n) and n > 0 -> {:ok, n}
      nil -> {:error, {:missing_field, key}}
      _ -> {:error, {:invalid_integer, key}}
    end
  end

  defp fetch_or_generate_nonce(attrs) do
    case Map.get(attrs, :nonce) || Map.get(attrs, "nonce") do
      nil ->
        {:ok, "0x" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)}

      value when is_binary(value) ->
        if Regex.match?(~r/^0x[a-fA-F0-9]{64}$/, value),
          do: {:ok, String.downcase(value)},
          else: {:error, {:invalid_nonce, :shape}}

      _ ->
        {:error, {:invalid_nonce, :type}}
    end
  end

  defp message_to_attrs(%{} = msg) do
    %{
      human_wallet: Map.get(msg, "human_wallet"),
      agent_wallet: Map.get(msg, "agent_wallet"),
      scopes: Map.get(msg, "scopes"),
      max_amount_usd: Map.get(msg, "max_amount_usd"),
      max_calls: Map.get(msg, "max_calls"),
      expires_at: Map.get(msg, "expires_at"),
      nonce: Map.get(msg, "nonce")
    }
  end

  # Private: signature

  defp encode_hex_sig(<<_::binary-size(65)>> = sig) do
    "0x" <> Base.encode16(sig, case: :lower)
  end

  defp decode_signature("0x" <> hex) when byte_size(hex) == 130 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<r::binary-size(32), s::binary-size(32), v::8>>} ->
        # ExSecp256k1.recover expects v in [0, 1] (recovery id), not [27, 28].
        recovery_id = if v >= 27, do: v - 27, else: v
        {:ok, {r, s, recovery_id}}

      _ ->
        {:error, :invalid_signature_hex}
    end
  end

  defp decode_signature(_), do: {:error, :invalid_signature_format}

  defp derive_address(<<0x04, rest::binary-size(64)>>), do: derive_address(rest)

  defp derive_address(pubkey_bytes) do
    hash = ExKeccak.hash_256(pubkey_bytes)
    <<_::binary-size(12), address::binary-size(20)>> = hash
    "0x" <> Base.encode16(address, case: :lower)
  end

  # Private: envelope JSON canonicalization

  # Canonical JSON: fixed field order matching the viem-side struct so
  # `H(envelope)` agrees across implementations. Jason.encode! preserves
  # insertion order for keyword-list-like inputs; using a list of pairs
  # locks it in.
  defp envelope_json(%__MODULE__{route: route} = m) when is_map(route) do
    {_domain, _types, message} = typed_data(m)
    Jason.encode!(%{version: 2, message: Route.wire_message(message), signature: m.signature})
  end

  defp envelope_json(%__MODULE__{} = m) do
    message =
      Jason.OrderedObject.new([
        {"human_wallet", m.human_wallet},
        {"agent_wallet", m.agent_wallet},
        {"scopes", m.scopes},
        {"max_amount_usd", m.max_amount_usd},
        {"max_calls", m.max_calls},
        {"expires_at", m.expires_at},
        {"nonce", m.nonce}
      ])

    Jason.encode!(
      Jason.OrderedObject.new([
        {"message", message},
        {"signature", m.signature}
      ])
    )
  end
end
