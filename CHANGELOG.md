# Changelog

## [0.3.0](https://github.com/Hivebyte-Inc/numscript/compare/v0.2.0...v0.3.0) (2026-11-29)


### ⚠ BREAKING CHANGES

* a nil variable is now InvalidInput (it used to become ""), :timeout now covers waiting for an instance plus running, and a timeout returns an error instead of exiting the caller.

### Features

* NimblePool, input validation and a lock check for balances functions ([dc4f20b](https://github.com/Hivebyte-Inc/numscript/commit/dc4f20b20314b56b80c4ea8925ca8d26a4851586))

## 0.2.0 (2026-11-28)

* Warm instance pool: the WASM is a WASI reactor and the Go runtime starts once
  per instance; about 2 ms per call (was about 25 ms).
* The module's SHA-256 is checked against `priv/numscript.wasm.sha256` at load.
* `Numscript.interpreter_version/0` and `Numscript.features/0`.
* `test/experimental_test.exs` pins the behaviour behind feature flags.
* `NOTICE` with Formance's license; docs, errors and tests in English.
* `Numscript.encode_vars/1` replaces `codificar_vars/1`.

## 0.1.1

* A `//` comment on the last line, with no newline after it, no longer breaks parsing.

## 0.1.0

* First version: `check/1`, `dependencies/3` and `run/3` over the official
  interpreter compiled to WASM.
