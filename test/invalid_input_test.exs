defmodule Numscript.InvalidInputTest do
  # Input the library cannot pass on to the interpreter comes back as
  # {:error, %Numscript.Error{kind: "InvalidInput"}}: run/3, check/2 and
  # dependencies/4 never raise for it.
  use ExUnit.Case, async: true

  @monetary """
  vars { monetary $m }
  send $m (source = @world destination = @b)
  """
  @plain "send [USD/2 1] (source = @a allowing unbounded overdraft destination = @b)"

  defp invalid?(result), do: match?({:error, %Numscript.Error{kind: "InvalidInput"}}, result)

  describe "variables" do
    for {label, value} <- [
          {"float", 1.5},
          {"float in a tuple", {"USD/2", 1.5}},
          {"map", %{}},
          {"list", ["USD/2 1"]},
          {"nil", nil},
          {"atom", :usd},
          {"invalid UTF-8", <<"USD/2 1", 0xFF>>}
        ] do
      test "#{label} is rejected" do
        assert invalid?(Numscript.run(@monetary, %{"m" => unquote(Macro.escape(value))}))
      end
    end

    test "the same name as an atom and as a string" do
      assert {:error, %{kind: "InvalidInput", message: msg}} =
               Numscript.run(@monetary, %{:m => "USD/2 1", "m" => "USD/2 2"})

      assert msg =~ ~s("m")
    end

    test "vars that are not a map" do
      assert invalid?(Numscript.run(@monetary, m: "USD/2 1"))
    end

    test "a key that is not a string or an atom" do
      assert invalid?(Numscript.run(@monetary, %{1 => "USD/2 1"}))
    end

    test "valid forms still work" do
      for v <- ["USD/2 7", {"USD/2", 7}] do
        assert {:ok, %{postings: [%{amount: 7}]}} = Numscript.run(@monetary, %{m: v})
      end
    end

    test "encode_vars/1 raises ArgumentError, not a protocol error" do
      assert_raise ArgumentError, fn -> Numscript.encode_vars(%{"m" => 1.5}) end
    end
  end

  describe "balances" do
    test "a float amount" do
      assert invalid?(Numscript.run(@plain, %{}, balances: %{"a" => %{"USD/2" => 1.5}}))
    end

    test "an amount as a string" do
      assert invalid?(Numscript.run(@plain, %{}, balances: %{"a" => %{"USD/2" => "10"}}))
    end

    test "assets that are not a map" do
      assert invalid?(Numscript.run(@plain, %{}, balances: %{"a" => [{"USD/2", 10}]}))
    end

    test "the same account as an atom and as a string" do
      balances = %{:a => %{"USD/2" => 1}, "a" => %{"USD/2" => 2}}
      assert invalid?(Numscript.run(@plain, %{}, balances: balances))
    end

    test "neither a map nor a function" do
      assert invalid?(Numscript.run(@plain, %{}, balances: [{"a", 1}]))
      assert invalid?(Numscript.run(@plain, %{}, balances: fn -> %{} end))
    end

    test "the function returns something that is not a map" do
      assert invalid?(Numscript.run(@plain, %{}, balances: fn _deps -> nil end))
      assert invalid?(Numscript.run(@plain, %{}, balances: fn _deps -> {:ok, %{}} end))
    end

    test "the function returns invalid balances" do
      assert invalid?(
               Numscript.run(@plain, %{}, balances: fn _ -> %{"a" => %{"USD/2" => 0.5}} end)
             )
    end

    test "dependencies/4 validates too" do
      assert invalid?(Numscript.dependencies(@plain, %{}, %{"a" => %{"USD/2" => 1.5}}))
    end

    test "negative balances are valid input (an overdrawn account)" do
      assert {:ok, _} = Numscript.run(@plain, %{}, balances: %{"a" => %{"USD/2" => -100}})
    end
  end

  describe "metadata" do
    @from_meta """
    vars { monetary $m = meta(@cfg, "fee") }
    send $m (source = @world destination = @b)
    """

    test "values are encoded like variables" do
      for v <- ["USD/2 5", {"USD/2", 5}] do
        assert {:ok, %{postings: [%{amount: 5}]}} =
                 Numscript.run(@from_meta, %{}, meta: %{"cfg" => %{"fee" => v}})
      end
    end

    test "a float value" do
      assert invalid?(Numscript.run(@plain, %{}, meta: %{"a" => %{"k" => 1.5}}))
    end

    test "keys that are not a map" do
      assert invalid?(Numscript.run(@plain, %{}, meta: %{"a" => "k"}))
    end

    test "meta that is not a map" do
      assert invalid?(Numscript.run(@plain, %{}, meta: [{"a", %{}}]))
    end
  end

  describe "script" do
    test "invalid UTF-8" do
      script = <<"send [USD/2 1] (source = @world destination = @b) // ", 0xFF>>
      assert invalid?(Numscript.check(script))
      assert invalid?(Numscript.run(script))
      assert invalid?(Numscript.dependencies(script))
    end

    test "not a string" do
      assert invalid?(Numscript.run(nil))
      assert invalid?(Numscript.check(~c"send"))
    end

    test "empty or only a comment: no postings, no error" do
      assert {:ok, %{postings: []}} = Numscript.run("")
      assert {:ok, %{postings: []}} = Numscript.run("// nothing")
    end

    test "Windows line endings" do
      assert {:ok, %{postings: [_]}} =
               Numscript.run(
                 "vars { monetary $m }\r\nsend $m (source = @world destination = @b)\r\n",
                 %{"m" => "USD/2 1"}
               )
    end
  end

  describe "features" do
    test "not a list of strings" do
      assert invalid?(Numscript.run(@plain, %{}, features: "experimental-oneof"))
      assert invalid?(Numscript.run(@plain, %{}, features: [:experimental_oneof]))
    end
  end

  describe "values the interpreter rejects (structured, not InvalidInput)" do
    test "a negative amount" do
      assert {:error, %{kind: "NegativeAmountErr"}} =
               Numscript.run(@monetary, %{"m" => {"USD/2", -1}})
    end

    test "a monetary variable given an account" do
      assert {:error, %Numscript.Error{kind: kind}} =
               Numscript.run(@monetary, %{"m" => "users:1"})

      refute kind == "InvalidInput"
    end
  end
end
