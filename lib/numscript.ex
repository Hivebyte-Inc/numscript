defmodule Numscript do
  @moduledoc """
  Numscript, a DSL de movimentação de dinheiro da Formance, para Elixir.

  Roda o interpretador oficial (`github.com/formancehq/numscript`, MIT), compilado
  para WASM, dentro do Wasmex. Não guarda nada: quem tem os saldos é o seu ledger.

      script = \"\"\"
      vars { monetary $valor }
      send $valor (
        source = @receitas allowing unbounded overdraft
        destination = { 30% to @reserva  remaining to @caixa }
      )
      \"\"\"

      {:ok, %Numscript.Result{postings: postings}} =
        Numscript.run(script, %{"valor" => {"BRL/2", 100_000}})

  ## Saldos

  O interpretador só conhece os saldos que você passa. Conta ausente vale zero.
  Passe um mapa `%{"conta" => %{"BRL/2" => 1000}}` ou uma função, que recebe as
  dependências do script (`[{conta, ativo}]`, já ordenadas) e devolve o mapa: é
  o lugar de travar as contas (`SELECT ... FOR UPDATE`) e ler os saldos.

  ## Variáveis

  Strings vão como estão (`"BRL/2 1000"`, `"users:001"`). Também aceita
  `{ativo, inteiro}` para monetary e inteiros para number.
  """

  alias Numscript.{Error, Posting, Result, Runtime}

  @type vars :: %{
          optional(String.t() | atom()) => String.t() | integer() | {String.t(), integer()}
        }
  @type balances :: %{optional(String.t()) => %{optional(String.t()) => integer()}}
  @type dependency :: {account :: String.t(), asset :: String.t()}

  @doc """
  Faz o parse do script. Devolve as variáveis que ele espera (`nome => tipo`).
  Em erro de sintaxe, `Error.errors` tem todos os erros encontrados.
  """
  @spec check(String.t()) :: {:ok, %{vars: %{String.t() => String.t()}}} | {:error, Error.t()}
  def check(script) do
    with {:ok, r} <- pedir(%{op: "check", script: script}), do: {:ok, %{vars: r["vars"]}}
  end

  @doc """
  Contas e ativos que o script lê (`reads`, as fontes) e escreve (`writes`).
  Trave essas contas antes de rodar, sempre na mesma ordem (a lista já vem ordenada).
  """
  @spec dependencies(String.t(), vars(), balances()) ::
          {:ok, %{reads: [dependency()], writes: [dependency()]}} | {:error, Error.t()}
  def dependencies(script, vars \\ %{}, balances \\ %{}) do
    pedido = %{
      op: "deps",
      script: script,
      vars: codificar_vars(vars),
      balances: codificar_saldos(balances)
    }

    with {:ok, r} <- pedir(pedido) do
      {:ok, %{reads: deps(r["reads"]), writes: deps(r["writes"])}}
    end
  end

  @doc """
  Executa o script. Opções:

    * `:balances` - mapa de saldos, ou função `fn deps -> mapa end` (veja o moduledoc)
    * `:meta` - metadados das contas, `%{"conta" => %{"chave" => "valor"}}`
    * `:features` - feature flags experimentais do interpretador
    * `:timeout` - em ms (padrão 5000)
  """
  @spec run(String.t(), vars(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def run(script, vars \\ %{}, opts \\ []) do
    with {:ok, saldos} <- resolver_saldos(script, vars, Keyword.get(opts, :balances, %{})) do
      pedido = %{
        op: "run",
        script: script,
        vars: codificar_vars(vars),
        balances: codificar_saldos(saldos),
        meta: Keyword.get(opts, :meta, %{}),
        features: Keyword.get(opts, :features, [])
      }

      with {:ok, r} <- pedir(pedido, opts) do
        {:ok,
         %Result{
           postings: Enum.map(r["postings"], &posting/1),
           tx_meta: r["txMeta"] || %{},
           accounts_meta: r["accountsMeta"] || []
         }}
      end
    end
  end

  defp resolver_saldos(script, vars, fun) when is_function(fun, 1) do
    with {:ok, %{reads: reads, writes: writes}} <- dependencies(script, vars) do
      {:ok, fun.(Enum.uniq(reads ++ writes) |> Enum.sort())}
    end
  end

  defp resolver_saldos(_script, _vars, saldos) when is_map(saldos), do: {:ok, saldos}

  defp pedir(pedido, opts \\ []) do
    case Runtime.call(pedido, opts) do
      {:ok, %{"ok" => true} = r} -> {:ok, r}
      {:ok, %{"error" => e} = r} -> {:error, Error.from_json(e, r["errors"] || [])}
      {:error, e} -> {:error, e}
    end
  end

  defp posting(p) do
    %Posting{
      source: p["source"],
      destination: p["destination"],
      asset: p["asset"],
      amount: String.to_integer(p["amount"])
    }
  end

  defp deps(nil), do: []
  defp deps(lista), do: Enum.map(lista, &{&1["account"], &1["asset"]})

  @doc false
  def codificar_vars(vars) do
    Map.new(vars, fn
      {k, {ativo, n}} when is_integer(n) -> {to_string(k), "#{ativo} #{n}"}
      {k, n} when is_integer(n) -> {to_string(k), Integer.to_string(n)}
      {k, v} -> {to_string(k), to_string(v)}
    end)
  end

  defp codificar_saldos(saldos) do
    for {conta, ativos} <- saldos, {ativo, n} <- ativos do
      %{account: conta, asset: ativo, amount: Integer.to_string(n)}
    end
  end
end
