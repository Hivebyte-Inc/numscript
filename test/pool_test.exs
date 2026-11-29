defmodule Numscript.PoolTest do
  # Each test starts a pool of its own (the `:pool` option is internal), so it
  # can control the size and hold instances without touching the shared one.
  use ExUnit.Case, async: true

  alias Numscript.Pool

  @script "send [USD/2 1] (source = @world destination = @b)"

  defp start_pool(opts) do
    name = :"pool_#{System.unique_integer([:positive])}"
    start_supervised!({Pool, Keyword.put(opts, :name, name)})
    name
  end

  # Takes the pool's only instance and keeps it until told to let go.
  defp hold(pool) do
    test = self()

    holder =
      spawn(fn ->
        Pool.with_instance(
          pool,
          fn instance ->
            send(test, {:holding, self()})

            receive do
              :release -> {:ok, instance}
            end
          end,
          1_000
        )

        send(test, :released)
      end)

    assert_receive {:holding, ^holder}
    holder
  end

  test "pool_size 1, two callers: the second waits and gets its answer" do
    pool = start_pool(size: 1)
    holder = hold(pool)

    second = Task.async(fn -> Numscript.run(@script, %{}, pool: pool) end)
    assert Task.yield(second, 200) == nil, "the second caller should be waiting"

    send(holder, :release)
    assert {:ok, %{postings: [%{amount: 1}]}} = Task.await(second)
  end

  test "a caller that gives up waiting gets a Timeout and costs the pool nothing" do
    pool = start_pool(size: 1)
    holder = hold(pool)

    assert {:error, %Numscript.Error{kind: "Timeout"}} =
             Numscript.run(@script, %{}, pool: pool, timeout: 100)

    send(holder, :release)
    assert_receive :released

    # Had the instance been handed to the caller that left, this would hang.
    assert {:ok, _} = Numscript.run(@script, %{}, pool: pool, timeout: 1_000)
  end

  test "a caller that gives up, catches the exit and lives on does not take the instance" do
    pool = start_pool(size: 1)
    holder = hold(pool)

    # The process stays alive after its timeout, and waits a little longer.
    assert {:error, %{kind: "Timeout"}} = Numscript.run(@script, %{}, pool: pool, timeout: 50)
    send(holder, :release)
    assert_receive :released

    for _ <- 1..3, do: assert({:ok, _} = Numscript.run(@script, %{}, pool: pool, timeout: 1_000))
  end

  test "a caller killed while holding the instance: the pool recovers" do
    pool = start_pool(size: 1)
    holder = hold(pool)

    Process.exit(holder, :kill)
    assert {:ok, _} = Numscript.run(@script, %{}, pool: pool, timeout: 1_000)
  end

  test "an exception inside the checkout discards the instance and is re-raised" do
    pool = start_pool(size: 1)

    assert_raise RuntimeError, fn ->
      Pool.with_instance(pool, fn _ -> raise "boom" end, 1_000)
    end

    assert {:ok, _} = Numscript.run(@script, %{}, pool: pool)
  end

  defp instance_used(pool) do
    Pool.with_instance(pool, fn instance -> {:ok, instance} end, 1_000)
  end

  test "an instance is reused while its memory stays under recycle_above" do
    pool = start_pool(size: 1, recycle_above: :infinity)
    assert instance_used(pool) == instance_used(pool)
  end

  test "recycle_above: 0 gives every call a fresh instance" do
    pool = start_pool(size: 1, recycle_above: 0)
    refute instance_used(pool) == instance_used(pool)
  end

  test "an instance that grew past recycle_above is replaced" do
    pool = start_pool(size: 1, recycle_above: 32 * 1024 * 1024)
    first = instance_used(pool)
    assert instance_used(pool) == first

    assert {:ok, _} = Numscript.run(big_script(5_000), %{}, pool: pool, timeout: 20_000)
    refute instance_used(pool) == first
  end

  test "a script past memory_limit fails cleanly and the pool keeps working" do
    pool = start_pool(size: 1, memory_limit: 24 * 1024 * 1024)

    assert {:error, %Numscript.Error{kind: "Runtime"}} =
             Numscript.run(big_script(20_000), %{}, pool: pool, timeout: 20_000)

    assert {:ok, _} = Numscript.run(@script, %{}, pool: pool)
  end

  test "a script that takes longer than the timeout: Timeout, and the next call works" do
    pool = start_pool(size: 1)

    assert {:error, %Numscript.Error{kind: "Timeout"}} =
             Numscript.run(big_script(20_000), %{}, pool: pool, timeout: 100)

    assert {:ok, _} = Numscript.run(@script, %{}, pool: pool)
  end

  # A destination split in `n` parts: slow to parse and memory hungry.
  defp big_script(n) do
    parts = Enum.map_join(1..n, " ", &"1/#{n} to @a#{&1}")
    "send [USD/2 #{n}] (source = @world destination = { #{parts} })"
  end
end
