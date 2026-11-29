defmodule Numscript.Pool do
  @moduledoc false
  # A pool of live instances, on NimblePool. Instances are created on demand,
  # up to `:pool_size` (default: the number of schedulers); callers wait in
  # line when all are busy, up to their timeout.
  #
  # The instance is used in the caller's process. NimblePool takes care of the
  # hard cases: a caller that gives up waiting is taken out of the line (it is
  # never handed an instance later), and an instance whose caller died or
  # raised while holding it is thrown away.
  #
  # An instance is also thrown away, and replaced on the next request, when its
  # call failed or timed out (the Go runtime inside may be half-way through
  # something), or when its memory grew past `:recycle_above`: WebAssembly
  # memory only grows, so an instance that once ran a large script would keep
  # that memory for good.
  @behaviour NimblePool

  alias Numscript.{Instance, Runtime}

  @mib 1024 * 1024
  @defaults [memory_limit: 512 * @mib, recycle_above: 64 * @mib]

  def child_spec(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    size =
      opts[:size] || Application.get_env(:numscript, :pool_size) || System.schedulers_online()

    config =
      Map.new(@defaults, fn {key, default} ->
        {key,
         Keyword.get_lazy(opts, key, fn -> Application.get_env(:numscript, key, default) end)}
      end)

    %{
      id: name,
      start:
        {NimblePool, :start_link,
         [[worker: {__MODULE__, config}, pool_size: size, lazy: true, name: name]]}
    }
  end

  @doc """
  Runs `fun.(instance)` with an instance from `pool`, waiting at most
  `timeout` ms for one to be free. Returns `{:error, :timeout}` if none was.
  """
  def with_instance(pool \\ __MODULE__, fun, timeout) do
    NimblePool.checkout!(
      pool,
      :checkout,
      fn _from, {instance, config} ->
        result = fun.(instance)
        {result, if(keep?(result, instance, config), do: :keep, else: :discard)}
      end,
      timeout
    )
  catch
    :exit, {:timeout, {NimblePool, :checkout, _}} -> {:error, :timeout}
  end

  defp keep?({:ok, _}, _instance, %{recycle_above: :infinity}), do: true
  defp keep?({:ok, _}, instance, %{recycle_above: max}), do: Instance.memory_size(instance) <= max
  defp keep?(_error, _instance, _config), do: false

  @impl NimblePool
  def init_worker(config) do
    # About 3 ms: the module is already compiled (Runtime.load!/0, at boot).
    case Instance.new(Runtime.load!(), config.memory_limit) do
      {:ok, instance} -> {:ok, instance, config}
      {:error, reason} -> raise "could not start a numscript instance: #{inspect(reason)}"
    end
  end

  @impl NimblePool
  def handle_checkout(:checkout, _from, instance, config),
    do: {:ok, {instance, config}, instance, config}

  @impl NimblePool
  def handle_checkin(:keep, _from, instance, config), do: {:ok, instance, config}
  def handle_checkin(:discard, _from, _instance, config), do: {:remove, :discard, config}
end
