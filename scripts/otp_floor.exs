import Config

# The toolchain floor is Erlang/OTP 27, whichever Elixir `mix.exs` accepts:
# ranch 2.4 and cowlib 2.22 use `maybe` expressions, which compile by default
# only from OTP 27, so on OTP 26 the build dies inside `ranch_tcp.erl` with no
# hint about the toolchain. Each package that pulls them in imports this first
# from `config/config.exs`, which Mix evaluates before compiling any dependency.
# A package's config is never read when it is someone else's dependency, so
# this stops contributors only and leaves Hex users alone.
otp_release = String.to_integer(System.otp_release())

if otp_release < 27 do
  Mix.raise(
    "raxol-agent needs Erlang/OTP 27 or later, found OTP #{otp_release} " <>
      "(ranch and cowlib use `maybe` expressions)"
  )
end
