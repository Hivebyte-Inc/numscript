defmodule Numscript.Error do
  @moduledoc """
  A parse, execution or runtime error.

  `kind` is the error's name in the interpreter (`"MissingFundsErr"`,
  `"ParserError"`, `"MissingVariableErr"`, ...) or one of this library's:

    * `"InvalidInput"` - a variable, balance, metadata value or script that
      cannot be passed to the interpreter (a float, a map, invalid UTF-8, the
      same name given as an atom and as a string, ...)
    * `"UnlockedDependencies"` - with the balances read, the script would touch
      accounts the `:balances` function was not given (`details["unlocked"]`)
    * `"Timeout"` - no free instance, or the script ran past `:timeout`
    * `"Runtime"` - the WebAssembly instance failed (out of `memory_limit`, ...)

  `start`/`end` are `{line, column}`, counting from 1, when the error points
  at a piece of the script. `details` has the error's fields (for example
  `"needed"`, `"available"` and `"asset"` for missing funds).
  """
  defexception [:kind, :message, :start, :end, details: %{}, errors: []]

  @type t :: %__MODULE__{
          kind: String.t(),
          message: String.t(),
          start: {pos_integer(), pos_integer()} | nil,
          end: {pos_integer(), pos_integer()} | nil,
          details: map(),
          errors: [t()]
        }

  def new(kind, message), do: %__MODULE__{kind: kind, message: message}

  @doc false
  def from_json(%{"kind" => kind, "message" => msg} = e, all \\ []) do
    %__MODULE__{
      kind: kind,
      message: msg,
      start: pos(e["start"]),
      end: pos(e["end"]),
      details: e["details"] || %{},
      errors: Enum.map(all, &from_json/1)
    }
  end

  defp pos(%{"line" => l, "col" => c}), do: {l, c}
  defp pos(_), do: nil

  @doc "Is it a lack of funds?"
  def missing_funds?(%__MODULE__{kind: k}), do: k == "MissingFundsErr"
end
