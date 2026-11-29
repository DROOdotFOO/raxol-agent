defmodule Raxol.CLI.BurritoPayloadTest do
  # The build side of "a binary runs only its own payload": the manifest the
  # Burrito build step embeds, and the wrapper patches that use it. The runtime
  # side (rel/burrito/raxol_payload.zig) is exercised by a built binary.
  # Not async: one test patches the Burrito source under deps/.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  Code.require_file("../../../rel/burrito_payload_manifest.exs", __DIR__)

  alias RaxolCli.BurritoPayloadManifest

  defp build_step!(dir) do
    work_dir = Path.join(dir, "release")
    self_dir = Path.join(dir, "burrito")
    File.mkdir_p!(Path.join(work_dir, "lib/app-1.0/ebin"))
    File.mkdir_p!(Path.join(work_dir, "releases"))
    File.mkdir_p!(Path.join(self_dir, "src"))
    File.write!(Path.join(work_dir, "lib/app-1.0/ebin/b.beam"), "bee")
    File.write!(Path.join(work_dir, "lib/app-1.0/ebin/a.beam"), "a")

    File.write!(Path.join(work_dir, "releases/COOKIE"), "c")
    File.write!(Path.join(work_dir, "releases/empty"), "")

    context = %{work_dir: work_dir, self_dir: self_dir}
    assert BurritoPayloadManifest.execute(context) == context

    src = Path.join(self_dir, "src")

    {File.read!(Path.join(src, "raxol_payload_manifest.txt")),
     File.read!(Path.join(src, "raxol_payload_digest.txt")), src}
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @tag :zig
  test "the manifest lists every file by path, with its XXH3-64 and size", %{tmp_dir: dir} do
    {manifest, _digest, _src} = build_step!(dir)
    lines = String.split(manifest, "\n", trim: true)

    assert Enum.map(lines, &(&1 |> String.split(" ") |> Enum.drop(1))) == [
             ["1", "lib/app-1.0/ebin/a.beam"],
             ["3", "lib/app-1.0/ebin/b.beam"],
             ["1", "releases/COOKIE"],
             ["0", "releases/empty"]
           ]

    assert Enum.all?(lines, &(&1 =~ ~r/^[0-9a-f]{16} /))
    # XXH3-64 of no bytes, seed 0: the reference implementation's test vector.
    assert List.last(lines) == "2d06800538d394c2 0 releases/empty"
  end

  @tag :zig
  test "the digest is the manifest's SHA-256, and the Zig module ships beside it",
       %{tmp_dir: dir} do
    {manifest, digest, src} = build_step!(dir)

    assert digest == sha256(manifest)
    assert File.read!(Path.join(src, "raxol_payload.zig")) =~ "pub fn verify("
    assert File.read!(Path.join(src, "raxol_payload_hash.zig")) =~ "pub fn hashFile("
  end

  @tag :zig
  test "a changed file changes the digest", %{tmp_dir: dir} do
    {_manifest, before, _src} = build_step!(Path.join(dir, "one"))
    File.mkdir_p!(Path.join(dir, "two"))
    {_manifest, same, _src} = build_step!(Path.join(dir, "two"))
    assert before == same

    work_dir = Path.join(dir, "two/release")
    File.write!(Path.join(work_dir, "lib/app-1.0/ebin/a.beam"), "A")
    BurritoPayloadManifest.execute(%{work_dir: work_dir, self_dir: Path.join(dir, "two/burrito")})
    changed = File.read!(Path.join(dir, "two/burrito/src/raxol_payload_digest.txt"))

    refute changed == before
  end

  test "the wrapper patches apply to the Burrito source in deps, and again without change" do
    RaxolCli.MixProject.patch_burrito_launcher(:release)
    wrapper = Path.join([Mix.Project.deps_path(), "burrito", "src", "wrapper.zig"])
    patched = File.read!(wrapper)

    assert patched =~ ~s|const raxol_payload = @import("raxol_payload.zig");|
    assert patched =~ "raxol_payload.DIR_TAG"
    assert patched =~ "raxol_payload.verify(io, arena, install_dir)"

    RaxolCli.MixProject.patch_burrito_launcher(:release)
    assert File.read!(wrapper) == patched
  end

  test "the cleaner patch removes other builds of the same version, and applies once" do
    RaxolCli.MixProject.patch_burrito_launcher(:release)
    maintenance = Path.join([Mix.Project.deps_path(), "burrito", "src", "maintenance.zig"])
    patched = File.read!(maintenance)

    assert patched =~
             "order == .eq and !std.mem.eql(u8, dir.name, std.fs.path.basename(current_install_path))"

    assert patched =~ "} else if (order == .gt) {"

    RaxolCli.MixProject.patch_burrito_launcher(:release)
    assert File.read!(maintenance) == patched
  end
end
