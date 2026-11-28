defmodule Raxol.CLI.ApplicationTest do
  use ExUnit.Case, async: true

  alias Raxol.CLI.Application, as: CLIApplication

  describe "command_apps/1" do
    test "raxol run starts nothing for its script" do
      assert CLIApplication.command_apps(["run", "script.exs"]) == []
      assert CLIApplication.command_apps(["run"]) == []
    end

    test "every other command starts the command applications" do
      command_apps = Application.fetch_env!(:raxol_cli, :command_apps)

      for app <- [:raxol, :raxol_agent, :raxol_agent_client_protocol, :inets, :ssl] do
        assert app in command_apps
      end

      for argv <- [[], ["mcp"], ["acp"], ["help"], ["--version"], ["runx"]] do
        assert CLIApplication.command_apps(argv) == command_apps
      end
    end

    test "no command starts raxol_payments, which ships as an optional application" do
      assert :raxol_payments in Application.spec(:raxol_cli, :optional_applications)

      for argv <- [[], ["mcp"], ["acp"], ["doctor"], ["update"], ["run", "x.exs"]] do
        refute :raxol_payments in CLIApplication.command_apps(argv)
      end

      # Nor any application that only payments brings.
      for app <- [:ex_keccak, :ex_secp256k1, :rustler_precompiled] do
        refute app in Application.fetch_env!(:raxol_cli, :command_apps)
      end
    end

    test "the command applications are all optional applications of raxol_cli" do
      optional = Application.spec(:raxol_cli, :optional_applications)

      for app <- Application.fetch_env!(:raxol_cli, :command_apps), do: assert(app in optional)
    end

    test "raxol_cli requires only logger beyond the language apps" do
      required =
        Application.spec(:raxol_cli, :applications) --
          Application.spec(:raxol_cli, :optional_applications)

      assert Enum.sort(required) == [:elixir, :kernel, :logger, :stdlib]
    end
  end
end
