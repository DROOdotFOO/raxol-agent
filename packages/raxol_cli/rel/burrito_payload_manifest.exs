defmodule RaxolCli.BurritoPayloadManifest do
  @moduledoc false
  # A Burrito build step (`mix.exs`, `extra_steps: [build: [pre: [...]]]`).
  # It runs after Burrito has patched the release it is about to pack, so it
  # sees exactly the files the payload carries.
  #
  # It writes into Burrito's Zig sources, for `rel/burrito/raxol_payload.zig`
  # to embed: `raxol_payload_manifest.txt`, one `<xxh3-64> <size> <path>` line
  # per file, sorted by path, and `raxol_payload_digest.txt`, the manifest's
  # SHA-256. The file hashes come from `rel/burrito/payload_hash.zig`, run
  # with the Zig Burrito already needs, through the same code the wrapper
  # checks them with (raxol_payload_hash.zig). The patched wrapper names the
  # unpack directory after the digest and checks the unpacked files against
  # the manifest before it runs them.

  @zig_dir Path.expand("burrito", __DIR__)
  @zig_sources ~w(raxol_payload.zig raxol_payload_hash.zig raxol_install.zig)

  def execute(context) do
    src = Path.join(context.self_dir, "src")
    manifest = manifest(context.work_dir)
    digest = :crypto.hash(:sha256, manifest) |> Base.encode16(case: :lower)

    File.write!(Path.join(src, "raxol_payload_manifest.txt"), manifest)
    File.write!(Path.join(src, "raxol_payload_digest.txt"), digest)
    for file <- @zig_sources, do: File.cp!(Path.join(@zig_dir, file), Path.join(src, file))

    Burrito.Builder.Log.info(
      :step,
      "Payload manifest: #{length(String.split(manifest, "\n", trim: true))} files, digest #{digest}"
    )

    context
  end

  @doc false
  # The manifest text for the files under `root`. Public for its test.
  def manifest(root) do
    root = slashed(root)

    relative =
      root
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.sort()

    if relative == [],
      do: raise("no payload files under #{root}; an empty manifest would check nothing")

    if Enum.any?(relative, &String.contains?(&1, ["\n", "\r"])),
      do: raise("a payload path holds a line break; the manifest cannot list it")

    hashes = hash_files(Enum.map(relative, &Path.join(root, &1)))

    relative
    |> Enum.zip(hashes)
    |> Enum.map_join(fn {path, {hash, size}} ->
      ^size = File.stat!(Path.join(root, path)).size
      "#{hash} #{size} #{path}\n"
    end)
  end

  # `[{xxh3_hex, size}]`, one per path, from `zig run payload_hash.zig`.
  # Burrito's work dir on Windows mixes separators
  # (`C:\Users\RUNNER~1\AppData\Local\Temp/burrito_build_...`), and
  # Path.wildcard reads only `/`: it matched nothing, so the Windows manifest
  # was empty and the binary checked no file. Elsewhere `\` is a file name
  # character, so only Windows paths are rewritten.
  defp slashed(path) do
    case :os.type() do
      {:win32, _} -> String.replace(path, "\\", "/")
      _ -> path
    end
  end

  defp hash_files(paths) do
    zig = System.find_executable("zig") || raise "the payload manifest needs zig on PATH"
    # In the build tree, not the shared temp directory, where a planted
    # symlink under a guessable name would redirect the write.
    list = Path.join(Mix.Project.build_path(), "raxol_payload_files_#{System.unique_integer([:positive])}")
    File.write!(list, Enum.map_join(paths, &(&1 <> "\n")))

    try do
      tool = Path.join(@zig_dir, "payload_hash.zig")

      case System.cmd(zig, ["run", "-O", "ReleaseFast", tool, "--", list], stderr_to_stdout: false) do
        {out, 0} -> parse_hashes(out, length(paths))
        {out, status} -> raise "payload_hash.zig exited #{status}: #{out}"
      end
    after
      File.rm(list)
    end
  end

  defp parse_hashes(out, expected) do
    hashes =
      for line <- String.split(out, "\n", trim: true) do
        [hash, size] = String.split(line, " ")
        16 = byte_size(hash)
        {hash, String.to_integer(size)}
      end

    if length(hashes) != expected,
      do: raise("payload_hash.zig hashed #{length(hashes)} files, expected #{expected}")

    hashes
  end
end
