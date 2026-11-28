defmodule RaxolCli.BurritoPayloadManifest do
  @moduledoc false
  # A Burrito build step (`mix.exs`, `extra_steps: [build: [pre: [...]]]`).
  # It runs after Burrito has patched the release it is about to pack, so it
  # sees exactly the files the payload carries.
  #
  # It writes into Burrito's Zig sources, for `rel/burrito/raxol_payload.zig`
  # to embed: `raxol_payload_manifest.txt`, one `<sha256> <size> <path>` line
  # per file, sorted by path, and `raxol_payload_digest.txt`, the manifest's
  # own SHA-256. The patched wrapper names the unpack directory after that
  # digest and checks the unpacked files against the manifest before it runs
  # them.

  @zig_module Path.expand("burrito/raxol_payload.zig", __DIR__)

  def execute(context) do
    src = Path.join(context.self_dir, "src")
    manifest = manifest(context.work_dir)
    digest = :crypto.hash(:sha256, manifest) |> Base.encode16(case: :lower)

    File.write!(Path.join(src, "raxol_payload_manifest.txt"), manifest)
    File.write!(Path.join(src, "raxol_payload_digest.txt"), digest)
    File.cp!(@zig_module, Path.join(src, "raxol_payload.zig"))

    Burrito.Builder.Log.info(
      :step,
      "Payload manifest: #{length(String.split(manifest, "\n", trim: true))} files, digest #{digest}"
    )

    context
  end

  defp manifest(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
    |> Enum.map_join(&line(root, &1))
  end

  defp line(root, relative) do
    path = Path.join(root, relative)

    if String.contains?(relative, ["\n", "\r"]),
      do: raise("payload path #{inspect(relative)} cannot go in the manifest")

    hex =
      path
      |> File.stream!(65_536)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    "#{hex} #{File.stat!(path).size} #{relative}\n"
  end
end
