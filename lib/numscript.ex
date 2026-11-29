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
    with {:ok, r} <- request(%{op: "version"}), do: {:ok, r["numscript"]}
  end

  @doc """
  Parses the script. Returns the variables it expects (`name => type`). On a
  syntax error, `Error.errors` lists every error found.
  """
  @spec check(String.t()) :: {:ok, %{vars: %{String.t() => String.t()}}} | {:error, Error.t()}
  def check(script) do
    with {:ok, r} <- request(%{op: "check", script: script}), do: {:ok, %{vars: r["vars"]}}
  end

  @doc """
  Accounts and assets the script reads (`reads`, its sources) and writes
  (`writes`). Lock them before running, always in the same order (the lists
  are sorted).
  """
  @spec dependencies(String.t(), vars(), balances()) ::
          {:ok, %{reads: [dependency()], writes: [dependency()]}} | {:error, Error.t()}
  def dependencies(script, vars \\ %{}, balances \\ %{}) do
    req = %{
      op: "deps",
      script: script,
      vars: encode_vars(vars),
      balances: encode_balances(balances)
    }

    with {:ok, r} <- request(req) do
      {:ok, %{reads: deps(r["reads"]), writes: deps(r["writes"])}}
    end
  end

  @doc """
  Runs the script. Options:

    * `:balances` - a balances map, or `fn dependencies -> map end` (see the moduledoc)
    * `:meta` - account metadata, `%{"account" => %{"key" => "value"}}`
    * `:features` - experimental feature flags to enable (`features/0`)
    * `:timeout` - in ms (default 5000)
  """
  @spec run(String.t(), vars(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def run(script, vars \\ %{}, opts \\ []) do
    with {:ok, balances} <- resolve_balances(script, vars, Keyword.get(opts, :balances, %{})) do
      req = %{
        op: "run",
        script: script,
        vars: encode_vars(vars),
        balances: encode_balances(balances),
        meta: Keyword.get(opts, :meta, %{}),
        features: Keyword.get(opts, :features, [])
      }

      with {:ok, r} <- request(req, opts) do
        {:ok,
         %Result{
           postings: Enum.map(r["postings"], &posting/1),
           tx_meta: r["txMeta"] || %{},
           accounts_meta: r["accountsMeta"] || []
         }}
      end
    end
  end

  defp resolve_balances(script, vars, fun) when is_function(fun, 1) do
    with {:ok, %{reads: reads, writes: writes}} <- dependencies(script, vars) do
      {:ok, fun.(Enum.uniq(reads ++ writes) |> Enum.sort())}
    end
  end

  defp resolve_balances(_script, _vars, balances) when is_map(balances), do: {:ok, balances}

  defp request(req, opts \\ []) do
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

  @doc """
  Variables in the interpreter's format (all strings): `{asset, integer}`
  becomes `"asset integer"`, integers become strings.
  """
  @spec encode_vars(vars()) :: %{String.t() => String.t()}
  def encode_vars(vars) do
    Map.new(vars, fn
      {k, {asset, n}} when is_integer(n) -> {to_string(k), "#{asset} #{n}"}
      {k, n} when is_integer(n) -> {to_string(k), Integer.to_string(n)}
      {k, v} -> {to_string(k), to_string(v)}
    end)
  end

  defp encode_balances(balances) do
    for {account, assets} <- balances, {asset, n} <- assets do
      %{account: account, asset: asset, amount: Integer.to_string(n)}
    end
  end
end
