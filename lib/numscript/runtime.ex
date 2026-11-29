defmodule Numscript.Runtime do
  @moduledoc """
  Runs requests against `numscript.wasm`.

  The module is compiled once (`load!/0`, called when the application starts)
  and kept in `:persistent_term`; its SHA-256 is checked against
  `priv/numscript.wasm.sha256` first. Requests go to a pool of live instances
  (`Numscript.Pool`): the Go runtime inside each one starts once, so a request
  is just a function call.
  """

  @key {__MODULE__, :module}
  @default_timeout 5_000

  @doc "Verifies and compiles the WASM module, once. Returns `{engine, module}`."
  def load! do
    case :persistent_term.get(@key, nil) do
      nil ->
        bytes = File.read!(wasm_path())
        verify!(bytes)
        config = %Wasmex.EngineConfig{} |> Wasmex.EngineConfig.cranelift_opt_level(:speed)
        {:ok, engine} = Wasmex.Engine.new(config)
        {:ok, store} = Wasmex.Store.new(nil, engine)
        {:ok, module} = Wasmex.Module.compile(store, bytes)
        :persistent_term.put(@key, {engine, module})
        {engine, module}

      loaded ->
        loaded
    end
  end

  @doc "Path of the bundled `numscript.wasm`."
  def wasm_path, do: Application.app_dir(:numscript, ["priv", "numscript.wasm"])

  @doc "The SHA-256 the bundled WASM must have (from `priv/numscript.wasm.sha256`)."
  def expected_sha256 do
    Application.app_dir(:numscript, ["priv", "numscript.wasm.sha256"])
    |> File.read!()
    |> String.split()
    |> hd()
  end

  defp verify!(bytes) do
    actual = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    if actual != expected_sha256() do
      raise "numscript.wasm does not match priv/numscript.wasm.sha256 (got #{actual})"
    end
  end

  @doc "Sends `request` (a map) to the interpreter and returns the decoded response."
  @spec call(map(), keyword()) :: {:ok, map()} | {:error, Numscript.Error.t()}
  def call(request, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    json = request |> complete_newline() |> JSON.encode!()

    result =
      Numscript.Pool.with_instance(
        fn instance -> Numscript.Instance.request(instance, json, timeout) end,
        timeout + 5_000
      )

    case result do
      {:ok, response} ->
        {:ok, JSON.decode!(response)}

      {:error, :timeout} ->
        {:error, Numscript.Error.new("Timeout", "the script took longer than #{timeout} ms")}

      {:error, reason} ->
        {:error, Numscript.Error.new("Runtime", to_string(reason))}
    end
  end

  # The Numscript grammar rejects a `//` comment on the last line when no
  # newline follows it: add the newline, which does not change the meaning.
  defp complete_newline(%{script: script} = request) when is_binary(script) do
    if String.ends_with?(script, "\n"), do: request, else: %{request | script: script <> "\n"}
  end

  defp complete_newline(request), do: request
end
