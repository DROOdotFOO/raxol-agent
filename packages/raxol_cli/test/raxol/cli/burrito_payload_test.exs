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

    RaxolCli.MixProject.patch_burrito_launcher(:release)
    assert File.read!(wrapper) == patched
  end

  test "the wrapper hands install and cleanup to raxol_install.zig" do
    RaxolCli.MixProject.patch_burrito_launcher(:release)
    src = Path.join([Mix.Project.deps_path(), "burrito", "src"])
    wrapper = File.read!(Path.join(src, "wrapper.zig"))

    assert wrapper =~ ~s|const raxol_install = @import("raxol_install.zig");|
    assert wrapper =~ "raxol_install.prepare(io, arena, base_install_path, install_dir,"
    refute wrapper =~ "do_clean_old_versions"
    refute wrapper =~ "needs_install"
  end

  test "a patch from a CRLF checkout of mix.exs applies to Burrito's LF source" do
    source = "fn main() void {\n    old();\n}\n"
    patch = {"    old();\r\n}\r\n", "    new();\r\n}\r\n"}

    assert {:ok, patched} = RaxolCli.MixProject.apply_burrito_patch(patch, source)
    assert patched == "fn main() void {\n    new();\n}\n"
    assert RaxolCli.MixProject.apply_burrito_patch(patch, patched) == {:ok, patched}
    assert RaxolCli.MixProject.apply_burrito_patch({"gone();\n", "x"}, source) == :error
  end

  test "a payload with no files fails the build rather than embed an empty manifest",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "empty/release"))

    assert_raise RuntimeError, ~r/an empty manifest would check nothing/, fn ->
      BurritoPayloadManifest.manifest(Path.join(dir, "empty/release"))
    end
  end
end
