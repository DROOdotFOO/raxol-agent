defmodule Raxol.Broker.Executor.Read do
  @moduledoc """
  Read tools on the executor's own session: the context the policy needs
  (`Raxol.Broker.Policy.ContextBuilder`), the account pin, and the order
  and approval lists the kill switch and reconciliation work from.

  Only a tool the session's `Raxol.Broker.Tools.Catalog` classes say is
  `:read` is called; anything else is `{:error, {:tool_refused, tool,
  class}}` and nothing is sent. The answer is read with
  `Raxol.Broker.Response.body/1`.
  """

  alias Raxol.Broker.Executor.Port
  alias Raxol.Broker.Response
  alias Raxol.Broker.Tools.Catalog

  @doc "Call read tool `tool` with `args`; `{:ok, body}` or `{:error, reason}`."
  @spec call(Port.t() | nil, Catalog.session(), String.t(), map(), timeout()) ::
          {:ok, map() | list()} | {:error, term()}
  def call(port, catalog, tool, args, timeout) do
    with :ok <- Catalog.permit(catalog, tool, :read),
         do: Response.body(Port.call(port, tool, args, timeout))
  end

  @max_pages 20

  @doc """
  Every item of a cursored listing: calls `tool` with `args`, then again
  with `"cursor"` set to each page's `next` (see
  `Raxol.Broker.Response.page/2`), at most #{@max_pages} pages. `{:ok,
  items}` only for a complete listing; an unreadable page, a failed call or
  a listing longer than the page limit is `{:error, reason}`, so absence is
  never concluded from part of a list.
  """
  @spec listing(Port.t() | nil, Catalog.session(), String.t(), map(), [String.t()], timeout()) ::
          {:ok, list()} | {:error, term()}
  def listing(port, catalog, tool, args, keys, timeout) do
    case listing_partial(port, catalog, tool, args, keys, timeout) do
      {:ok, items} -> {:ok, items}
      {:error, _items, reason} -> {:error, reason}
    end
  end

  @doc "Read a listing and retain successfully decoded rows for safe cleanup."
  @spec listing_partial(
          Port.t() | nil,
          Catalog.session(),
          String.t(),
          map(),
          [String.t()],
          timeout()
        ) ::
          {:ok, list()} | {:error, list(), term()}
  def listing_partial(port, catalog, tool, args, keys, timeout) do
    case Catalog.permit(catalog, tool, :read) do
      :ok -> pages(port, tool, args, keys, timeout, @max_pages, [], [])
      {:error, reason} -> {:error, [], reason}
    end
  end

  defp pages(_port, tool, _args, _keys, _timeout, 0, acc, _seen),
    do: {:error, flatten(acc), {:too_many_pages, tool}}

  defp pages(port, tool, args, keys, timeout, left, acc, seen) do
    case Response.page_partial(Port.call(port, tool, args, timeout), keys) do
      {:ok, items, nil} ->
        {:ok, flatten([items | acc])}

      {:ok, items, next} ->
        if next in seen do
          {:error, flatten([items | acc]), :repeated_cursor}
        else
          pages(
            port,
            tool,
            Map.put(args, "cursor", next),
            keys,
            timeout,
            left - 1,
            [items | acc],
            [next | seen]
          )
        end

      {:error, items, reason} ->
        {:error, flatten([items | acc]), reason}

      {:error, reason} ->
        {:error, flatten(acc), reason}
    end
  end

  defp flatten(pages), do: Enum.concat(Enum.reverse(pages))
end
