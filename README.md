# numscript

Numscript, a DSL de movimentação de dinheiro da [Formance](https://github.com/formancehq/numscript),
para Elixir. Roda o interpretador oficial (Go, MIT), compilado para WASM, dentro do
[Wasmex](https://hex.pm/packages/wasmex). O módulo é compilado uma vez no boot.
Cada execução leva cerca de 25 ms.

Não guarda estado: quem tem os saldos é o seu ledger.

```elixir
script = """
vars { monetary $valor }
send $valor (
  source = @receitas allowing unbounded overdraft
  destination = { 30% to @reserva  remaining to @caixa }
)
"""

{:ok, %Numscript.Result{postings: postings}} =
  Numscript.run(script, %{"valor" => {"BRL/2", 100_000}})
```

## API

- `Numscript.check(script)`: faz o parse e devolve as variáveis esperadas.
- `Numscript.dependencies(script, vars)`: contas e ativos lidos e escritos, em ordem.
- `Numscript.run(script, vars, balances: ..., meta: ..., features: ...)`: os postings.

`balances` pode ser um mapa ou uma função que recebe as dependências do script.
É ali que o ledger trava as contas (`SELECT ... FOR UPDATE`, na ordem recebida)
e lê os saldos, dentro da mesma transação em que vai gravar os postings:

```elixir
Repo.transaction(fn ->
  {:ok, result} = Numscript.run(script, vars, balances: &MeuLedger.travar_e_ler/1)
  MeuLedger.gravar!(result.postings)
end)
```

Os erros são `%Numscript.Error{kind, message, start, end, details}`:

- `kind` é o nome do erro no interpretador: `MissingFundsErr`, `ParserError` ou `MissingVariableErr`.
- `start` e `end` são `{linha, coluna}`.
- `details` traz os campos do erro, como `needed`, `available` e `asset`.

## WASM

`priv/numscript.wasm` sai de `wasm/main.go`, que usa `github.com/formancehq/numscript`
na versão fixada em `wasm/go.mod`. Para gerar de novo:

```sh
make wasm
```

O protocolo é um JSON na entrada padrão (`op`: `check`, `deps` ou `run`) e um JSON
na saída padrão.
