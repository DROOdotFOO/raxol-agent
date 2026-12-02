defmodule Raxol.Broker.Executor.LiveSessionTest do
  @moduledoc """
  The executor's session built from the stored credential, against the Fake
  behind its bearer gate and the recorded token endpoint.
  """
  use ExUnit.Case, async: true

  alias Raxol.Agent.Auth.Credential
  alias Raxol.Broker.{CredentialStore, Executor, Intent, Journal, Mode, Session}
  alias Raxol.Broker.MCP.{Client, Fake}
  alias Raxol.Broker.Policy.Context
  alias Raxol.Broker.Test.{AuthServer, Broker, Fixtures, MemoryKeys}

  @moduletag :capture_log

  setup do
    ctx = Broker.journal!()
    token = Fixtures.load("token_response")
    refreshed = Fixtures.load("refresh_response")
    auth = AuthServer.start()

    store = [
      path: Path.join(ctx.base, "robinhood.credential"),
      key_provider: {MemoryKeys, agent: MemoryKeys.start()}
    ]

    credential = %Credential{
      provider: :robinhood,
      issuer: "https://agent.robinhood.com/mcp/trading",
      client_id: Fixtures.load("registration_response")["client_id"],
      access_token: token["access_token"],
      refresh_token: token["refresh_token"],
      expires_at: DateTime.add(DateTime.utc_now(), 810_101, :second)
    }

    :ok = CredentialStore.put(credential, store)
    AuthServer.issue_refresh(auth, token["refresh_token"])

    Map.merge(ctx, %{
      token: token,
      refreshed: refreshed,
      auth: auth,
      store: store,
      fake: Fake.start(accept: [token["access_token"]], quotes: %{"AAPL" => "125"})
    })
  end

  defp executor!(ctx) do
    Broker.executor!(ctx.journal, ctx.fake,
      mode: :live,
      session: Fake.session(ctx.fake),
      credential: [store: ctx.store, auth: [http_fn: AuthServer.http_fn(ctx.auth)]]
    )
  end

  defp place!(executor, id) do
    {:ok, intent} =
      Intent.limit(:buy, "AAPL", Decimal.new("1"), Decimal.new("125"), provenance: :human, id: id)

    Executor.run(executor, intent, %Context{quotes: %{"AAPL" => Decimal.new("125")}})
  end

  test "the session carries the stored credential's bearer", ctx do
    executor = executor!(ctx)
    :ok = Raxol.Broker.Test.Broker.arm!(ctx.journal)

    assert {:ok, %{status: :placed}} = place!(executor, "live-a")
    assert AuthServer.refresh_count(ctx.auth) == 0
  end

  test "a token refused at connect is refreshed, stored, and the session reconnects", ctx do
    Fake.accept(ctx.fake, [ctx.refreshed["access_token"]])
    executor = executor!(ctx)
    :ok = Raxol.Broker.Test.Broker.arm!(ctx.journal)

    assert AuthServer.refresh_count(ctx.auth) == 1
    assert {:ok, stored} = CredentialStore.fetch(ctx.store)
    assert stored.access_token == ctx.refreshed["access_token"]
    assert {:ok, %{status: :placed}} = place!(executor, "live-b")
  end

  test "a refused refresh disarms; a new sign-in reconnects, and orders wait for a fresh arm",
       ctx do
    :ok = Raxol.Broker.Test.Broker.arm!(ctx.journal)
    auth = AuthServer.start(refresh_status: 400)
    Fake.accept(ctx.fake, [ctx.refreshed["access_token"]])
    Fake.inject(ctx.fake, [{"initialize", :hold}])

    executor =
      start_supervised!(
        {Executor,
         journal: ctx.journal,
         session: Fake.session(ctx.fake),
         account_number: "FAKE-0001",
         policy: Broker.policy(),
         mode: :live,
         clock: &Broker.t0/0,
         credential: [store: ctx.store, auth: [http_fn: AuthServer.http_fn(auth)]]}
      )

    :erlang.trace(executor, true, [:receive])
    Fake.release(ctx.fake)

    assert_receive {:trace, ^executor, :receive, {_ref, {:error, {:token_rejected, 400, _}}}},
                   5_000

    _ = :sys.get_state(executor)

    assert {:ok, :disarmed, %{"reason" => "reauth_required"}} = Journal.mode(ctx.journal)

    :ok = Raxol.Broker.HaltRequest.request(ctx.path)

    for _retry <- 1..2 do
      send(executor, :refresh_due)

      assert_receive {:trace, ^executor, :receive, {_ref, {:error, {:token_rejected, 400, _}}}},
                     5_000

      :sys.get_state(executor)
    end

    reauth_disarms = fn ->
      for %{"type" => "mode", "reason" => "reauth_required"} = record <- Broker.records(ctx.path),
          do: record
    end

    assert length(reauth_disarms.()) == 1
    File.rm!(Raxol.Broker.HaltRequest.path(ctx.path))

    :ok = Raxol.Broker.Test.Broker.arm!(ctx.journal)
    send(executor, :refresh_due)

    assert_receive {:trace, ^executor, :receive, {_ref, {:error, {:token_rejected, 400, _}}}},
                   5_000

    :sys.get_state(executor)
    assert length(reauth_disarms.()) == 2

    # Signing in again stores a new credential; the next refresh takes it over.
    signed_in = %Credential{
      provider: :robinhood,
      client_id: "c",
      access_token: "signed-in-again",
      refresh_token: "r2",
      expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    }

    :ok = CredentialStore.put(signed_in, ctx.store)
    Fake.accept(ctx.fake, ["signed-in-again"])
    send(executor, :refresh_due)
    assert :ok = Executor.await_port(executor, 5_000)

    assert place!(executor, "after-sign-in") == {:error, :not_armed}
    :ok = Raxol.Broker.Test.Broker.arm!(ctx.journal)
    assert {:ok, %{status: :placed}} = place!(executor, "after-arm")
  end

  test "a proven refresh carries the arm to the rotated bearer and across restart", ctx do
    executor = executor!(ctx)
    :ok = Broker.arm!(ctx.journal)
    {:ok, :armed, before} = Journal.mode(ctx.journal)

    Fake.accept(ctx.fake, [ctx.refreshed["access_token"]])
    refresh_executor(executor, :refresh)
    assert :ok = Executor.await_port(executor)

    assert {:ok, :armed, %{"session_transition" => "refresh"} = after_refresh} =
             Journal.mode(ctx.journal)

    refute before["session_binding"] == after_refresh["session_binding"]
    assert {:ok, %{status: :placed}} = place!(executor, "rotated")
    GenServer.stop(executor)
    assert {:ok, %{status: :placed}} = place!(executor!(ctx), "rotated-restart")
  end

  test "a refused refresh append fences placement and retries the same rotation", ctx do
    executor = executor!(ctx)
    :ok = Broker.arm!(ctx.journal)
    assert {:ok, %{status: :placed}} = place!(executor, "before-refresh-refusal")
    [%{"order_id" => order_id}] = Fake.orders(ctx.fake)
    before = Journal.executor_authorization(ctx.journal)
    %{handle: %{writer: writer}} = :sys.get_state(ctx.journal)

    refusal =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:append_many, [%{"session_transition" => "refresh"}]}} ->
            GenServer.reply(from, {:error, :simulated_write_refusal})
        end
      end)

    :sys.replace_state(ctx.journal, &put_in(&1.handle.writer, refusal))
    Fake.accept(ctx.fake, [ctx.refreshed["access_token"]])
    refresh_executor(executor, :refresh)

    assert %{pending_session: {%Credential{}, :refresh}} = :sys.get_state(executor)
    assert Journal.executor_authorization(ctx.journal) == before
    assert {:ok, :armed, %{"session_binding" => previous}} = Journal.mode(ctx.journal)
    assert previous == before["session_binding"]
    :sys.replace_state(ctx.journal, &put_in(&1.handle.writer, writer))

    assert {:error, :not_armed} = place!(executor, "during-transition")
    :erlang.trace(executor, true, [:receive])
    assert_receive {:trace, ^executor, :receive, :retry_session_transition}, 5_000
    assert [] == Executor.parked(executor)
    assert %{pending_session: nil, binding: binding} = :sys.get_state(executor)
    assert binding == Journal.executor_authorization(ctx.journal)
    assert {:ok, :armed, %{"session_binding" => next}} = Journal.mode(ctx.journal)
    assert next == binding["session_binding"]
    refute next == previous
    assert :ok = Executor.await_port(executor)
    assert AuthServer.refresh_count(ctx.auth) == 1

    :ok = Mode.disarm("operator", journal: ctx.journal)
    {:ok, cancel} = Intent.cancel(order_id, provenance: :human)
    assert {:ok, %{status: :placed}} = Executor.run(executor, cancel, %Context{})
    assert [%{"state" => "cancelled"}] = Fake.orders(ctx.fake)
  end

  test "same registration replacement needs a fresh arm on takeover and on startup", ctx do
    executor = executor!(ctx)
    :ok = Broker.arm!(ctx.journal)
    {:ok, old} = CredentialStore.fetch(ctx.store)
    first = %{old | access_token: "replacement-session-one"}
    :ok = CredentialStore.put(first, ctx.store)
    Fake.accept(ctx.fake, [first.access_token])

    refresh_executor(executor, :replacement)
    assert :ok = Executor.await_port(executor)
    assert {:error, :not_armed} = place!(executor, "replacement-takeover")
    assert {:ok, :disarmed, %{"reason" => "credential_changed"}} = Journal.mode(ctx.journal)
    assert AuthServer.refresh_count(ctx.auth) == 0

    :ok = Broker.arm!(ctx.journal)
    GenServer.stop(executor)
    next = %{old | access_token: "replacement-session-two"}
    :ok = CredentialStore.put(next, ctx.store)
    Fake.accept(ctx.fake, [next.access_token])
    assert {:error, :not_armed} = place!(executor!(ctx), "replacement-on-start")
    assert Fake.calls(ctx.fake, "place_") == []
  end

  test "matching managed sessions arm with explicit consent", ctx do
    {:ok, credential} = CredentialStore.fetch(ctx.store)
    fake = Fake.start(accept: [credential.access_token], trade_approvals: true)
    executor = executor!(%{ctx | fake: fake})
    client = start_supervised!({Client, Fake.client_opts(fake, credential: credential)})
    assert {:ok, _} = Client.list_tools(client)

    assert {:ok, _} =
             Mode.arm(
               journal: ctx.journal,
               client: client,
               account: "FAKE-0001",
               policy_path: Broker.policy_file!(ctx.base),
               confirm: fn _ -> "ARM" end
             )

    assert {:ok, %{status: :pending_approval}} = place!(executor, "confirmed-session")
  end

  test "a read client presenting a different bearer cannot arm the executor", ctx do
    executor = executor!(ctx)
    {:ok, old} = CredentialStore.fetch(ctx.store)
    other = %{old | access_token: "separate-client-session"}
    Fake.accept(ctx.fake, [old.access_token, other.access_token])
    client = start_supervised!({Client, Fake.client_opts(ctx.fake, credential: other)})
    assert {:ok, _} = Client.list_tools(client)

    assert {:error, :executor_configuration_mismatch} =
             Mode.arm(
               journal: ctx.journal,
               client: client,
               account: "FAKE-0001",
               policy_path: Broker.policy_file!(ctx.base),
               confirm: fn _ -> flunk("unexpected prompt") end
             )

    assert {:error, :not_armed} = place!(executor, "unchecked-bearer")
  end

  test "a raw live session is usable for cleanup but has no placement authorization", ctx do
    Fake.accept(ctx.fake, nil)
    executor = Broker.executor!(ctx.journal, ctx.fake)
    :ok = Broker.arm!(ctx.journal)
    assert {:ok, %{status: :placed}} = place!(executor, "before-session-replacement")
    [%{"order_id" => order_id}] = Fake.orders(ctx.fake)
    GenServer.stop(executor)

    session = Fake.session(ctx.fake)
    exchange = session[:exchange]

    raw =
      Keyword.put(session, :exchange, fn vetted, request, opts ->
        exchange.(vetted, request, opts)
      end)

    executor = Broker.executor!(ctx.journal, ctx.fake, mode: :live, session: raw)
    client = start_supervised!({Client, Fake.client_opts(ctx.fake)})
    assert {:ok, _} = Client.list_tools(client)

    assert {:error, :unverified_arming_session} =
             Mode.arm(
               journal: ctx.journal,
               client: client,
               account: "FAKE-0001",
               policy_path: Broker.policy_file!(ctx.base),
               confirm: fn _ -> flunk("unexpected prompt") end
             )

    assert {:error, :not_armed} = place!(executor, "unverified-session")
    {:ok, cancel} = Intent.cancel(order_id, provenance: :human)
    assert {:ok, %{status: :placed}} = Executor.run(executor, cancel, %Context{})
  end

  defp refresh_executor(executor, origin) do
    :erlang.trace(executor, true, [:receive])
    send(executor, :refresh_due)
    assert_receive {:trace, ^executor, :receive, {_ref, {:ok, %Credential{}, ^origin}}}, 5_000
    :erlang.trace(executor, false, [:receive])
    :sys.get_state(executor)
  end

  test "a refresh takes over a newer credential another session stored", ctx do
    {:ok, held} = CredentialStore.fetch(ctx.store)

    newer = %Credential{
      provider: :robinhood,
      client_id: "c",
      access_token: "other-session-token",
      refresh_token: "r",
      expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    }

    :ok = CredentialStore.put(newer, ctx.store)
    auth = [http_fn: AuthServer.http_fn(ctx.auth)]

    assert {:ok, %Credential{access_token: "other-session-token"}} =
             Session.refresh(held, ctx.store, auth)

    assert AuthServer.refresh_count(ctx.auth) == 0
  end
end
