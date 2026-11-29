defmodule Numscript.Pool do
  @moduledoc false
  # A small pool of live instances. Instances are created on demand, up to
  # `:pool_size` (default: the number of schedulers); callers wait in line when
  # all are busy. An instance whose call failed or timed out, or whose caller
  # died holding it, is thrown away and replaced on the next request.
  use GenServer

  alias Numscript.{Instance, Runtime}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Runs `fun.(instance)` with an instance from the pool."
  def with_instance(fun, timeout) do
    case GenServer.call(__MODULE__, :checkout, timeout) do
      {:ok, instance} ->
        try do
          result = fun.(instance)
          GenServer.cast(__MODULE__, {:checkin, instance, healthy?(result)})
          result
        catch
          kind, reason ->
            GenServer.cast(__MODULE__, {:checkin, instance, false})
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp healthy?({:ok, _}), do: true
  defp healthy?(_), do: false

  @impl true
  def init(opts) do
    size =
      Keyword.get(opts, :size) || Application.get_env(:numscript, :pool_size) ||
        System.schedulers_online()

    {:ok, %{size: size, idle: [], busy: %{}, waiting: :queue.new()}}
  end

  @impl true
  def handle_call(:checkout, from, state) do
    case take(state) do
      {:ok, instance, state} -> {:reply, {:ok, instance}, lend(state, instance, from)}
      :full -> {:noreply, %{state | waiting: :queue.in(from, state.waiting)}}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:checkin, instance, healthy?}, state) do
    {_, busy} = pop_busy(state.busy, instance)
    state = %{state | busy: busy}
    state = if healthy?, do: %{state | idle: [instance | state.idle]}, else: state
    {:noreply, serve_waiting(state)}
  end

  # The caller died holding an instance: it may be mid-call, so it is discarded.
  @impl true
  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    busy = state.busy |> Enum.reject(fn {_inst, {ref, _}} -> ref == mref end) |> Map.new()
    {:noreply, serve_waiting(%{state | busy: busy})}
  end

  defp take(%{idle: [instance | rest]} = state), do: {:ok, instance, %{state | idle: rest}}

  defp take(state) do
    if map_size(state.busy) < state.size do
      case Instance.new(Runtime.load!()) do
        {:ok, instance} -> {:ok, instance, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      :full
    end
  end

  defp lend(state, instance, {pid, _} = _from) do
    %{state | busy: Map.put(state.busy, instance, {Process.monitor(pid), pid})}
  end

  defp pop_busy(busy, instance) do
    case Map.pop(busy, instance) do
      {{mref, _pid}, busy} ->
        Process.demonitor(mref, [:flush])
        {:ok, busy}

      {nil, busy} ->
        {:missing, busy}
    end
  end

  defp serve_waiting(state) do
    case :queue.out(state.waiting) do
      {:empty, _} ->
        state

      {{:value, {pid, _} = from}, rest} ->
        if Process.alive?(pid) do
          case take(%{state | waiting: rest}) do
            {:ok, instance, state} ->
              GenServer.reply(from, {:ok, instance})
              lend(state, instance, from)

            :full ->
              state

            {:error, reason, state} ->
              GenServer.reply(from, {:error, reason})
              serve_waiting(state)
          end
        else
          serve_waiting(%{state | waiting: rest})
        end
    end
  end
end
