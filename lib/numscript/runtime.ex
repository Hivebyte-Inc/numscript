defmodule Numscript.Runtime do
  @moduledoc """
  Executa o `numscript.wasm`: um pedido JSON na entrada padrão, uma resposta JSON
  na saída padrão.

  O módulo é compilado uma vez (`load!/0`, chamado no boot da aplicação) e fica em
  `:persistent_term`. Cada chamada cria um store e uma instância novos, que são
  baratos; o caro é a compilação, feita só uma vez.
  """

  @chave {__MODULE__, :modulo}
  @timeout_padrao 5_000

  @doc "Compila o WASM e guarda engine e módulo. Idempotente."
  def load! do
    case :persistent_term.get(@chave, nil) do
      nil ->
        config = %Wasmex.EngineConfig{} |> Wasmex.EngineConfig.cranelift_opt_level(:speed)
        {:ok, engine} = Wasmex.Engine.new(config)
        {:ok, store} = Wasmex.Store.new(nil, engine)
        {:ok, module} = Wasmex.Module.compile(store, File.read!(wasm_path()))
        :persistent_term.put(@chave, {engine, module})
        {engine, module}

      carregado ->
        carregado
    end
  end

  @doc "Caminho do `numscript.wasm` embutido."
  def wasm_path, do: Application.app_dir(:numscript, ["priv", "numscript.wasm"])

  @doc "Manda `pedido` (mapa) ao WASM e devolve a resposta já decodificada."
  @spec call(map(), keyword()) :: {:ok, map()} | {:error, Numscript.Error.t()}
  def call(pedido, opts \\ []) do
    {engine, module} = load!()
    pedido = completar_quebra(pedido)
    timeout = Keyword.get(opts, :timeout, @timeout_padrao)

    {:ok, stdin} = Wasmex.Pipe.new()
    {:ok, stdout} = Wasmex.Pipe.new()
    {:ok, stderr} = Wasmex.Pipe.new()
    Wasmex.Pipe.write(stdin, JSON.encode!(pedido))
    Wasmex.Pipe.seek(stdin, 0)

    wasi = %Wasmex.Wasi.WasiOptions{
      args: ["numscript"],
      stdin: stdin,
      stdout: stdout,
      stderr: stderr
    }

    limites = %Wasmex.StoreLimits{memory_size: 256 * 1024 * 1024}

    with {:ok, store} <- Wasmex.Store.new_wasi(wasi, limites, engine),
         {:ok, instance} <- Wasmex.Instance.new(store, module, %{}),
         {:ok, resultado} <- executar(store, instance, timeout) do
      Wasmex.Pipe.seek(stdout, 0)

      # O Go termina com proc_exit(0), que o wasmtime devolve como trap. Por isso
      # vale a saída: se ela tem a resposta completa, a execução terminou bem.
      with saida when saida != "" <- Wasmex.Pipe.read(stdout),
           {:ok, resposta} <- JSON.decode(saida) do
        {:ok, resposta}
      else
        _ ->
          Wasmex.Pipe.seek(stderr, 0)
          erro = Wasmex.Pipe.read(stderr)
          motivo = if erro == "", do: inspect(resultado), else: erro
          {:error, Numscript.Error.new("Runtime", "o WASM não respondeu: " <> motivo)}
      end
    else
      {:error, %Numscript.Error{} = e} -> {:error, e}
      {:error, motivo} -> {:error, Numscript.Error.new("Runtime", to_string(motivo))}
    end
  end

  # A gramática do Numscript não aceita um comentário `//` na última linha sem
  # quebra de linha depois: completa a quebra, que não muda o significado.
  defp completar_quebra(%{script: script} = pedido) when is_binary(script) do
    if String.ends_with?(script, "\n"), do: pedido, else: %{pedido | script: script <> "\n"}
  end

  defp completar_quebra(pedido), do: pedido

  defp executar(store, instance, timeout) do
    ref = make_ref()

    :ok =
      Wasmex.Instance.call_exported_function(
        store,
        instance,
        "_start",
        [],
        {self(), ref},
        timeout
      )

    receive do
      {^ref, resultado} -> {:ok, resultado}
    after
      timeout + 1_000 ->
        {:error, Numscript.Error.new("Timeout", "o script passou de #{timeout} ms")}
    end
  end
end
