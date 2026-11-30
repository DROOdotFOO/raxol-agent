# Release smoke (burrito-build.yml): under `raxol run` a linked process that
# crashes takes the script down, so this must exit 1 without printing.
spawn_link(fn -> raise "linked process crashed" end)
Process.sleep(5_000)
IO.puts("unreachable: the script outlived a linked crash")
