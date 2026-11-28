defmodule NumscriptTest do
  use ExUnit.Case, async: true

  @divisao """
  vars { monetary $valor }
  send $valor (
    source = @receitas allowing unbounded overdraft
    destination = {
      30% to @reserva
      50% to @investimentos
      remaining to @caixa
    }
  )
  """

  test "distribui 30/50/restante" do
    assert {:ok, %Numscript.Result{postings: ps}} =
             Numscript.run(@divisao, %{"valor" => "BRL/2 1000000"})

    assert Enum.map(ps, &{&1.destination, &1.amount}) ==
             [{"reserva", 300_000}, {"investimentos", 500_000}, {"caixa", 200_000}]
  end

  test "aceita monetary como tupla" do
    assert {:ok, %{postings: [_, _, _]}} = Numscript.run(@divisao, %{valor: {"BRL/2", 100}})
  end

  test "um real em três: arredonda para baixo e distribui o resto de cima para baixo" do
    script = """
    send [BRL/2 100] (
      source = @world
      destination = { 1/3 to @a  1/3 to @b  remaining to @c }
    )
    """

    assert {:ok, %{postings: ps}} = Numscript.run(script)
    assert Enum.map(ps, & &1.amount) == [34, 33, 33]
  end

  test "saldo insuficiente vem estruturado" do
    script = "send [BRL/2 500] (source = @caixa destination = @fornecedor)"

    assert {:error, %Numscript.Error{kind: "MissingFundsErr", details: d} = e} =
             Numscript.run(script, %{}, balances: %{"caixa" => %{"BRL/2" => 200}})

    assert Numscript.Error.missing_funds?(e)
    assert d["needed"] == "500" and d["available"] == "200" and d["asset"] == "BRL/2"
  end

  test "zero postings não é erro" do
    script = "send [BRL/2 0] (source = @a destination = @b)"
    assert {:ok, %{postings: ps}} = Numscript.run(script)
    assert Enum.all?(ps, &(&1.amount == 0))
  end

  test "erro de sintaxe tem linha e coluna" do
    assert {:error, %Numscript.Error{kind: "ParserError", start: {2, _}}} =
             Numscript.check("vars { monetary $v }\nsend $v (sorce = @a destination = @b)")
  end

  test "comentário na última linha, sem quebra de linha" do
    assert {:ok, _} = Numscript.check("send [BRL/2 1] (source = @world destination = @a)\n// fim")
  end

  test "check lista as variáveis" do
    assert {:ok, %{vars: %{"valor" => "monetary"}}} = Numscript.check(@divisao)
  end

  test "variável faltando" do
    assert {:error, %Numscript.Error{kind: "MissingVariableErr"}} = Numscript.run(@divisao, %{})
  end

  test "dependências vêm ordenadas e a função de saldos as recebe" do
    script = """
    vars { account $de account $para }
    send [BRL/2 100] (source = $de destination = $para)
    """

    vars = %{"de" => "z:conta", "para" => "a:conta"}
    assert {:ok, %{reads: [{"z:conta", "BRL/2"}]}} = Numscript.dependencies(script, vars)

    eu = self()

    saldos = fn deps ->
      send(eu, {:deps, deps})
      %{"z:conta" => %{"BRL/2" => 100}}
    end

    assert {:ok, %{postings: [%{amount: 100}]}} = Numscript.run(script, vars, balances: saldos)
    assert_received {:deps, deps}
    assert {"z:conta", "BRL/2"} in deps
  end

  test "metadados de transação" do
    script = """
    send [BRL/2 1] (source = @world destination = @a)
    set_tx_meta("ref", "abc")
    """

    assert {:ok, %{tx_meta: %{"ref" => "abc"}}} = Numscript.run(script)
  end

  @tag :tempo
  test "tempo por execução" do
    {us, _} =
      :timer.tc(fn ->
        for _ <- 1..20, do: {:ok, _} = Numscript.run(@divisao, %{"valor" => "BRL/2 1000"})
      end)

    ms = us / 20 / 1000
    IO.puts("\n  numscript run: #{Float.round(ms, 2)} ms por execução")
    assert ms < 100
  end
end
