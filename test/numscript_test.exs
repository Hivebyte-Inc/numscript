defmodule NumscriptTest do
  use ExUnit.Case, async: true

  @split """
  vars { monetary $amount }
  send $amount (
    source = @revenue allowing unbounded overdraft
    destination = {
      30% to @savings
      50% to @investments
      remaining to @checking
    }
  )
  """

  test "splits 30/50/remaining" do
    assert {:ok, %Numscript.Result{postings: ps}} =
             Numscript.run(@split, %{"amount" => "USD/2 1000000"})

    assert Enum.map(ps, &{&1.destination, &1.amount}) ==
             [{"savings", 300_000}, {"investments", 500_000}, {"checking", 200_000}]
  end

  test "accepts monetary values as tuples" do
    assert {:ok, %{postings: [_, _, _]}} = Numscript.run(@split, %{amount: {"USD/2", 100}})
  end

  test "one dollar in three: rounds down and hands the remainder out from the top" do
    script = """
    send [USD/2 100] (
      source = @world
      destination = { 1/3 to @a  1/3 to @b  remaining to @c }
    )
    """

    assert {:ok, %{postings: ps}} = Numscript.run(script)
    assert Enum.map(ps, & &1.amount) == [34, 33, 33]
  end

  test "missing funds come back structured" do
    script = "send [USD/2 500] (source = @cash destination = @supplier)"

    assert {:error, %Numscript.Error{kind: "MissingFundsErr", details: d} = e} =
             Numscript.run(script, %{}, balances: %{"cash" => %{"USD/2" => 200}})

    assert Numscript.Error.missing_funds?(e)
    assert d["needed"] == "500" and d["available"] == "200" and d["asset"] == "USD/2"
  end

  test "zero postings are not an error" do
    script = "send [USD/2 0] (source = @a destination = @b)"
    assert {:ok, %{postings: ps}} = Numscript.run(script)
    assert Enum.all?(ps, &(&1.amount == 0))
  end

  test "a syntax error has line and column" do
    assert {:error, %Numscript.Error{kind: "ParserError", start: {2, _}}} =
             Numscript.check("vars { monetary $v }\nsend $v (sorce = @a destination = @b)")
  end

  test "a comment on the last line, with no newline after it" do
    assert {:ok, _} = Numscript.check("send [USD/2 1] (source = @world destination = @a)\n// end")
  end

  test "check lists the variables" do
    assert {:ok, %{vars: %{"amount" => "monetary"}}} = Numscript.check(@split)
  end

  test "missing variable" do
    assert {:error, %Numscript.Error{kind: "MissingVariableErr"}} = Numscript.run(@split, %{})
  end

  test "dependencies come sorted and the balances function receives them" do
    script = """
    vars { account $from account $to }
    send [USD/2 100] (source = $from destination = $to)
    """

    vars = %{"from" => "z:account", "to" => "a:account"}
    assert {:ok, %{reads: [{"z:account", "USD/2"}]}} = Numscript.dependencies(script, vars)

    me = self()

    balances = fn deps ->
      send(me, {:deps, deps})
      %{"z:account" => %{"USD/2" => 100}}
    end

    assert {:ok, %{postings: [%{amount: 100}]}} = Numscript.run(script, vars, balances: balances)
    assert_received {:deps, deps}
    assert {"z:account", "USD/2"} in deps
  end

  test "transaction metadata" do
    script = """
    send [USD/2 1] (source = @world destination = @a)
    set_tx_meta("ref", "abc")
    """

    assert {:ok, %{tx_meta: %{"ref" => "abc"}}} = Numscript.run(script)
  end

  test "interpreter version" do
    assert {:ok, "v" <> _} = Numscript.interpreter_version()
  end

  test "many calls in parallel share the pool" do
    results =
      1..200
      |> Task.async_stream(fn i -> Numscript.run(@split, %{"amount" => {"USD/2", i * 10}}) end,
        max_concurrency: 32
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(results, &match?({:ok, %{postings: [_, _, _]}}, &1))
  end

  @tag :timing
  test "time per call" do
    {us, _} =
      :timer.tc(fn ->
        for _ <- 1..200, do: {:ok, _} = Numscript.run(@split, %{"amount" => "USD/2 1000"})
      end)

    ms = us / 200 / 1000
    IO.puts("\n  numscript run: #{Float.round(ms, 2)} ms per call")
    assert ms < 20
  end
end
