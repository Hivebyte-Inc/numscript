defmodule Numscript do
  @moduledoc """
  [Numscript](https://docs.formance.com/numscript/), Formance's DSL for moving
  money, for Elixir.

  It runs the official interpreter (`github.com/formancehq/numscript`, MIT),
  compiled to WebAssembly, inside [Wasmex](https://hex.pm/packages/wasmex). The
  module is compiled once at boot and kept warm in a small pool of instances,
  so a call takes about 2 ms.

  This library keeps no state: your ledger owns the balances.

      script = \"\"\"
      vars { monetary $amount }
      send $amount (
        source = @revenue allowing unbounded overdraft
        destination = { 30% to @savings  remaining to @checking }
      )
      \"\"\"

      {:ok, %Numscript.Result{postings: postings}} =
        Numscript.run(script, %{"amount" => {"USD/2", 100_000}})

  ## Balances

  The interpreter only knows the balances you give it; a missing account has
  zero. Pass a map, `%{"account" => %{"USD/2" => 1000}}`, or a function. The
  function receives the script's dependencies (`[{account, asset}]`, sorted) and
  returns the map. That is the place to lock the accounts
  (`SELECT ... FOR UPDATE`, in the order given) and read their balances, inside
  the same database transaction that will write the postings.

  Pass `:meta` too: an account can come from metadata. Once the function
  returns, the dependencies are worked out again with the balances it read,
  and `run/3` refuses (`"UnlockedDependencies"`) if the script would now touch
  an account the function was not given.

  ## Security

  A script is code that moves money: `@world` (also through a variable set to
  `"world"`) sends any amount. See the README's Security section before
  running scripts or account variables that come from users.

  ## Variables

  Strings are passed as they are (`"USD/2 1000"`, `"users:001"`, `"30%"`).
  `{asset, integer}` is accepted for monetary values and integers for numbers.

  ## Experimental features

  Some constructs of the interpreter sit behind feature flags (`features/0`),
  for example account interpolation (`@users:$id`). They work, but Formance
  may still change them: pass the flags you use in `run/3`'s `:features`.
  """

  alias Numscript.{Error, Posting, Result, Runtime}

  @type vars :: %{
          optional(String.t() | atom()) => String.t() | integer() | {String.t(), integer()}
        }
  @type balances :: %{optional(String.t()) => %{optional(String.t()) => integer()}}
  @type dependency :: {account :: String.t(), asset :: String.t()}

  @features ~w(
    experimental-account-interpolation
    experimental-asset-colors
    experimental-get-amount-function
    experimental-get-asset-function
    experimental-mid-script-function-call
    experimental-oneof
    experimental-overdraft-function
    experimental-scoped-function
  )

  @doc "Feature flags known to the bundled interpreter (all experimental)."
  def features, do: @features

  @doc """
  Version of `github.com/formancehq/numscript` the bundled WASM was built from.
  """
  @spec interpreter_version() :: {:ok, String.t()} | {:error, Error.t()}
  def interpreter_version do
    with {:ok, r} <- request(%{op: "version"}, []), do: {:ok, r["numscript"]}
  end

  @doc """
  Parses the script. Returns the variables it expects (`name => type`). On a
  syntax error, `Error.errors` lists every error found. Options: `:timeout`.
  """
  @spec check(String.t(), keyword()) ::
          {:ok, %{vars: %{String.t() => String.t()}}} | {:error, Error.t()}
  def check(script, opts \\ []) do
    with :ok <- validate_script(script),
         {:ok, r} <- request(%{op: "check", script: script}, opts) do
      {:ok, %{vars: r["vars"]}}
    end
  end

  @doc """
  Accounts and assets the script reads (`reads`, its sources) and writes
  (`writes`). Lock them before running, always in the same order (the lists
  are sorted).

  The answer can depend on the balances and on the account metadata (an
  account taken from `meta()`, or built from a balance): pass the same ones
  the script will run with. Options: `:meta`, `:timeout`.
  """
  @spec dependencies(String.t(), vars(), balances(), keyword()) ::
          {:ok, %{reads: [dependency()], writes: [dependency()]}} | {:error, Error.t()}
  def dependencies(script, vars \\ %{}, balances \\ %{}, opts \\ []) do
    with {:ok, req} <- build(script, vars, balances, Keyword.get(opts, :meta, %{})),
         {:ok, r} <- request(Map.put(req, :op, "deps"), opts) do
      {:ok, %{reads: deps(r["reads"]), writes: deps(r["writes"])}}
    end
  end

  @doc """
  Runs the script. Options:

    * `:balances` - a balances map, or `fn dependencies -> map end` (see the moduledoc)
    * `:meta` - account metadata, `%{"account" => %{"key" => "value"}}`
    * `:features` - experimental feature flags to enable (`features/0`)
    * `:timeout` - in ms, for each call to the interpreter (default 5000)

  Invalid input (a float amount, a value that is not a string, a script that
  is not UTF-8, ...) returns `{:error, %Numscript.Error{kind: "InvalidInput"}}`.
  """
  @spec run(String.t(), vars(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def run(script, vars \\ %{}, opts \\ []) do
    meta = Keyword.get(opts, :meta, %{})

    with {:ok, balances} <-
           resolve_balances(script, vars, Keyword.get(opts, :balances, %{}), opts),
         {:ok, req} <- build(script, vars, balances, meta),
         {:ok, features} <- encode_features(Keyword.get(opts, :features, [])),
         {:ok, r} <- request(Map.merge(req, %{op: "run", features: features}), opts) do
      {:ok,
       %Result{
         postings: Enum.map(r["postings"], &posting/1),
         tx_meta: r["txMeta"] || %{},
         accounts_meta: r["accountsMeta"] || []
       }}
    end
  end

  # The function locks the accounts it is given. Which accounts a script
  # touches can depend on the balances themselves (an account built from a
  # balance), and the first answer is computed without them: once the real
  # balances are known, ask again and refuse to run if the script now touches
  # an account that was not locked.
  defp resolve_balances(script, vars, fun, opts) when is_function(fun, 1) do
    with {:ok, deps} <- dependencies(script, vars, %{}, opts) do
      locked = lockset(deps)

      case fun.(locked) do
        balances when is_map(balances) ->
          check_locked(script, vars, balances, locked, opts)

        other ->
          {:error, invalid("the :balances function must return a map, got: #{inspect(other)}")}
      end
    end
  end

  defp resolve_balances(_script, _vars, balances, _opts) when is_map(balances),
    do: {:ok, balances}

  defp resolve_balances(_script, _vars, other, _opts),
    do: {:error, invalid(":balances must be a map or a 1-arity function, got: #{inspect(other)}")}

  defp check_locked(script, vars, balances, locked, opts) do
    with {:ok, deps} <- dependencies(script, vars, balances, opts) do
      case lockset(deps) -- locked do
        [] ->
          {:ok, balances}

        unlocked ->
          {:error,
           %Error{
             kind: "UnlockedDependencies",
             message:
               "with the balances read, the script touches accounts the :balances function " <>
                 "was not given: #{inspect(unlocked)}",
             details: %{"unlocked" => unlocked}
           }}
      end
    end
  end

  defp lockset(%{reads: reads, writes: writes}), do: Enum.uniq(reads ++ writes) |> Enum.sort()

  defp request(req, opts) do
    case Runtime.call(req, opts) do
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
  defp deps(list), do: Enum.map(list, &{&1["account"], &1["asset"]})

  ## Input

  defp build(script, vars, balances, meta) do
    with :ok <- validate_script(script),
         {:ok, vars} <- encode_vars_safe(vars),
         {:ok, balances} <- encode_balances(balances),
         {:ok, meta} <- encode_meta(meta) do
      {:ok, %{script: script, vars: vars, balances: balances, meta: meta}}
    end
  end

  defp validate_script(script) when is_binary(script) do
    if String.valid?(script), do: :ok, else: {:error, invalid("the script is not valid UTF-8")}
  end

  defp validate_script(other),
    do: {:error, invalid("the script must be a string, got: #{inspect(other)}")}

  @doc """
  Variables in the interpreter's format (all strings): `{asset, integer}`
  becomes `"asset integer"`, integers become strings. Raises `ArgumentError`
  on a value it cannot encode.
  """
  @spec encode_vars(vars()) :: %{String.t() => String.t()}
  def encode_vars(vars) do
    case encode_vars_safe(vars) do
      {:ok, encoded} -> encoded
      {:error, %Error{message: message}} -> raise ArgumentError, message
    end
  end

  defp encode_vars_safe(vars) when is_map(vars) do
    with {:ok, pairs} <- map_entries(vars, "variable", &encode_value/1),
         do: unique(pairs, "variable")
  end

  defp encode_vars_safe(other),
    do: {:error, invalid("vars must be a map, got: #{inspect(other)}")}

  defp encode_balances(balances) when is_map(balances) do
    with {:ok, accounts} <- map_entries(balances, "account", &encode_assets/1),
         {:ok, accounts} <- unique(accounts, "account") do
      {:ok,
       for {account, assets} <- accounts, {asset, n} <- assets do
         %{account: account, asset: asset, amount: n}
       end}
    end
  end

  defp encode_balances(other),
    do: {:error, invalid("balances must be a map, got: #{inspect(other)}")}

  defp encode_assets(assets) when is_map(assets) do
    with {:ok, pairs} <- map_entries(assets, "asset", &encode_amount/1),
         do: unique(pairs, "asset")
  end

  defp encode_assets(_), do: :error

  defp encode_amount(n) when is_integer(n), do: {:ok, Integer.to_string(n)}
  defp encode_amount(_), do: :error

  # Metadata values go to the interpreter as strings, like variables.
  defp encode_meta(meta) when is_map(meta) do
    with {:ok, accounts} <- map_entries(meta, "account", &encode_meta_keys/1),
         do: unique(accounts, "account")
  end

  defp encode_meta(other), do: {:error, invalid(":meta must be a map, got: #{inspect(other)}")}

  defp encode_meta_keys(keys) when is_map(keys) do
    with {:ok, pairs} <- map_entries(keys, "metadata key", &encode_value/1),
         do: unique(pairs, "metadata key")
  end

  defp encode_meta_keys(_), do: :error

  defp encode_value(v) when is_binary(v), do: if(String.valid?(v), do: {:ok, v}, else: :error)
  defp encode_value(n) when is_integer(n), do: {:ok, Integer.to_string(n)}

  defp encode_value({asset, n}) when is_binary(asset) and is_integer(n),
    do: {:ok, "#{asset} #{n}"}

  defp encode_value(_), do: :error

  defp encode_features(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, list},
      else: {:error, invalid(":features must be a list of strings, got: #{inspect(list)}")}
  end

  defp encode_features(other),
    do: {:error, invalid(":features must be a list of strings, got: #{inspect(other)}")}

  # Encodes every {key, value}; keys may be strings or atoms.
  defp map_entries(map, what, encode) do
    Enum.reduce_while(map, {:ok, []}, fn {k, v}, {:ok, acc} ->
      with {:ok, key} <- encode_key(k),
           {:ok, value} <- encode.(v) do
        {:cont, {:ok, [{key, value} | acc]}}
      else
        _ -> {:halt, {:error, invalid("invalid #{what} #{inspect(k)}: #{inspect(v)}")}}
      end
    end)
  end

  defp encode_key(k) when is_binary(k), do: if(String.valid?(k), do: {:ok, k}, else: :error)

  defp encode_key(k) when is_atom(k) and not is_nil(k) and not is_boolean(k),
    do: {:ok, Atom.to_string(k)}

  defp encode_key(_), do: :error

  # `%{amount: 1, "amount" => 2}` has two keys that become the same string.
  defp unique(pairs, what) do
    map = Map.new(pairs)

    if map_size(map) == length(pairs) do
      {:ok, map}
    else
      dup =
        pairs |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.find(fn {_, n} -> n > 1 end) |> elem(0)

      {:error, invalid("#{what} #{inspect(dup)} given twice (as a string and as an atom)")}
    end
  end

  defp invalid(message), do: Error.new("InvalidInput", message)
end
