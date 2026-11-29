defmodule Numscript.Error do
  @moduledoc """
  A parse, execution or runtime error.

  `kind` is the error's name in the interpreter (`"MissingFundsErr"`,
  `"ParserError"`, `"MissingVariableErr"`, ...) or `"Runtime"`/`"Timeout"`.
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
