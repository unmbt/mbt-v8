# mbt-v8

English | [简体中文](./README.zh.md)

High-performance V8 JavaScript engine bindings for MoonBit Native—built with a thin C++ ABI shim and prebuilt `libv8_monolith` binaries, with **zero Rust toolchain dependency**.

## Features

- **Direct C++ Shim Architecture**: `MoonBit -> C FFI -> Thin C++ Shim -> V8`. Eliminates intermediate Rust bridge layers, keeping all V8 stack-allocated RAII objects (`HandleScope`, `TryCatch`, `Context::Scope`) strictly inside C++.
- **No Local V8 Compilation**: Automatically fetches platform-matched prebuilt `libv8_monolith` static libraries and headers—no `depot_tools`, `gn`, or `ninja` setup required.
- **Full V8 JIT Enabled**: Initializes V8's default multi-threaded platform out of the box (Ignition + Sparkplug + Maglev + TurboFan).
- **Safe Dual-GC Lifecycle**: Reference-counted `Isolate` wrappers and slot-based host callback trampolines prevent use-after-free bugs regardless of MoonBit/V8 garbage collection order.
- **First-Class TypeScript & Bytecode Support**:
  - Built-in `.ts` execution via [`ts_strip`](https://github.com/unmbt/ts_strip) with exact line-number preservation.
  - V8 **Code Cache** compilation (`kEagerCompile` supported for sourceless bytecode execution).
  - V8 **Heap Snapshots** for millisecond cold starts.

## Platform Support

Target: **MoonBit `native` backend only**.

| Platform | Architecture | Prebuilt `libv8_monolith` | Status |
| :--- | :--- | :--- | :--- |
| macOS | `arm64` (Apple Silicon) | Included | Supported |
| Linux | `x86_64` (glibc) | Included | Supported |
| Windows | `x86_64` (MSVC) | Included | Supported (Phase 0 verified) |

> **macOS Distribution Note**: Unsigned local development binaries run V8 JIT directly. If you code-sign a release binary with Hardened Runtime enabled, include the `com.apple.security.cs.allow-jit` entitlement.

## Installation

```bash
moon add unmbt/v8
```

Fetch the prebuilt V8 static library for your current platform and sync `moon.pkg` (pure MoonBit `.mbtx`, zero Node.js dependency):

```bash
moonx scripts/fetch_v8.mbtx --configure
```

> **Proxy & Mirror Support**: Resolves proxies in order `MBT_V8_PROXY` > `HTTPS_PROXY`/`ALL_PROXY`/`HTTP_PROXY` > automatic Windows/macOS system proxy detection (disable with `MBT_V8_NO_SYSTEM_PROXY=1`). Also supports `MBT_V8_MIRROR`, `MBT_V8_URL`, and `MBT_V8_LOCAL_ARCHIVE`, with mandatory SHA-256 verification on every path. Pass `--dry-run` to inspect resolved proxy and URL.

Ensure your project targets `native` in `moon.mod`:

```moonbit
preferred_target = "native"
```

## Quick Start

### 1. Evaluate JavaScript & TypeScript

```moonbit
fn main {
  @v8.init_v8()

  try {
    let isolate = @v8.Isolate::new()
    let ctx = @v8.Context::new(isolate)

    let js_res = ctx.eval_js("1 + 2 * 3")
    println(js_res) // 7

    let ts_code =
      #|const add = (a: number, b: number): number => a + b
      #|add(20, 22)
    let ts_res = ctx.eval_ts(ts_code, filename="math.ts")
    println(ts_res) // 42

    isolate.dispose()
  } catch {
    e => println("V8 error: \{e}")
  }
}
```

### 2. Call MoonBit Functions from JavaScript

```moonbit
ctx.register_fn("greet_from_mbt", fn(args) {
  let name = if args.length() > 0 { args[0] } else { "world" }
  "Hello from MoonBit, \{name}!"
})

let out = ctx.eval_js("greet_from_mbt('V8')")
println(out) // Hello from MoonBit, V8!
```

### 3. Compile & Execute V8 Bytecode (Code Cache)

```moonbit
let source = b"function fib(n) { return n <= 1 ? n : fib(n - 1) + fib(n - 2); } fib(20)"

// Compile with kEagerCompile enabled
let cache = isolate.compile_code_cache(source, eager=true)

// Execute directly using the cached bytecode
let result = ctx.eval_with_code_cache(source, cache, filename="fib.js")
println(result) // 6765
```

> **Note**: V8 Code Cache and Heap Snapshots are bound to the exact V8 version, CPU architecture, and build flags. Use them for cold-start acceleration and local caching rather than cross-platform distribution.

### 4. Cold-Start Optimization with Heap Snapshots

```moonbit
let snapshot = @v8.create_snapshot(b"globalThis.APP_VERSION = '1.0.0';")
let fast_isolate = @v8.Isolate::new(snapshot=snapshot)
let fast_ctx = @v8.Context::new(fast_isolate)
println(fast_ctx.eval_js("APP_VERSION")) // 1.0.0
fast_isolate.dispose()
```

## Architecture

```text
MoonBit Safe API (Isolate / Context / V8Error / ts_strip)
        │
        ▼  extern "C" FFI (#borrow / external object finalizers)
Thin C++ Shim (csrc/v8_shim.cc)
  ├── Owns all V8 stack RAII scopes (HandleScope / TryCatch / Locker)
  ├── Ref-counted MbtIsolate guarding v8::Global disposal order
  └── Slot-ID host callback trampoline
        │
        ▼  Static Link
Prebuilt libv8_monolith (Full JIT + Code Cache + Snapshot)
```

## CLI Binary, Test262 & Memory Safety Testing

```bash
# Check & run workspace tests (unmbt/v8 + README.mbt.md + unmbt/v8_test262)
moon check --deny-warn --target native
moon test --target native

# Build standalone native CLI (`mbt-v8`) and run JS/TS/ESM
moon build --release --target native cmd/main
moon run --release cmd/main -- --ts -e "const add = (a: number, b: number): number => a + b; add(20, 22)"

# Run TC39 Test262 conformance tests (see test262/README.md)
moon build --release --target native test262/cmd/main
moon run --release test262/cmd/main -- language/expressions/addition built-ins/JSON built-ins/Set

# Run full AddressSanitizer memory safety gate (Linux LSan / macOS Clang / Windows MSVC)
moonx scripts/run_asan.mbtx
```

## License

MIT, see [LICENSE](LICENSE). Third-party components (V8, `unmbt/ts-strip`, `moonbitlang/core`, ...) keep their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
