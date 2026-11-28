defmodule Numscript.MixProject do
  use Mix.Project

  @version "0.1.1"

  def project do
    [
      app: :numscript,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Numscript (Formance) para Elixir: o interpretador oficial compilado para WASM, rodando no Wasmex.",
      package: [
        licenses: ["MIT"],
        files:
          ~w(lib priv/numscript.wasm wasm/main.go wasm/go.mod wasm/go.sum mix.exs README.md LICENSE)
      ]
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Numscript.Application, []}]
  end

  defp deps do
    [{:wasmex, "~> 0.18.1"}]
  end
end
