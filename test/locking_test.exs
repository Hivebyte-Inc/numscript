defmodule Numscript.LockingTest do
  # With `balances: fn deps -> ... end` the function locks what it is given.
  # The guarantee: the script never runs against an account that was not in
  # that list.
  use ExUnit.Case, async: true

  @from_meta """
  vars { account $dest = meta(@cfg, "dest") }
  send [USD/2 1] (source = @world destination = $dest)
  """

  test "an account taken from :meta is among the locked ones" do
    me = self()
    meta = %{"cfg" => %{"dest" => "acc:1"}}

    balances = fn deps ->
      send(me, {:locked, deps})
      %{}
    end

    assert {:ok, %{postings: [%{destination: "acc:1"}]}} =
             Numscript.run(@from_meta, %{}, meta: meta, balances: balances)

    assert_received {:locked, deps}
    assert {"acc:1", "USD/2"} in deps
  end

  test "dependencies/4 takes :meta" do
    assert {:ok, %{writes: writes}} =
             Numscript.dependencies(@from_meta, %{}, %{}, meta: %{"cfg" => %{"dest" => "acc:1"}})

    assert {"acc:1", "USD/2"} in writes
  end

  # The destination is built from a balance: without the balances it resolves
  # to user:0, with them to user:7.
  @from_balance """
  vars { number $n = get_amount(balance(@counter, USD/2)) }
  send [USD/2 1] (source = @world destination = @user:$n)
  """
  @features [
    "experimental-account-interpolation",
    "experimental-get-amount-function",
    "experimental-mid-script-function-call"
  ]

  test "an account that depends on the balances read is refused, not run unlocked" do
    balances = fn _deps -> %{"counter" => %{"USD/2" => 7}} end

    assert {:error, %Numscript.Error{kind: "UnlockedDependencies", details: d}} =
             Numscript.run(@from_balance, %{}, features: @features, balances: balances)

    assert {"user:7", "USD/2"} in d["unlocked"]
  end

  test "it runs when the balances do not move the accounts" do
    balances = fn _deps -> %{"counter" => %{"USD/2" => 0}} end

    assert {:ok, %{postings: [%{destination: "user:0"}]}} =
             Numscript.run(@from_balance, %{}, features: @features, balances: balances)
  end

  test "with a balances map, dependencies/4 sees the real account" do
    assert {:ok, %{writes: writes}} =
             Numscript.dependencies(@from_balance, %{}, %{"counter" => %{"USD/2" => 7}})

    assert {"user:7", "USD/2"} in writes
  end

  test "every posting's accounts are among the locked ones" do
    script = """
    vars { account $a account $b }
    send [USD/2 10] (
      source = { @x @y allowing unbounded overdraft }
      destination = { 50% to $a remaining to $b }
    )
    """

    me = self()

    balances = fn deps ->
      send(me, {:locked, deps})
      %{"x" => %{"USD/2" => 3}}
    end

    assert {:ok, %{postings: postings}} =
             Numscript.run(script, %{"a" => "p:1", "b" => "p:2"}, balances: balances)

    assert_received {:locked, deps}

    for p <- postings do
      assert {p.source, p.asset} in deps
      assert {p.destination, p.asset} in deps
    end
  end

  # Documented in the README ("Security"): an account variable set to "world"
  # can send any amount. This pins that behaviour so a change is noticed.
  test "an account variable set to world mints money" do
    script = "vars { account $from }\nsend [USD/2 999] (source = $from destination = @me)"

    assert {:ok, %{postings: [%{source: "world", amount: 999}]}} =
             Numscript.run(script, %{"from" => "world"})
  end
end
