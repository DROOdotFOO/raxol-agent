defmodule Raxol.Broker.AgentTurn.Lease do
  @moduledoc false

  @type t :: {pid(), pid(), integer()}

  def check(nil), do: :ok

  def check({owner, worker, deadline})
      when is_pid(owner) and is_pid(worker) and is_integer(deadline) do
    if local_alive?(owner) and local_alive?(worker) and
         System.monotonic_time(:millisecond) < deadline,
       do: :ok,
       else: {:error, :turn_deadline}
  end

  def check(_invalid), do: {:error, :turn_deadline}

  defp local_alive?(pid), do: node(pid) == node() and Process.alive?(pid)
end
