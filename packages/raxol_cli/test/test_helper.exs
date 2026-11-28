# `:integration` boots `raxol mcp` as an OS process; CI runs it in its own step
# (ci.yml, "Run raxol mcp subprocess tests").
# `:zig` runs the payload manifest's Zig helper; it needs Zig on PATH, which
# the release builds have (packages/raxol_cli/mise.toml) and the package job
# does not.
zig = if System.find_executable("zig"), do: [], else: [:zig]
ExUnit.start(exclude: [:integration | zig])
