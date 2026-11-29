# numscript

[Numscript](https://docs.formance.com/numscript/), Formance's DSL for moving
money, for Elixir.

It runs the **official interpreter** (`github.com/formancehq/numscript`, MIT),
compiled to WebAssembly, inside [Wasmex](https://hex.pm/packages/wasmex). The
module is compiled once at boot and kept warm in a pool of instances, so a call
takes about **2 ms**. Nothing to install: the WASM ships in `priv/`.

The library is stateless: your ledger owns the balances.

```elixir
def deps do
  [{:numscript, "~> 0.2"}]
end
```

## Usage

```elixir
script = """
vars { monetary $amount }

send $amount (
  source      = @revenue allowing unbounded overdraft
  destination = {
    30%       to @savings
    remaining to @checking
  }
)
"""

{:ok, %Numscript.Result{postings: postings}} =
  Numscript.run(script, %{"amount" => {"USD/2", 100_000}})

# [%Numscript.Posting{source: "revenue", destination: "savings",  asset: "USD/2", amount: 30_000},
#  %Numscript.Posting{source: "revenue", destination: "checking", asset: "USD/2", amount: 70_000}]
```

### Balances and locking

The interpreter only knows the balances you pass; a missing account has zero.
Pass a map, or a function that receives the script's dependencies (sorted) and
returns the map. Use it to lock the accounts and read their balances inside the
same database transaction that writes the postings:

```elixir
Repo.transaction(fn ->
  {:ok, result} =
    Numscript.run(script, vars,
      balances: fn deps ->
        # deps: [{"checking", "USD/2"}, {"revenue", "USD/2"}, ...], always sorted,
        # so two transactions lock accounts in the same order (no deadlocks)
        MyLedger.lock_and_read!(deps)
      end
    )

  MyLedger.write_postings!(result.postings)
end)
```

Which accounts a script touches can depend on the metadata (`meta(@cfg, "dest")`)
and, with experimental features, on the balances themselves (an account built
from a balance). Pass `:meta` and it is used when working out the
dependencies. After the function returns, the dependencies are worked out
again with the balances it read: if the script would now touch an account the
function was not given, `run/3` refuses with
`%Numscript.Error{kind: "UnlockedDependencies", details: %{"unlocked" => [...]}}`
instead of running against an account that is not locked. This second look
costs one more call to the interpreter (about 2 ms).

### Errors

Errors are `%Numscript.Error{kind, message, start, end, details}`:

```elixir
{:error, %Numscript.Error{kind: "MissingFundsErr", details: %{"needed" => "500", "available" => "200"}}} =
  Numscript.run("send [USD/2 500] (source = @cash destination = @supplier)", %{},
    balances: %{"cash" => %{"USD/2" => 200}})

{:error, %Numscript.Error{kind: "ParserError", start: {2, 10}}} = Numscript.check("...")
```

`start` and `end` are `{line, column}` from 1, ready to highlight in an editor.

Input the library cannot pass on (a float amount, a variable that is a map, a
script that is not valid UTF-8, `%{amount: ..., "amount" => ...}` with the same
name twice, ...) returns `{:error, %Numscript.Error{kind: "InvalidInput"}}`:
`run/3`, `check/2` and `dependencies/4` do not raise for it. Waiting for an
instance or running past `:timeout` returns `kind: "Timeout"`.

### API

| Function | |
| --- | --- |
| `Numscript.run(script, vars, opts)` | postings, transaction and account metadata |
| `Numscript.check(script, opts)` | parses; returns the variables the script expects |
| `Numscript.dependencies(script, vars, balances, opts)` | accounts and assets read and written (`:meta`) |
| `Numscript.interpreter_version()` | version of the bundled interpreter |
| `Numscript.features()` | experimental feature flags |

`run/3` options: `:balances`, `:meta` (account metadata), `:features`, `:timeout`
(ms, default 5000, for each call to the interpreter, waiting for a free
instance included).

## Security

A Numscript script is code that moves money. Treat it like code, not like data.

- **`@world` has no limit.** Any account called `world` can send any amount:
  that is how money enters the ledger. This includes an account that comes
  from a variable or from metadata. `vars { account $from }` with
  `"from" => "world"` creates money out of nothing. If an account variable
  comes from a user (a form, an API parameter), check it is not `"world"`, or
  better, check it against the accounts that user may use. The same goes for
  `allowing unbounded overdraft`, which lets a source go negative without a
  limit.
- **Scripts written by users.** If end users write scripts, they can send from
  any account they name, mint from `@world`, overdraft and set metadata on any
  account. Check the postings in `Result` against what that user is allowed
  to do before writing them to the ledger. A script can also take up to
  `:timeout` of CPU and up to `memory_limit` of memory, and a few of them at a
  time can keep every instance of the pool busy. Keep the input size small
  and the timeout short for scripts you did not write.
- **The interpreter is sandboxed.** It runs as WebAssembly with no file
  system, no environment variables and no network (WASI with nothing opened),
  and each instance's memory is capped by `memory_limit`.
- **Locking.** See [Balances and locking](#balances-and-locking): `run/3` never
  runs against an account the `:balances` function was not given.

### Verifying the bundled WASM

`priv/numscript.wasm` ships compiled. At load, its SHA-256 is checked against
`priv/numscript.wasm.sha256`. This catches a corrupted file, not a tampered
one: both files come in the same package, so whoever can change one can
change the other. What ties the binary to its source is that the build is
reproducible. CI rebuilds it from `wasm/` on every push and fails if the hash
differs. To check it yourself (Go, the version in `wasm/go.mod`):

```sh
make wasm                                  # rebuilds priv/numscript.wasm
git diff --exit-code priv/numscript.wasm.sha256
```

For the copy in your `deps/`, compare it with a build from the same tag:

```sh
sha256sum deps/numscript/priv/numscript.wasm
git clone --branch vX.Y.Z https://github.com/Hivebyte-Inc/numscript && cd numscript && make wasm
cat priv/numscript.wasm.sha256
```

## Experimental features

Some constructs sit behind the interpreter's feature flags, for example account
interpolation:

```elixir
script = """
vars { account $parent }
send [USD/2 100] (source = @world destination = @$parent:savings)
"""

Numscript.run(script, %{"parent" => "people:ann"}, features: ["experimental-account-interpolation"])
```

They work, but Formance may still change them. `test/experimental_test.exs`
pins the behaviour this library relies on; it is the contract to check before
bumping the interpreter.

## Configuration

```elixir
config :numscript,
  pool_size: 8,                      # live instances (default: System.schedulers_online())
  memory_limit: 512 * 1024 * 1024,   # bytes per instance; a call needing more fails
  recycle_above: 64 * 1024 * 1024,   # bytes; see below
  compile_on_boot: true              # compile the WASM when the application starts
```

WebAssembly memory only grows: an instance that once ran a large script keeps
that memory while it lives, even if every later script is small. Memory does
not keep growing with normal use; it stays at the largest script seen (about
11 MiB after thousands of ordinary calls, about 43 MiB for an 80 KB script
splitting into 5,000 destinations). After each call, an instance whose memory
is above `recycle_above` is thrown away and a new one starts on the next
request. Starting one takes about 3 ms. `recycle_above: :infinity` never
recycles. `0` gives every call a fresh instance, so nothing is shared between
calls, at the cost of those 3 ms each time.

## How it works

`wasm/main.go` wraps the interpreter as a WASI reactor
(`GOOS=wasip1 GOARCH=wasm -buildmode=c-shared`) exporting `alloc`, `handle` and
`free`. Requests and responses are JSON, written to and read from the
instance's memory. A pool ([NimblePool](https://hex.pm/packages/nimble_pool))
keeps up to `pool_size` instances alive, each serving one call at a time and
used in the caller's process. A caller that gives up waiting leaves the line
without holding an instance. An instance is replaced when its call fails or
times out, when its caller dies or raises while holding it, or when it grew
past `recycle_above`.

### Upgrading the interpreter

```sh
cd wasm && go get github.com/formancehq/numscript@<version> && cd ..
make wasm          # rebuilds priv/numscript.wasm and its .sha256
mix test           # experimental_test.exs must stay green
```

## License

MIT. The bundled interpreter is © Formance, Inc, MIT; see `NOTICE`.
