defmodule Numscript.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Compila o WASM uma vez no boot; cada execução só instancia o módulo pronto.
    if Application.get_env(:numscript, :compile_on_boot, true), do: Numscript.Runtime.load!()
    Supervisor.start_link([], strategy: :one_for_one, name: Numscript.Supervisor)
  end
end
