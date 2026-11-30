defmodule Raxol.CLI.RunTest do
  # Sets System.argv/1, which is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Raxol.CLI
  alias Raxol.CLI.Run

  @moduletag :tmp_dir

  # The linked-crash scripts make the VM log a crash report, and the console
  # handler can print it after that test's stderr capture has ended, into the
  # next test's. Nothing here asserts on logs, so drop them for this module.
  setup_all do
    %{level: level} = :logger.get_primary_config()
    :ok = :logger.set_primary_config(:level, :none)
    on_exit(fn -> :logger.set_primary_config(:level, level) end)
  end

  setup do
    argv = System.argv()
    on_exit(fn -> System.argv(argv) end)
  end

  defp script!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    path
  end

  # No parent watch unless a test asks for one: an unreadable parent makes
  # `ParentWatch` return :ignore.
  @no_watch [parent_watch: [ppid_fun: &__MODULE__.unreadable_ppid/0]]

  def unreadable_ppid, do: :error

  # {exit code, stdout, stderr}
  defp run(argv, opts \\ @no_watch) do
    capture(fn -> Run.run(argv, opts) end)
  end

  # As the release calls it: from a process that traps exits, which is what
  # `raxol_cli`'s application master is.
  defp run_trapping(argv, opts \\ @no_watch) do
    capture(fn ->
      caller = self()

      spawn(fn ->
        Process.flag(:trap_exit, true)
        send(caller, {:trapping_code, Run.run(argv, opts)})
      end)

      receive do
        {:trapping_code, code} -> code
      after
        10_000 -> flunk("raxol run did not return")
      end
    end)
  end

  defp capture(fun) do
    parent = self()

    stderr =
      capture_io(:stderr, fn ->
        stdout = capture_io(fn -> send(parent, {:code, fun.()}) end)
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

  describe "the script's process" do
    test "does not trap exits, though its caller does", %{tmp_dir: dir} do
      path = script!(dir, "trap.exs", ~S|IO.write(inspect(Process.info(self(), :trap_exit)))|)

      assert {0, "{:trap_exit, false}", ""} = run_trapping([path])
    end

    test "is taken down by a linked crash: exit 1, the exit on stderr", %{tmp_dir: dir} do
      path =
        script!(dir, "linked_crash.exs", ~S"""
        spawn_link(fn -> raise "boom" end)
        Process.sleep(2_000)
        IO.puts("unreachable")
        """)

      {code, out, err} = run_trapping([path])

      assert code == 1
      assert out == ""
      assert err =~ "** (EXIT from #PID<"
      assert err =~ "boom"
    end

    test "a raise inside an awaited Task exits 1", %{tmp_dir: dir} do
      path = script!(dir, "task.exs", ~S[Task.async(fn -> raise "in task" end) |> Task.await()])

      {code, "", err} = run_trapping([path])

      assert code == 1
      assert err =~ "in task"
    end
  end

  describe "the parent watch" do
    test "a watch that fails to start does not stop the script", %{tmp_dir: dir} do
      path = script!(dir, "unwatched.exs", ~S|IO.write("ran")|)
      broken = [parent_watch: [ppid_fun: fn -> raise "no ppid" end]]

      {code, out, _err} = run_trapping([path], broken)

      assert code == 0
      assert out == "ran"
    end

    test "stops the VM with 0 once the launcher is gone", %{tmp_dir: dir} do
      test = self()
      # The first read is the launcher; every later one sees the VM reparented.
      reads = :counters.new(1, [])

      ppid = fn ->
        :counters.add(reads, 1, 1)
        if :counters.get(reads, 1) == 1, do: {:ok, 100}, else: {:ok, 1}
      end

      stop = fn status -> send(test, {:stopped, status}) end
      watch = [parent_watch: [ppid_fun: ppid, stop: stop, interval_ms: 10]]

      path =
        script!(dir, "waits.exs", ~S"""
        receive do
        after
          3_000 -> :ok
        end
        """)

      task = Task.async(fn -> run([path], watch) end)

      assert_receive {:stopped, 0}, 2_500
      assert {0, "", _} = Task.await(task)
    end
  end

  describe "usage" do
    test "no script is a usage error: 64, one line on stderr" do
      assert {64, "", err} = run([])
      assert err =~ "raxol run: no script given; usage: raxol run [--] <script.exs>"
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
        assert out =~ "Usage: raxol run [--] <script.exs> [args...]"
        assert out =~ "Nothing is started for it"
        assert out =~ "runs with your permissions"
      end
    end

    test "-- ends the options, for a path that starts with -", %{tmp_dir: dir} do
      script!(dir, "-dash.exs", ~S|IO.write(inspect(System.argv()))|)
      plain = script!(dir, "plain.exs", ~S|IO.write(inspect(System.argv()))|)

      File.cd!(dir, fn ->
        assert {0, ~s(["-x"]), ""} = run(["--", "-dash.exs", "-x"])
      end)

      assert {0, ~s(["-x"]), ""} = run(["--", plain, "-x"])
      assert {64, "", _} = run(["--"])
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
