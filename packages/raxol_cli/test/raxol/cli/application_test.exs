defmodule Raxol.CLI.ApplicationTest do
  use ExUnit.Case, async: true

  alias Raxol.CLI.Application, as: CLIApplication

  describe "command_apps/1" do
    test "raxol run starts nothing for its script" do
      assert CLIApplication.command_apps(["run", "script.exs"]) == []
      assert CLIApplication.command_apps(["run"]) == []
    end

    test "every other command starts the applications raxol_cli lists as optional" do
      optional = Application.spec(:raxol_cli, :optional_applications)

      for app <- [:raxol, :raxol_agent, :raxol_agent_client_protocol, :inets, :ssl] do
        assert app in optional
      end

      for argv <- [[], ["mcp"], ["acp"], ["help"], ["--version"], ["runx"]] do
        assert CLIApplication.command_apps(argv) == optional
      end
    end

    test "raxol_cli requires only logger beyond the language apps" do
      required =
        Application.spec(:raxol_cli, :applications) --
          Application.spec(:raxol_cli, :optional_applications)

      assert Enum.sort(required) == [:elixir, :kernel, :logger, :stdlib]
    end
  end
end
