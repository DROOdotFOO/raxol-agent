defmodule Raxol.CLI.RunTest do
  # Sets System.argv/1, which is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Raxol.CLI
  alias Raxol.CLI.Run

  @moduletag :tmp_dir

  setup do
    argv = System.argv()
    on_exit(fn -> System.argv(argv) end)
  end

  defp script!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    path
  end

  # {exit code, stdout, stderr}
  defp run(argv) do
    parent = self()

    stderr =
      capture_io(:stderr, fn ->
        stdout = capture_io(fn -> send(parent, {:code, Run.run(argv)}) end)
        send(parent, {:stdout, stdout})
      end)

    assert_received {:code, code}
    assert_received {:stdout, stdout}
    {code, stdout, stderr}
  end

  describe "a script that finishes" do
    test "gets the arguments after its path and its absolute path as __ENV__.file",
         %{tmp_dir: dir} do
      script!(dir, "argv.exs", ~S"""
      IO.puts(inspect(System.argv()))
      IO.puts(__ENV__.file)
      """)

      relative = Path.relative_to_cwd(Path.join(dir, "argv.exs"))
      {code, out, err} = run([relative, "a", "--b", "c d"])

      assert code == 0
      assert out == ~s(["a", "--b", "c d"]\n) <> Path.join(dir, "argv.exs") <> "\n"
      assert err == ""
    end

    test "owns stdout: only what it prints appears there", %{tmp_dir: dir} do
      path = script!(dir, "quiet.exs", ~S|IO.write("only this")|)

      assert {0, "only this", ""} = run([path])
    end

    test "ends with 0 after exit(:normal) and with n after exit({:shutdown, n})",
         %{tmp_dir: dir} do
      normal = script!(dir, "normal.exs", "exit(:normal)")
      shutdown = script!(dir, "shutdown.exs", "exit({:shutdown, 3})")

      assert {0, "", ""} = run([normal])
      assert {3, "", ""} = run([shutdown])
    end
  end

  describe "a script that fails" do
    test "that cannot be read exits 1 naming the file", %{tmp_dir: dir} do
      missing = Path.join(dir, "missing.exs")
      {code, out, err} = run([missing])

      assert code == 1
      assert out == ""
      assert err =~ "raxol run: cannot read #{missing}"
    end

    test "that does not compile exits 1 with the error on stderr", %{tmp_dir: dir} do
      syntax = script!(dir, "syntax.exs", "defmodule Broken do\n  def f(, do: 1\nend\n")

      undefined =
        script!(dir, "undefined.exs", "defmodule Undefined do\n  def f, do: nope()\nend\n")

      assert {1, "", syntax_err} = run([syntax])
      assert syntax_err =~ "MismatchedDelimiterError"
      assert {1, "", undefined_err} = run([undefined])
      assert undefined_err =~ "CompileError"
    end

    test "that raises exits 1 with the exception on stderr", %{tmp_dir: dir} do
      path = script!(dir, "raises.exs", ~S|raise "boom"|)
      {code, out, err} = run([path])

      assert code == 1
      assert out == ""
      assert err =~ "** (RuntimeError) boom"
    end

    test "that throws or exits abnormally exits 1", %{tmp_dir: dir} do
      thrown = script!(dir, "throws.exs", "throw(:ball)")
      exited = script!(dir, "exits.exs", "exit(:bad)")

      assert {1, "", thrown_err} = run([thrown])
      assert thrown_err =~ ":ball"
      assert {1, "", exited_err} = run([exited])
      assert exited_err =~ ":bad"
    end
  end

  describe "usage" do
    test "no script is a usage error: 64, one line on stderr" do
      assert {64, "", err} = run([])
      assert err =~ "raxol run: no script given; usage: raxol run <script.exs>"
    end

    test "an option before the script is a usage error" do
      assert {64, "", err} = run(["--eval", "IO.puts(1)"])
      assert err =~ "unknown option --eval"
    end

    test "--help explains it, including the user's permissions" do
      for flag <- ~w(--help -h) do
        {code, out, err} = run([flag])

        assert code == 0
        assert err == ""
        assert out =~ "Usage: raxol run <script.exs> [args...]"
        assert out =~ "Nothing is started for it"
        assert out =~ "runs with your permissions"
      end
    end

    test "--help after the script path belongs to the script", %{tmp_dir: dir} do
      path = script!(dir, "args.exs", ~S|IO.write(inspect(System.argv()))|)

      assert {0, ~s(["--help"]), ""} = run([path, "--help"])
    end
  end

  describe "dispatch" do
    test "raxol run reaches the runner" do
      err = capture_io(:stderr, fn -> assert CLI.main(["run"]) == 64 end)
      assert err =~ "raxol run: no script given"
    end
  end
end
