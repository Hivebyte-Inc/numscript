defmodule Numscript.Instance do
  @moduledoc false
  # One live instance of the WASM module (a WASI reactor). The Go runtime starts
  # once, in `new/1`; after that each request is a call to the exported
  # `handle` function, with the JSON going through the instance's memory.
  #
  # An instance runs one call at a time: `Numscript.Pool` hands them out.

  defstruct [:store, :instance, :memory]

  @doc "Instantiates the compiled module and initializes the Go runtime."
  def new({engine, module}, memory_limit \\ 512 * 1024 * 1024) do
    {:ok, stdin} = Wasmex.Pipe.new()
    {:ok, stdout} = Wasmex.Pipe.new()
    {:ok, stderr} = Wasmex.Pipe.new()

    wasi = %Wasmex.Wasi.WasiOptions{
      args: ["numscript"],
      stdin: stdin,
      stdout: stdout,
      stderr: stderr
    }

    limits = %Wasmex.StoreLimits{memory_size: memory_limit}

    with {:ok, store} <- Wasmex.Store.new_wasi(wasi, limits, engine),
         {:ok, instance} <- Wasmex.Instance.new(store, module, %{}),
         {:ok, _} <- invoke(store, instance, "_initialize", [], 30_000),
         {:ok, memory} <- Wasmex.Memory.from_instance(store, instance) do
      {:ok, %__MODULE__{store: store, instance: instance, memory: memory}}
    end
  end

  @doc "Sends a JSON request and returns the JSON response."
  def request(%__MODULE__{store: store, instance: instance, memory: memory}, json, timeout) do
    size = byte_size(json)

    with {:ok, [ptr]} <- invoke(store, instance, "alloc", [size], timeout),
         :ok <- Wasmex.Memory.write_binary(store, memory, ptr, json),
         {:ok, [packed]} <- invoke(store, instance, "handle", [ptr, size], timeout) do
      out_ptr = Bitwise.bsr(packed, 32)
      out_len = Bitwise.band(packed, 0xFFFFFFFF)
      response = Wasmex.Memory.read_binary(store, memory, out_ptr, out_len)

      case invoke(store, instance, "free", [out_ptr], timeout) do
        {:ok, _} -> {:ok, response}
        error -> error
      end
    end
  end

  @doc "Size of the instance's linear memory, in bytes. It never shrinks."
  def memory_size(%__MODULE__{store: store, memory: memory}),
    do: Wasmex.Memory.size(store, memory)

  defp invoke(store, instance, name, params, timeout) do
    ref = make_ref()

    case Wasmex.Instance.call_exported_function(
           store,
           instance,
           name,
           params,
           {self(), ref},
           timeout
         ) do
      :ok ->
        receive do
          {^ref, {:ok, result}} -> {:ok, result}
          {^ref, {:error, reason}} -> {:error, reason}
        after
          timeout + 1_000 -> {:error, :timeout}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
