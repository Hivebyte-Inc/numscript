defmodule Numscript.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source "https://github.com/Hivebyte-Inc/numscript"

  def project do
    [
      app: :numscript,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Numscript, Formance's DSL for moving money: the official interpreter compiled to WebAssembly, running in Wasmex.",
      source_url: @source,
      docs: [
        main: "readme",
        extras: ["README.md", "CHANGELOG.md", "NOTICE"],
        source_ref: "v#{@version}"
      ],
      package: [
        licenses: ["MIT"],
        links: %{"Source" => @source, "Numscript" => "https://github.com/formancehq/numscript"},
        files:
          ~w(lib priv/numscript.wasm priv/numscript.wasm.sha256 wasm/main.go wasm/go.mod wasm/go.sum Makefile mix.exs README.md CHANGELOG.md LICENSE NOTICE)
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto], mod: {Numscript.Application, []}]
  end

  defp deps do
    [
      {:wasmex, "~> 0.18.1"},
      {:nimble_pool, "~> 1.1"},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end
end
