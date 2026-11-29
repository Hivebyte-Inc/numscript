defmodule Numscript.ExperimentalTest do
  # Behaviour behind the interpreter's experimental feature flags. Formance may
  # still change these: when bumping the interpreter (wasm/go.mod), this file is
  # the contract to check. A failure here means the upgrade changes how existing
  # scripts behave.
  use ExUnit.Case, async: true

  @interpolation ["experimental-account-interpolation"]

  test "account interpolation needs its flag" do
    script = """
    vars { string $client }
    send [USD/2 1] (source = @clients:$client allowing unbounded overdraft destination = @bank)
    """

    assert {:error, %Numscript.Error{kind: "ExperimentalFeature"}} =
             Numscript.run(script, %{"client" => "acme"})
  end

  test "interpolation: fixed parent, variable name" do
    script = """
    vars { string $client }
    send [USD/2 100] (source = @clients:$client allowing unbounded overdraft destination = @bank)
    """

    assert {:ok, %{postings: [%{source: "clients:acme"}]}} =
             Numscript.run(script, %{"client" => "acme"}, features: @interpolation)

    assert {:ok, %{writes: writes}} = Numscript.dependencies(script, %{"client" => "acme"})
    assert {"clients:acme", "USD/2"} in writes
  end

  test "interpolation: variable parent, fixed name" do
    script = """
    vars { account $parent }
    send [USD/2 100] (source = @world destination = @$parent:savings)
    """

    assert {:ok, %{postings: [%{destination: "people:ann:savings"}]}} =
             Numscript.run(script, %{"parent" => "people:ann"}, features: @interpolation)
  end

  test "interpolation rejects names that are not valid accounts" do
    script = """
    vars { string $client }
    send [USD/2 1] (source = @clients:$client allowing unbounded overdraft destination = @bank)
    """

    assert {:error, %Numscript.Error{kind: "InvalidAccountName"}} =
             Numscript.run(script, %{"client" => "Ann Smith"}, features: @interpolation)
  end

  test "`kept` and `max` destinations (stable, used together with the above)" do
    kept = "send [USD/2 1000] (source = @world destination = { 11% kept  remaining to @b })"
    assert {:ok, %{postings: [%{destination: "b", amount: 890}]}} = Numscript.run(kept)

    capped =
      "send [USD/2 1000] (source = @world destination = { max [USD/2 300] to @a  remaining to @b })"

    assert {:ok, %{postings: ps}} = Numscript.run(capped)
    assert Enum.map(ps, &{&1.destination, &1.amount}) == [{"a", 300}, {"b", 700}]
  end
end
