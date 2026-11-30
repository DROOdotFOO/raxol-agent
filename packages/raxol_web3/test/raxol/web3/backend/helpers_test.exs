defmodule Raxol.Web3.Backend.HelpersTest do
  use ExUnit.Case, async: true

  alias Raxol.Web3.Backend.Cache
  alias Raxol.Web3.Backend.Decode
  alias Raxol.Web3.Backend.Paging
  alias Raxol.Web3.Backend.PathSegment
  alias Raxol.Web3.Cursor
  alias Raxol.Web3.Scope

  describe "Decode" do
    test "dig, field, object and rows_of read a wrong-typed value as absent" do
      body = %{"a" => %{"b" => [1]}, "s" => "text"}

      assert Decode.dig(body, ["a", "b"]) == [1]
      assert Decode.dig(body, ["s", "b"]) == nil
      assert Decode.field("not a map", "a") == nil
      assert Decode.object([1]) == %{}
      assert Decode.rows_of(%{}) == []
    end

    test "ok_or maps the reason through the mapper" do
      assert Decode.ok_or({:ok, 1}, :ref) == {:ok, 1}
      assert Decode.ok_or(:error, :ref) == {:error, :ref}

      assert Decode.ok_or(:error, "x:y", &{:unsupported_chain, &1}) ==
               {:error, {:unsupported_chain, "x:y"}}
    end

    test "int and iso8601 are lenient" do
      assert Decode.int("42") == 42
      assert Decode.int(7) == 7
      assert Decode.int("4.2") == nil
      assert Decode.int(nil) == nil
      assert %DateTime{} = Decode.iso8601("2026-09-14T10:39:37Z")
      assert Decode.iso8601("yesterday") == nil
      assert Decode.iso8601(1) == nil
    end

    test "page_rows refuses a non-list where the list belongs" do
      assert Decode.page_rows(nil) == {:ok, []}
      assert Decode.page_rows([1]) == {:ok, [1]}
      assert Decode.page_rows(%{}) == {:error, {:decode_failed, :page}}
    end

    test "json_object carries only the status of a non-2xx" do
      assert Decode.json_object({:ok, %{status: 200, body: ~s({"a":1})}}) == {:ok, %{"a" => 1}}

      assert Decode.json_object({:ok, %{status: 200, body: "[1]"}}) ==
               {:error, {:decode_failed, :not_an_object}}

      assert Decode.json_object({:ok, %{status: 200, body: "<html>"}}) ==
               {:error, {:decode_failed, :json}}

      assert Decode.json_object({:ok, %{status: 403, body: "secret page"}}) ==
               {:error, {:http, 403}}

      assert Decode.json_object({:error, :closed}) == {:error, :closed}
    end
  end

  describe "Paging" do
    test "a minted cursor round-trips only against its own scope and endpoint" do
      scope = Scope.id("https://example.invalid/v0")
      other = Scope.id("https://other.invalid/v0")
      same_host = Scope.id("https://example.invalid/v1")
      {:ok, cursor} = Paging.next_cursor(%{"after" => 5}, scope, :canton_holdings_state)

      assert Paging.cursor_params(cursor, scope, :canton_holdings_state) ==
               {:ok, %{"after" => 5}}

      assert {:error, {:invalid_cursor, _}} =
               Paging.cursor_params(cursor, other, :canton_holdings_state)

      assert {:error, {:invalid_cursor, _}} =
               Paging.cursor_params(cursor, same_host, :canton_holdings_state)

      assert {:error, {:invalid_cursor, _}} = Paging.cursor_params(cursor, scope, :rpc_logs)
      assert Paging.cursor_params(nil, scope, :rpc_logs) == {:ok, %{}}
    end

    test "a non-map is the last page, and an unpaginated read refuses any cursor" do
      assert Paging.next_cursor(nil, "o", :rpc_logs) == {:ok, nil}
      assert Paging.next_cursor([1], "o", :rpc_logs) == {:ok, nil}
      assert Paging.no_cursor(nil) == :ok
      assert Paging.no_cursor("held") == {:error, {:invalid_cursor, :wrong_scope}}
    end
  end

  describe "Paging.next_cursor/3 holds every cursor it mints to Cursor.max_bytes/0" do
    # A source's paging token of every length near the cap, minted as a
    # Solana `before`. Not every cursor length is reachable (unpadded Base64
    # is never 1 mod 4 long), so the test takes the longest mintable at or
    # under the cap and the shortest over it.
    defp mints do
      scope = Scope.id("https://example.invalid/")

      for length <- 2900..3100 do
        token = String.duplicate("z", length)
        {Paging.next_cursor(%{"before" => token}, scope, :solana_address_signatures), token}
      end
    end

    defp cursor_size(token) do
      %{"before" => token}
      |> Cursor.encode(Scope.id("https://example.invalid/"), :solana_address_signatures)
      |> byte_size()
    end

    test "a token that makes the cursor as long as the cap still mints, and a longer one fails" do
      {fits, overflows} =
        Enum.split_with(mints(), fn {_result, token} ->
          cursor_size(token) <= Cursor.max_bytes()
        end)

      {longest, longest_token} = Enum.max_by(fits, fn {_result, token} -> cursor_size(token) end)

      {shortest, shortest_token} =
        Enum.min_by(overflows, fn {_result, token} -> cursor_size(token) end)

      assert cursor_size(longest_token) in (Cursor.max_bytes() - 3)..Cursor.max_bytes()
      assert {:ok, cursor} = longest
      assert byte_size(cursor) <= Cursor.max_bytes()

      # Every cursor minted is one decode/3 accepts.
      assert {:ok, %{"before" => ^longest_token}} =
               Cursor.decode(
                 cursor,
                 Scope.id("https://example.invalid/"),
                 :solana_address_signatures
               )

      assert cursor_size(shortest_token) in (Cursor.max_bytes() + 1)..(Cursor.max_bytes() + 4)
      assert shortest == {:error, {:decode_failed, :paging_token}}
    end

    test "no module mints a cursor except through Paging.next_cursor/3" do
      sources = Path.wildcard(Path.expand("../../../../lib/**/*.ex", __DIR__))
      assert length(sources) > 20, "found no sources to check"

      bypassing =
        for path <- sources,
            not String.ends_with?(path, ["/raxol/web3/cursor.ex", "/raxol/web3/backend/paging.ex"]),
            File.read!(path) =~ ~r/\bCursor\.encode\(/,
            do: Path.relative_to(path, Path.expand("../../../..", __DIR__))

      assert bypassing == []
    end
  end

  describe "Cache.opts/5" do
    test "adds a cache entry only for a classed request on a caching handle" do
      assert [cache: [key: {"s", {:k}}, ttl_ms: ttl], x: 1] =
               Cache.opts([x: 1], "s", true, {:k}, :catalog)

      assert is_integer(ttl)
      assert Cache.opts([x: 1], "s", true, {:k}, nil) == [x: 1]
      assert Cache.opts([x: 1], "s", false, {:k}, :catalog) == [x: 1]

      # Any value but `false` caches, so a stray `cache: nil` never crashes a read.
      assert [cache: _, x: 1] = Cache.opts([x: 1], "s", nil, {:k}, :catalog)
    end
  end

  describe "PathSegment.encode/2" do
    test "an id in the allowlist passes, and nothing else does" do
      hash = "0x" <> String.duplicate("ab", 32)
      assert PathSegment.encode(hash, "hash") == {:ok, hash}
      assert PathSegment.encode("latest", "block") == {:ok, "latest"}
      assert PathSegment.encode("1220abc::def", "update_id") == {:ok, "1220abc%3A%3Adef"}
      assert PathSegment.encode(12, "block") == {:ok, "12"}

      refused =
        [
          ".",
          "..",
          "",
          "...",
          ". ",
          ".. ",
          "..;",
          "..;/x",
          "%2e%2e",
          "%252e",
          "..%00",
          "\u00c0\u00ae",
          <<0xC0, 0xAE>>,
          "%u002e",
          "a/b",
          "a\\b",
          "a?b",
          "a#b",
          "a b",
          "a.b",
          String.duplicate("a", 257),
          -1,
          nil,
          1.5
        ]

      for id <- refused do
        assert PathSegment.encode(id, "hash") == {:error, {:invalid_argument, "hash"}},
               inspect(id)
      end
    end
  end

  describe "Scope.id/2 and Scope.of/2" do
    test "one source is one scope, however its URL is spelled" do
      base = Scope.id("https://Node.Example/v2/KEY")

      assert Scope.id("https://node.example:443/v2/KEY/") == base
      assert Scope.id("HTTPS://node.example/v2/KEY#frag") == base
    end

    test "two sources behind one host are two scopes" do
      scopes =
        Enum.map(
          [
            "https://node.example/v2/KEY-A",
            "https://node.example/v2/KEY-B",
            "https://node.example/eth",
            "https://node.example/polygon",
            "https://node.example/?api-key=A",
            "https://node.example/?api-key=B",
            "https://user:pass@node.example/"
          ],
          &Scope.id/1
        )

      assert length(Enum.uniq(scopes)) == length(scopes)
    end

    test "a credential or tenant in a header is part of the scope" do
      url = "https://node.example/"

      assert Scope.id(url, [{"Authorization", "Bearer A"}, {"x-tenant", "t"}]) ==
               Scope.id(url, [{"x-tenant", "t"}, {"authorization", "Bearer A"}])

      refute Scope.id(url, [{"authorization", "Bearer A"}]) ==
               Scope.id(url, [{"authorization", "Bearer B"}])

      refute Scope.id(url, [{"authorization", "Bearer A"}]) == Scope.id(url)
      assert Scope.of(url, headers: [{"a", "1"}], rate_limit: []) == Scope.id(url, [{"a", "1"}])
    end

    test "a host is lower-cased for ASCII only" do
      # The Kelvin sign folds to `k` under Unicode rules but dials differently.
      refute Scope.id("https://\u212Aey.example/") == Scope.id("https://key.example/")
    end

    test "a scope carries nothing of the URL, and is not a plain digest of it" do
      url = "https://node.example/v2/KEY-not-real"
      scope = Scope.id(url)

      refute scope =~ "KEY"
      refute scope =~ "node.example"

      plain =
        :crypto.hash(:sha256, url) |> binary_part(0, 16) |> Base.url_encode64(padding: false)

      refute scope == plain
    end
  end
end
