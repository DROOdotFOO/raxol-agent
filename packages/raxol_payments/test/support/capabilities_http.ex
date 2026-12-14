defmodule Raxol.Payments.Test.CapabilitiesHTTP do
  @moduledoc false

  def start(plug) do
    ref = make_ref()

    ExUnit.Callbacks.start_supervised!(
      {Plug.Cowboy,
       scheme: :http, plug: {__MODULE__, plug}, ip: {127, 0, 0, 1}, port: 0, ref: ref}
    )

    %{base_url: "http://127.0.0.1:#{:ranch.get_port(ref)}"}
  end

  def init(plug), do: plug
  def call(conn, plug), do: plug.(conn)
end
