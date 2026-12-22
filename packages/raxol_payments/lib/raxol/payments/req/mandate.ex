defmodule Raxol.Payments.Req.Mandate do
  @moduledoc """
  Req plugin that attaches a Xochi delegation envelope to outbound
  requests bound for Xochi endpoints.

  The plugin maps the request path to a Mandate scope (`/api/intent/quote`
  -> `"quote"`, `/api/intent/execute` -> `"execute"`,
  `/api/stealth/claim` -> `"stealth_claim"`), looks up the
  soonest-expiring active Mandate for the agent in
  `Raxol.Payments.Mandate.Store` via `Raxol.Payments.Mandate.Check`,
  and sets `X-Xochi-Delegation` to the base64url envelope.

  Requests to non-Xochi hosts pass through unchanged. Requests to
  unrecognized Xochi paths pass through unchanged. Missing/expired
  mandates pass through with no header -- the upstream will respond
  401/402 and the caller can decide how to handle it.

  ## Usage

      Req.new(url: "https://api.xochi.fi/api/intent/quote")
      |> Raxol.Payments.Req.Mandate.attach(
        agent_wallet: "0xabc...",
        # optional overrides
        hosts: ["xochi.fi", "api.xochi.fi"]
      )
      |> Req.post(json: quote_body)

  ## Options

  - `:agent_wallet` (required) -- the agent address whose mandates
    should be considered.
  - `:hosts` -- list of host suffixes treated as Xochi. Default:
    `["xochi.fi", "api.xochi.fi"]`. Suffix match, so
    `staging.xochi.fi` works.
  - `:path_scopes` -- map of path prefix to scope. Default:
    `%{"/api/intent/quote" => "quote", "/api/intent/execute" => "execute", "/api/stealth/claim" => "stealth_claim"}`.

  The Mandate Store is a singleton (`Raxol.Payments.Mandate.Store`);
  start exactly one per node.
  """

  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.{Check, Store}
  alias Raxol.Payments.Req.CrossOrigin

  defmodule Refusal do
    @moduledoc false
    defexception [:reason, :after_response?]

    @impl true
    def message(%{reason: reason}), do: Atom.to_string(reason)
  end

  @header "x-xochi-delegation"
  @default_hosts ["xochi.fi", "api.xochi.fi"]
  @default_path_scopes %{
    "/api/intent/quote" => "quote",
    "/api/intent/execute" => "execute",
    "/api/stealth/claim" => "stealth_claim"
  }

  @doc """
  Attach the Mandate plugin to a Req request.

  Adds a request step that presents the delegation envelope, and a response
  step that prunes a revoked/exhausted mandate on a `410 Gone` from Xochi.
  """
  @spec attach(Req.Request.t(), keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = req, opts) do
    req
    |> Req.Request.put_private(:mandate_origin_options, opts)
    |> track_response()
    |> Req.Request.append_request_steps(mandate: &maybe_attach_header(&1, opts))
    # Req drops only `authorization` on a cross-origin redirect. The request
    # step runs again for the redirect and re-attaches only on a Xochi host.
    |> CrossOrigin.attach(:mandate_cross_origin, [@header])
    |> Req.Request.append_response_steps(mandate_revocation: &maybe_prune_revoked(&1, opts))
  end

  @doc false
  @spec protect_header(Req.Request.t()) :: Req.Request.t()
  def protect_header(req) do
    req
    |> track_response()
    |> Req.Request.append_request_steps(explicit_delegation: &check_present_header/1)
    |> CrossOrigin.attach(:explicit_mandate_cross_origin, [@header])
  end

  defp check_present_header(req) do
    if Req.Request.get_header(req, @header) == [] and
         not Req.Request.get_private(req, :explicit_delegation, false),
       do: req,
       else: check_explicit_header(req, Req.Request.get_private(req, :mandate_origin_options, []))
  end

  defp track_response(req) do
    Req.Request.prepend_response_steps(req,
      delegation_response_seen: fn {request, response} ->
        {Req.Request.put_private(request, :delegation_response_seen, true), response}
      end
    )
  end

  @doc false
  @spec validate_initial(Req.Request.t()) :: :ok | {:error, atom()}
  def validate_initial(req) do
    with :ok <- validate_headers(req) do
      opts = Req.Request.get_private(req, :mandate_origin_options, [])

      if Req.Request.get_header(req, @header) == [] or allowed_origin?(req, opts),
        do: :ok,
        else: {:error, :invalid_explicit_delegation_origin}
    end
  end

  # Application plugin attachment is complete at this point. Deferred request
  # callbacks can change the origin or delegation and may perform I/O themselves.
  # Before a signature or checkpoint operation, allow the built-in steps whose
  # policy inputs are available on the prepared request.
  @doc false
  @spec validate_preflight_steps(Req.Request.t()) :: :ok | {:error, atom()}
  def validate_preflight_steps(req) do
    if Enum.all?(req.request_steps, &known_request_step?/1),
      do: :ok,
      else: {:error, :unverifiable_request_steps}
  end

  defp known_request_step?({_name, step}) when is_function(step, 1),
    do: :erlang.fun_info(step, :module) in [{:module, Req.Steps}, {:module, __MODULE__}]

  defp known_request_step?(_step), do: false

  @doc false
  @spec guard_initial_origin(Req.Request.t(), boolean()) :: Req.Request.t()
  def guard_initial_origin(req, first_party_only?) do
    initial = origin(req.url)

    req
    |> track_response()
    |> Req.Request.append_request_steps(
      delegation_origin_guard: fn request ->
        cond do
          origin(request.url) == initial -> request
          not first_party_only? and CrossOrigin.stripped?(request) -> request
          true -> halt_delegation(request, :invalid_request_origin)
        end
      end
    )
  end

  @doc false
  @spec origin(URI.t()) :: tuple()
  def origin(%URI{} = url), do: {url.scheme, url.host && String.downcase(url.host), url.port}

  @doc false
  @spec omit_header(Req.Request.t()) :: Req.Request.t()
  def omit_header(req) do
    req
    |> Req.Request.delete_header(@header)
    |> Req.Request.append_request_steps(
      omit_delegation: fn request ->
        case validate_headers(request) do
          :ok -> Req.Request.delete_header(request, @header)
          {:error, reason} -> halt_delegation(request, reason)
        end
      end
    )
  end

  @doc false
  @spec validate_headers(Req.Request.t()) :: :ok | {:error, atom()}
  def validate_headers(req) do
    case Req.Request.get_header(req, @header) do
      [] -> :ok
      [envelope] -> validate_legacy_envelope(envelope)
      _ -> {:error, :invalid_explicit_delegation}
    end
  end

  defp validate_legacy_envelope(envelope) do
    with {:ok, mandate} <- Mandate.from_envelope(envelope),
         nil <- Mandate.route(mandate),
         :ok <- Mandate.verify(mandate) do
      :ok
    else
      route when is_map(route) -> {:error, :route_mandate_transport_unavailable}
      _ -> {:error, :invalid_explicit_delegation}
    end
  end

  # A 410 Gone from a Xochi host means the presented mandate was revoked or its
  # budget exhausted server-side. Drop it from the local Store so it is never
  # presented again, and flag the response so the caller treats it as terminal
  # rather than a retryable transport error. This is the agent-side half of
  # mandate revocation; the authenticated server-side revoke endpoint is Xochi's.
  @spec maybe_prune_revoked(
          {Req.Request.t(), Req.Response.t() | Exception.t()},
          keyword()
        ) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  defp maybe_prune_revoked({%Req.Request{} = req, %Req.Response{status: 410} = resp}, opts) do
    if xochi_host_request?(req, opts) do
      prune_attached_mandate(req)
      {req, Req.Response.put_private(resp, :xochi_mandate_revoked, true)}
    else
      {req, resp}
    end
  end

  defp maybe_prune_revoked(pair, _opts), do: pair

  defp xochi_host_request?(req, opts) do
    case request_host(req) do
      {:ok, host} -> xochi_host?(host, Keyword.get(opts, :hosts, @default_hosts))
      _ -> false
    end
  end

  defp prune_attached_mandate(req) do
    with [envelope | _] <- Req.Request.get_header(req, @header),
         {:ok, mandate} <- Mandate.from_envelope(envelope),
         hash when is_binary(hash) <- mandate.envelope_hash do
      safe_delete(hash)
    else
      _ -> :ok
    end
  end

  # The Store is host-started and may be absent; a missing process must not turn
  # a handled 410 into a crash.
  defp safe_delete(hash) do
    Store.delete(hash)
  rescue
    ArgumentError -> :ok
  catch
    :exit, _ -> :ok
  end

  defp maybe_attach_header(req, opts) do
    case Req.Request.get_header(req, @header) do
      [] -> maybe_select_header(req, opts)
      _ -> check_explicit_header(req, opts)
    end
  end

  defp maybe_select_header(req, opts) do
    if Req.Request.get_private(req, :explicit_delegation, false) do
      halt_delegation(req, :invalid_explicit_delegation_origin)
    else
      case resolve_envelope(req, opts) do
        {:ok, envelope} ->
          req
          |> Req.Request.put_header(@header, envelope)
          |> Req.Request.put_private(:automatic_delegation, true)

        :skip ->
          req
      end
    end
  end

  defp check_explicit_header(req, opts) do
    with :ok <- validate_headers(req),
         true <- allowed_origin?(req, opts) do
      if Req.Request.get_private(req, :automatic_delegation, false),
        do: req,
        else: Req.Request.put_private(req, :explicit_delegation, true)
    else
      {:error, reason} -> halt_delegation(req, reason)
      false -> halt_delegation(req, :invalid_explicit_delegation_origin)
    end
  end

  defp allowed_origin?(req, opts) do
    not CrossOrigin.stripped?(req) and secure_origin?(req) and xochi_host_request?(req, opts)
  end

  defp halt_delegation(req, reason) do
    Req.Request.halt(req, %Refusal{
      reason: reason,
      after_response?: Req.Request.get_private(req, :delegation_response_seen, false)
    })
  end

  defp resolve_envelope(%Req.Request{} = req, opts) do
    with false <- CrossOrigin.stripped?(req),
         true <- secure_origin?(req),
         {:ok, agent_wallet} <- fetch_agent_wallet(opts),
         {:ok, host} <- request_host(req),
         true <- xochi_host?(host, Keyword.get(opts, :hosts, @default_hosts)),
         {:ok, scope} <- match_scope(req, Keyword.get(opts, :path_scopes, @default_path_scopes)),
         {:ok, mandate} <- safe_select(scope, agent_wallet) do
      Mandate.to_envelope(mandate)
    else
      _ -> :skip
    end
  end

  # The Store is host-started and may be absent (raxol_payments is a library).
  # A missing Store raises ArgumentError from the underlying :ets.lookup; treat
  # that as "no mandate" so the request degrades to an unauthenticated call the
  # worker answers with 402/401, rather than crashing the payment request.
  defp safe_select(scope, agent_wallet) do
    Check.select_for_scope(scope, agent_wallet)
  rescue
    ArgumentError -> {:error, :store_unavailable}
  end

  defp fetch_agent_wallet(opts) do
    case Keyword.get(opts, :agent_wallet) do
      wallet when is_binary(wallet) -> {:ok, wallet}
      _ -> {:error, :missing_agent_wallet}
    end
  end

  # The step runs again for every redirect hop, so on its own it would put
  # the delegation back after `CrossOrigin` took it off (a hop to
  # `http://api.xochi.fi`, another port, or any `*.xochi.fi`). It attaches
  # only over HTTPS on the default port (plain HTTP to a loopback host, for
  # local development) and never once the chain has left its first origin.
  defp secure_origin?(%Req.Request{url: %URI{scheme: "https", port: port}}),
    do: port in [nil, 443]

  defp secure_origin?(%Req.Request{url: %URI{scheme: "http", host: host}}),
    do: host in ["localhost", "127.0.0.1"]

  defp secure_origin?(_req), do: false

  defp request_host(%Req.Request{url: %URI{host: host}}) when is_binary(host),
    do: {:ok, String.downcase(host)}

  defp request_host(_), do: {:error, :no_host}

  defp xochi_host?(host, hosts) do
    Enum.any?(hosts, fn allowed ->
      allowed = String.downcase(allowed)
      host == allowed or String.ends_with?(host, "." <> allowed)
    end)
  end

  defp match_scope(%Req.Request{url: %URI{path: path}}, path_scopes) when is_binary(path) do
    case Enum.find(path_scopes, fn {prefix, _scope} -> String.starts_with?(path, prefix) end) do
      {_prefix, scope} -> {:ok, scope}
      nil -> {:error, :no_scope_match}
    end
  end

  defp match_scope(_, _), do: {:error, :no_scope_match}
end
