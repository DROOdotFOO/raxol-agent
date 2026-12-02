defmodule Raxol.Broker.Session do
  @moduledoc """
  The Robinhood session both broker connections share: the endpoint, the
  `Raxol.MCP.Client` spec for a credential, and the token refresh.

  Robinhood rotates the refresh token on every refresh, so two connections
  refreshing the same stored credential on their own would spend each
  other's token. `refresh/3` runs under one VM-wide lock and re-reads the
  store first: when another connection already stored a newer credential,
  that one is returned and no request is made. Otherwise the refresh grant
  runs and the rotated credential is stored before it is returned.
  """

  alias Raxol.Agent.Auth.{Credential, Robinhood}
  alias Raxol.Broker.CredentialStore

  @url "https://agent.robinhood.com/mcp/trading"

  @doc "Robinhood's trading MCP endpoint."
  @spec url() :: String.t()
  def url, do: @url

  @doc "Fingerprint an authenticated bearer and its verified connection class."
  @spec fingerprint(Credential.t(), boolean()) :: String.t()
  def fingerprint(%Credential{} = credential, fake?) do
    tenant = if fake?, do: "fake", else: "robinhood"

    hash =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({credential.provider, credential.access_token})
      )

    tenant <> ":" <> Base.encode16(hash, case: :lower)
  end

  @doc "Check the connection whose bearer is used as arming evidence."
  @spec armable?(String.t(), keyword()) :: boolean()
  def armable?(url, opts) do
    Raxol.Broker.MCP.Fake.session?(url, opts) or (url == @url and standard_transport?(opts))
  end

  defp standard_transport?(opts) do
    Enum.all?(opts, fn {key, _} ->
      key in [
        :name,
        :url,
        :sandbox,
        :era,
        :concurrency,
        :call_timeout,
        :connect_timeout,
        :ready_timeout,
        :reconnect_ms
      ]
    end)
  end

  @doc """
  A `Raxol.MCP.Client` spec for `credential`: `extra` (its own `:url` wins,
  e.g. a sandbox), the legacy era Robinhood speaks, pooled concurrency, and
  the bearer header. A legacy session defaults to one request in flight;
  Robinhood's own tool descriptions call for parallel calls on one session,
  and the kill switch sends its cancels in parallel.
  """
  @spec spec(Credential.t(), keyword()) :: keyword()
  def spec(%Credential{} = credential, extra \\ []) do
    headers = [
      {"authorization", Credential.bearer(credential)} | Keyword.get(extra, :headers, [])
    ]

    extra
    |> Keyword.put_new(:url, @url)
    |> Keyword.put_new(:era, :legacy)
    |> Keyword.put_new(:concurrency, :pooled)
    |> Keyword.put(:headers, headers)
  end

  @doc """
  Refresh `credential` (see the moduledoc). `{:ok, credential}`,
  `{:unpersisted, credential, reason}` when the rotated credential could not
  be stored (the old refresh token is spent), or `{:error, reason}`.
  """
  @spec refresh(Credential.t(), keyword(), keyword()) ::
          {:ok, Credential.t()} | {:unpersisted, Credential.t(), term()} | {:error, term()}
  def refresh(%Credential{} = credential, store_opts, auth_opts) do
    case refresh_with_origin(credential, store_opts, auth_opts) do
      {:ok, credential, _origin} -> {:ok, credential}
      {:unpersisted, credential, reason, _origin} -> {:unpersisted, credential, reason}
      {:error, _reason} = error -> error
    end
  end

  @doc "Distinguish a refresh of the current bearer from adopting a different stored bearer."
  @spec refresh_with_origin(Credential.t(), keyword(), keyword()) ::
          {:ok, Credential.t(), :refresh | :replacement}
          | {:unpersisted, Credential.t(), term(), :refresh | :replacement}
          | {:error, term()}
  def refresh_with_origin(%Credential{} = credential, store_opts, auth_opts) do
    lock = {{__MODULE__, :refresh}, self()}

    case :global.trans(lock, fn -> locked_refresh(credential, store_opts, auth_opts) end, [node()]) do
      :aborted -> {:error, :refresh_lock_unavailable}
      result -> result
    end
  end

  defp locked_refresh(credential, store_opts, auth_opts) do
    case CredentialStore.fetch(store_opts) do
      {:ok, stored} when stored.access_token != credential.access_token ->
        if Credential.expired?(stored, DateTime.utc_now(), 0),
          do: grant(stored, store_opts, auth_opts, :replacement),
          else: {:ok, stored, :replacement}

      _same_or_unreadable ->
        grant(credential, store_opts, auth_opts, :refresh)
    end
  end

  defp grant(credential, store_opts, auth_opts, origin) do
    with {:ok, rotated} <- Robinhood.refresh(credential, auth_opts) do
      case CredentialStore.put(rotated, store_opts) do
        :ok -> {:ok, rotated, origin}
        {:error, reason} -> {:unpersisted, rotated, reason, origin}
      end
    end
  end
end
