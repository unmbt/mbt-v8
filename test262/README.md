# Test262 Runner (`unmbt/v8_test262`)

A cross-platform (Windows, Linux, macOS) MoonBit runner for the official
[TC39 Test262](https://github.com/tc39/test262) ECMAScript conformance suite,
built on top of `unmbt/v8` (V8 `15.9.128.73` with embedded ICU `Intl` and `Temporal`).

## 1. Fetch TC39 Test262

The Test262 repository contains ~50,000 test files and is intentionally not
committed into this repository. Clone it on demand into the gitignored `target/`
directory:

```bash
git clone --depth 1 https://github.com/tc39/test262.git target/test262
```

For a fast sparse checkout:

```bash
git clone --depth 1 --filter=blob:none --sparse https://github.com/tc39/test262.git target/test262
git -C target/test262 sparse-checkout set \
  harness \
  test/language/expressions/addition \
  test/built-ins/JSON \
  test/built-ins/Set \
  test/built-ins/Promise \
  test/built-ins/ArrayBuffer
```

## 2. Build & Run

From the repository root:

```bash
# Run unit tests for the runner itself
moon test --target native test262

# Build standalone release binary
moon build --release --target native test262/cmd/main

# Run a specific subdirectory
moon run --release test262/cmd/main -- language/expressions/addition

# Run multiple subdirectories
moon run --release test262/cmd/main -- built-ins/JSON built-ins/Set built-ins/Promise

# Run with strictness mode and limit
moon run --release test262/cmd/main -- --mode both --limit 500 language/expressions
```

## Options

| Flag | Description |
| --- | --- |
| `--test262 <dir>` | Path to `tc39/test262` checkout (default: `target/test262`) |
| `--mode <default\|strict\|both>` | Strictness mode for tests without `onlyStrict`/`noStrict`/`raw` |
| `--limit <n>` | Stop after processing `<n>` files |
| `--timeout <ms>` | Per-test V8 execution timeout in ms (default: `5000`) |
| `--max-failures <n>` | Maximum failure details printed (default: `20`) |
| `-v`, `--verbose` | Print every passing and failing test |

## Scope & Conformance Results

Full TC39 Test262 suite (`54,406` `.js` files = `54,111` tests + `295` `_FIXTURE` files) on V8 `15.9.128.73`:

- **Passed**: `52,591 / 54,111` (**97.19%** of all tests; **99.57%** of `52,820` executed tests), vs official V8 `d8` **97.65%** (`52,842 / 54,111`).
- Supports normal, strict, `raw`, `annexB`, `staging`, `module` (static `import`/`export`, dynamic `import()`, `import.meta.url`, top-level `await`), `intl402` (embedded ICU `Intl.*`), `Temporal`, `$262.evalScript`, `$262.createRealm`, `$262.detachArrayBuffer`, negative (`parse` / `resolution` / `runtime`), and `async` (Promise microtask queue) tests.
- Automatically skips:
  - Unshipped / experimental proposals not enabled by default in V8 15.9 (`ShadowRealm`, `decorators`, `immutable-arraybuffer`, `import-defer`, `source-phase-imports`, etc.)
  - Unimplemented host-specific `$262` hooks (`$262.gc`, `$262.agent`, `IsHTMLDDA`)
