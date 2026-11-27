defmodule Numscript.Posting do
  @moduledoc "Uma partida: `amount` de `asset` sai de `source` e entra em `destination`."
  defstruct [:source, :destination, :asset, :amount]

  @type t :: %__MODULE__{
          source: String.t(),
          destination: String.t(),
          asset: String.t(),
          amount: non_neg_integer()
        }
end

defmodule Numscript.Result do
  @moduledoc "Resultado de `Numscript.run/3`."
  defstruct postings: [], tx_meta: %{}, accounts_meta: []
  @type t :: %__MODULE__{postings: [Numscript.Posting.t()], tx_meta: map(), accounts_meta: list()}
end
