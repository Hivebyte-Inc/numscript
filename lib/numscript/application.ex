defmodule Numscript.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Compile the WASM once at boot; the pool then instantiates it on demand.
    if Application.get_env(:numscript, :compile_on_boot, true), do: Numscript.Runtime.load!()
    Supervisor.start_link([Numscript.Pool], strategy: :one_for_one, name: Numscript.Supervisor)
  end
end
