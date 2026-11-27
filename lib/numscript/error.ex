defmodule Numscript.Error do
  @moduledoc """
  Erro de parse, de execução ou do runtime.

  `kind` é o nome do erro no interpretador (`"MissingFundsErr"`, `"ParserError"`,
  `"MissingVariableErr"`...) ou `"Runtime"`/`"Timeout"`. `start`/`end` são
  `{linha, coluna}` contando de 1, quando o erro aponta um trecho do script.
  `details` traz os campos do erro (ex.: `"needed"`, `"available"`, `"asset"`).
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
  def from_json(%{"kind" => kind, "message" => msg} = e, todos \\ []) do
    %__MODULE__{
      kind: kind,
      message: msg,
      start: pos(e["start"]),
      end: pos(e["end"]),
      details: e["details"] || %{},
      errors: Enum.map(todos, &from_json/1)
    }
  end

  defp pos(%{"line" => l, "col" => c}), do: {l, c}
  defp pos(_), do: nil

  @doc "Fundos insuficientes?"
  def missing_funds?(%__MODULE__{kind: k}), do: k == "MissingFundsErr"
end
