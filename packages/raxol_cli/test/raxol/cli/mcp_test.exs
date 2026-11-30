defmodule Raxol.CLI.MCPTest do
  # The refusals read process-wide env (RAXOL_CLI_INSTALL_DIR, :raxol_cli env).
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Raxol.CLI.MCP

  @ctx %{conn_id: :default, transport: :stdio}

  describe "authorize/3" do
    test "refuses raxol_start given a path, whatever its value" do
      for path <- ["examples/demo.exs", "/etc/x.exs", nil] do
        assert {:deny, reason} =
                 MCP.authorize("raxol_start", %{"path" => path, "id" => "p"}, @ctx)

        assert reason =~ ~s("path" is refused)
      end
    end

    test "allows raxol_start by module, and other tools" do
      module = %{"module" => "Raxol.Playground.Demos.TableDemo", "id" => "t"}
      assert MCP.authorize("raxol_start", module, @ctx) == :allow
      assert MCP.authorize("raxol_screenshot", %{"id" => "t"}, @ctx) == :allow
      assert MCP.authorize("t.table.sort", %{}, @ctx) == :allow
    end
  end

  describe "authorize_read/3" do
    test "allows the listing methods" do
      for method <- ~w(tools/list resources/list prompts/list) do
        assert MCP.authorize_read(method, %{}, @ctx) == :allow
      end
    end

    test "denies reads of anything but a session this VM runs" do
      assert {:deny, _} =
               MCP.authorize_read("resources/read", %{"uri" => "raxol://docs/README.md"}, @ctx)

      assert {:deny, reason} =
               MCP.authorize_read(
                 "resources/read",
                 %{"uri" => "raxol://session/nope/widgets"},
                 @ctx
               )

      assert reason =~ ~s("nope")
      assert {:deny, _} = MCP.authorize_read("resources/read", %{"uri" => 42}, @ctx)
      assert {:deny, _} = MCP.authorize_read("completion/complete", %{}, @ctx)
      assert {:deny, _} = MCP.authorize_read("logging/setLevel", %{"level" => "debug"}, @ctx)
    end

    test "subscribes only to sessions this VM runs" do
      uri = %{"uri" => "raxol://session/nope/widgets"}

      for method <- ~w(resources/subscribe resources/unsubscribe) do
        assert {:deny, reason} = MCP.authorize_read(method, uri, @ctx)
        assert reason =~ ~s(no session "nope")
      end
    end

    test "leaves an agent journal read to the resource, and nothing else of an agent" do
      journal = %{"uri" => "raxol://agent/c1/journal"}
      assert MCP.authorize_read("resources/read", journal, @ctx) == :allow

      for method <- ~w(resources/subscribe resources/unsubscribe) do
        assert {:deny, _} = MCP.authorize_read(method, journal, @ctx)
      end

      for uri <- ~w(raxol://agent/c1 raxol://agent/c1/model raxol://agent/../journal
                    raxol://agent/a/b/journal raxol://agent//journal) do
        assert {:deny, _} = MCP.authorize_read("resources/read", %{"uri" => uri}, @ctx)
      end
    end
  end

  describe "run/1 refusals" do
    setup do
      mode = System.get_env("RAXOL_MODE")

      on_exit(fn ->
        System.delete_env("RAXOL_CLI_INSTALL_DIR")
        if mode, do: System.put_env("RAXOL_MODE", mode), else: System.delete_env("RAXOL_MODE")
        Application.delete_env(:raxol_cli, :mcp_boot)
      end)
    end

    test "refuses while RAXOL_CLI_INSTALL_DIR is set" do
      System.put_env("RAXOL_CLI_INSTALL_DIR", "")
      err = capture_io(:stderr, fn -> assert MCP.run([]) == 1 end)
      assert err =~ "RAXOL_CLI_INSTALL_DIR is set"
    end

    test "refuses unknown arguments with a usage line" do
      err = capture_io(:stderr, fn -> assert MCP.run(["--derived", "x"]) == 64 end)
      assert err =~ "unknown arguments --derived x"
      assert err =~ "usage: raxol mcp"
    end

    test "refuses when the VM did not boot for MCP" do
      err = capture_io(:stderr, fn -> assert MCP.run([]) == 1 end)
      assert err =~ "did not boot for MCP"
    end

    test "refuses a version it is not" do
      Application.put_env(:raxol_cli, :mcp_boot, true)
      err = capture_io(:stderr, fn -> assert MCP.run(["--expect-version", "0.0.0"]) == 1 end)
      assert err =~ "this is raxol #{Raxol.CLI.version()}, not the expected 0.0.0"
    end

    test "refuses when RAXOL_MODE names another mode" do
      Application.put_env(:raxol_cli, :mcp_boot, true)
      System.put_env("RAXOL_MODE", "minimal")
      err = capture_io(:stderr, fn -> assert MCP.run([]) == 1 end)
      assert err =~ "RAXOL_MODE=minimal overrides the MCP boot mode"
    end

    test "a VM booted for MCP runs no other command" do
      Application.put_env(:raxol_cli, :mcp_boot, true)

      for argv <- [["--version"], ["run", "script.exs"], ["run", "--help"]] do
        err =
          capture_io(:stderr, fn ->
            assert capture_io(fn -> assert Raxol.CLI.main(argv) == 1 end) == ""
          end)

        assert err =~ "booted for `raxol mcp`", "#{inspect(argv)} was not refused"
      end
    end
  end

  describe "drop_fd0_takeover/2" do
    # The runtime's text, as it logged it under raxol mcp 2.9.2 on macOS.
    @takeover "driver_select(0x00000009fb188358, 0, ERL_DRV_READ ERL_DRV_USE, 1) by fd (0/1) " <>
                "driver #Port<0.2> stealing control of fd=0 from resource prim_tty:tty " <>
                "with in-pid <0.68.0>\n"

    setup do
      :ok = :logger.add_primary_filter(:fd0_test, {&MCP.drop_fd0_takeover/2, []})
      on_exit(fn -> :logger.remove_primary_filter(:fd0_test) end)
    end

    test "drops the runtime's fd 0 takeover error, logged as the runtime logs it" do
      log =
        capture_log(fn ->
          :logger.error(~c"~s~n", [String.to_charlist(@takeover)])
          :logger.error(~c"~s~n", [@takeover])
        end)

      refute log =~ "stealing control"
    end

    test "keeps every other event, the same text in another shape or level included" do
      log =
        capture_log(fn ->
          :logger.error(~c"~s~n", [~c"driver_select stealing control of fd=3 from resource x"])
          :logger.error(~c"~p~n", [@takeover])
          :logger.warning(~c"~s~n", [String.to_charlist(@takeover)])
          :logger.error("plain " <> @takeover)
        end)

      assert log =~ "fd=3 from resource x"
      assert log =~ "plain driver_select"
      assert length(String.split(log, "stealing control")) == 5
    end
  end
end
