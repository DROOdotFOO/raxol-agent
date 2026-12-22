defmodule Raxol.Payments.Relay.Client do
  @moduledoc """
  Client for Riddler's Relay API: the Tron cross-chain rail.

  Relay settles transfers where one leg is Tron. It is deposit-address based, so
  the client never signs anything: it requests a quote (which returns a
  Riddler-managed deposit address), the user sends funds to that address, and the
  client polls status until terminal. Riddler is the single solver behind it.

  ## Endpoints

  - `get_quote/2` -- POST /relay/quote
  - `execute/2` -- POST /relay/execute
  - `get_status/2` -- GET /relay/status/:transfer_id

  ## Configuration

      config = %{base_url: "https://riddler.example.com", auth_token: "token"}

  `auth_token` may be a `Raxol.Agent.Secret`; it is revealed only when the
  request header is set. Relay accepts explicit per-request Authorization
  headers or the Req `:auth` option. Global Req credentials are ignored.
  """

  alias Raxol.Agent.Secret
  alias Raxol.Payments.Redact
  alias Raxol.Payments.Req.{CrossOrigin, Mandate}
  alias Raxol.Payments.Relay.Schemas.{ExecuteRequest, QuoteRequest, QuoteResponse, StatusResponse}
  alias Raxol.Payments.Xochi.Client, as: XochiClient

  @type config :: %{
          :base_url => String.t(),
          :auth_token => String.t() | Secret.t() | nil,
          optional(:req_options) => keyword()
        }

  @type error :: {:error, {:http, integer(), term()}} | {:error, term()}

  @doc "Request a Tron cross-chain quote with a deposit address."
  @spec get_quote(config(), QuoteRequest.t()) :: {:ok, QuoteResponse.t()} | error()
  def get_quote(config, %QuoteRequest{} = request) do
    with :ok <- QuoteRequest.validate(request),
         {:ok, req} <- prepare_request(config, :quote, :post, "/relay/quote") do
      req
      |> Req.request(json: QuoteRequest.to_json(request))
      |> handle_response(&QuoteResponse.from_json/1)
    end
  end

  @doc """
  Start execution of a quoted transfer. Returns the initial status.

  Signed requests do not follow redirects. A redirect returns
  `{:error, {:redirect, status}}`. Reconcile the original transfer ID.
  """
  @spec execute(config(), ExecuteRequest.t()) :: {:ok, StatusResponse.t()} | error()
  def execute(config, %ExecuteRequest{} = request) do
    with {:ok, req} <- prepare_execution(config), do: execute_request(req, request)
  end

  @doc false
  @spec prepare_execution(config()) :: {:ok, Req.Request.t()} | error()
  def prepare_execution(config) do
    with {:ok, req} <- prepare_request(config, :execute, :post, "/relay/execute") do
      {:ok, Req.Request.put_private(req, :raxol_prepared_relay_execute, true)}
    end
  end

  @doc false
  @spec execute_request(Req.Request.t(), ExecuteRequest.t()) ::
          {:ok, StatusResponse.t()} | error()
  def execute_request(
        %Req.Request{private: %{raxol_prepared_relay_execute: true}} = req,
        %ExecuteRequest{} = request
      ) do
    req
    |> protect_signed_execute(request.signature)
    |> Req.request(json: ExecuteRequest.to_json(request))
    |> handle_execute_response(request.signature)
  end

  def execute_request(%Req.Request{}, %ExecuteRequest{}),
    do: {:error, :request_preparation_failed}

  @doc "Get transfer status by id."
  @spec get_status(config(), String.t()) :: {:ok, StatusResponse.t()} | error()
  def get_status(config, transfer_id) do
    with {:ok, req} <- prepare_request(config, :read, :get, "/relay/status/#{transfer_id}") do
      req
      |> Req.request()
      |> handle_response(&StatusResponse.from_json/1)
    end
  end

  defp prepare_request(config, operation, method, path) do
    validate_base_url!(config.base_url)
    prepare_transport(config, operation, method, path)
  end

  defp prepare_transport(config, operation, method, path) do
    with :ok <- XochiClient.validate_route_mode(config, operation),
         req <- build_req(config, method, path),
         {:ok, req} <-
           XochiClient.prepare_initial(req, config.base_url, operation, :omit_delegation),
         :ok <- Mandate.validate_preflight_steps(req) do
      {:ok, Mandate.omit_header(req)}
    end
  rescue
    _exception -> {:error, :request_preparation_failed}
  catch
    _kind, _reason -> {:error, :request_preparation_failed}
  end

  defp build_req(config, method, path) do
    options = Map.get(config, :req_options, [])

    [base_url: config.base_url, receive_timeout: 30_000]
    |> Keyword.merge(options)
    |> Req.new()
    |> Req.merge(method: method, url: path)
    |> relay_authorization(options, Map.get(config, :auth_token))
  end

  defp relay_authorization(req, options, token) do
    # Inspect the explicit headers without attaching plugins or consulting Req
    # defaults again. Keep the assembled delegation header for policy checks.
    explicit_headers =
      Req.Request.new()
      |> Req.merge(headers: Keyword.get(options, :headers, []))
      |> Req.Request.get_header("authorization")

    req =
      if Keyword.has_key?(options, :auth),
        do: req,
        else: Req.Request.delete_option(req, :auth)

    req = Req.Request.delete_header(req, "authorization")

    case explicit_headers do
      [] -> put_bearer(req, token)
      values -> Req.merge(req, headers: [{"authorization", values}])
    end
  end

  defp put_bearer(req, nil), do: req
  defp put_bearer(req, %Secret{} = token), do: put_bearer(req, Secret.reveal(token))

  defp put_bearer(req, token) when is_binary(token) or is_list(token),
    do: Req.Request.put_header(req, "authorization", "Bearer #{token}")

  defp protect_signed_execute(req, signature) when is_binary(signature) do
    req
    |> CrossOrigin.stop_redirects()
    |> Req.Request.put_option(:retry, false)
  end

  defp protect_signed_execute(req, _signature), do: req

  defp handle_execute_response({:ok, %Req.Response{status: status}}, signature)
       when is_binary(signature) and status in [301, 302, 303, 307, 308],
       do: {:error, {:redirect, status}}

  defp handle_execute_response(response, _signature),
    do: handle_response(response, &StatusResponse.from_json/1)

  # The host is parsed, not prefix-matched: `http://localhost@evil.example`
  # starts with `http://localhost` and is a plaintext request to evil.example.
  defp validate_base_url!(url) when is_binary(url) do
    case XochiClient.validate_config(%{base_url: url}) do
      :ok -> :ok
      {:error, _} -> refuse_base_url!(url)
    end
  end

  defp validate_base_url!(url), do: refuse_base_url!(url)

  defp refuse_base_url!(url) do
    raise ArgumentError,
          "Relay client requires HTTPS base_url, got: #{Redact.url(url)}"
  end

  defp handle_response({:ok, %Req.Response{status: status, body: body}}, transform)
       when status in 200..299 do
    {:ok, transform.(body)}
  end

  defp handle_response({:ok, %Req.Response{status: status, body: body}}, _transform) do
    {:error, {:http, status, body}}
  end

  defp handle_response({:error, reason}, _transform) do
    {:error, reason}
  end
end
