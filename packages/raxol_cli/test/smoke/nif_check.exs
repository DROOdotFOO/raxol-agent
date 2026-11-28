# Release smoke, run as `raxol run nif_check.exs` (burrito-build.yml): both of
# raxol_payments' NIFs load in this binary and answer from native code. Uses no
# key and signs nothing: a hash of the empty string, and a signature check of
# garbage that secp256k1 must refuse.
expected_keccak = "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"

keccak = ExKeccak.hash_256("") |> Base.encode16(case: :lower)

unless keccak == expected_keccak do
  raise "keccak256(\"\") is #{keccak}, expected #{expected_keccak}"
end

IO.puts("keccak256(\"\") = #{keccak}")

# 32-byte message, 64-byte signature, 65-byte uncompressed key, all garbage.
refusal =
  ExSecp256k1.Impl.verify(
    :binary.copy(<<1>>, 32),
    :binary.copy(<<2>>, 64),
    :binary.copy(<<4>>, 65)
  )

unless refusal == {:error, :invalid_public_key} do
  raise "secp256k1 verify(garbage) returned #{inspect(refusal)}"
end

IO.puts("secp256k1 verify(garbage) = #{inspect(refusal)}")

for module <- [ExKeccak, ExSecp256k1.Impl] do
  {:file, path} = :code.is_loaded(module)
  IO.puts("#{inspect(module)} loaded from #{path}")
end

IO.puts("code mode: #{:code.get_mode()}")
