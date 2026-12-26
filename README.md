# mbt-v8

English | [简体中文](./README.zh.md)

High-performance V8 JavaScript engine bindings for MoonBit Native—built with a thin C++ ABI shim and prebuilt `libv8_monolith` binaries, with **zero Rust toolchain dependency**.

## Features

- **Direct C++20 Shim Architecture**: `MoonBit -> C FFI -> Thin C++20 Shim -> V8 15.9.128.73`. Eliminates intermediate Rust bridge layers, keeping all V8 stack-allocated RAII objects (`HandleScope`, `TryCatch`, `Context::Scope`, `Locker`) strictly inside C++.
- **No Local V8 Compilation**: Automatically fetches platform-matched prebuilt `libv8_monolith` static libraries and headers built reproducibly from [`v8-builder/`](./v8-builder/README.md)—no `depot_tools`, `gn`, `ninja`, Rust, or Node.js setup required.
- **Full V8 15.9 JIT + Modern Web Standards**: Ignition + Sparkplug + Maglev + TurboFan JIT, **embedded ICU `Intl`** (no external `icudtl.dat`), **`Temporal`**, **`WebAssembly`**, ES2025/2026 (`Float16Array`, `RegExp.escape`, `Uint8Array.fromBase64`, `Math.sumPrecise`, `DisposableStack`), **97.19% full TC39 Test262 pass rate** (`52,591 / 54,111`, vs official V8 `d8` `97.65%`).
- **Safe Dual-GC Lifecycle & Sandbox Hardening**: Atomically reference-counted `MbtIsolate` wrappers, slot-based host callbacks, per-eval `timeout_ms` watchdog termination, `max_heap_mb` heap + `ArrayBuffer` limits, and verified 3-OS ASan + Linux LSan (0 leaks).
- **First-Class TypeScript, ESM, Bytecode & Binary Interop**:
  - Built-in `.ts` execution via pure MoonBit [`ts-strip`](https://github.com/unmbt/ts-strip) with 1:1 line-number stack alignment.
  - Full ES Modules: static `import`/`export`, **dynamic `import()`**, `import.meta.url`, top-level `await`, and `moonbitlang/core/async` Promise/Timer event loop.
  - Cross-realm `Context::new_realm()` / `Context::global_object()`, safe `Context::detach_array_buffer()`, UTF-16 direct string fast-path, and zero-copy `V8Buffer` (`std::shared_ptr<v8::BackingStore>`).
  - V8 **Code Cache** (`kEagerCompile` sourceless execution) and V8 **Heap Snapshots** for millisecond cold starts.

## Platform Support

Target: **MoonBit `native` backend only** (V8 `15.9.128.73`, Chrome 159 Stable baseline).

| Platform | Architecture | Prebuilt `libv8_monolith` | Status |
| :--- | :--- | :--- | :--- |
| macOS | `arm64` (Apple Silicon) | Included (`~29 MB`) | CI & ASan verified |
| Linux | `x86_64` (glibc) | Included (`~35 MB`) | CI & ASan/LSan verified |
| Windows | `x86_64` (MSVC) | Included (`~62 MB`) | CI & ASan verified |

> **macOS Distribution Note**: Unsigned local development binaries run V8 JIT directly. If you code-sign a release binary with Hardened Runtime enabled, include the `com.apple.security.cs.allow-jit` entitlement.

## Installation

### Downstream Consumer Project (Recommended)

Add `unmbt/v8` to your native MoonBit project (or include `mbt-v8` as a `moon.work` member), then run the one-step `--consumer` setup to fetch the platform-matched `libv8_monolith` and wire canonical link paths into both `unmbt/v8/moon.pkg` and your package's `moon.pkg`:

```bash
moon add unmbt/v8
moonx .mooncakes/unmbt/v8/scripts/fetch_v8.mbtx --consumer
moon test --target native
```

For multi-package workspaces (e.g. local `moon.work` member `../mbt-v8` consumed by `packages/my-app/moon.pkg`):

```bash
moonx ../mbt-v8/scripts/fetch_v8.mbtx --consumer --pkg-dir ../mbt-v8 --target-pkg packages/my-app/moon.pkg
```

Pass `--print-link-json` to inspect the resolved `cc`, `stub-cc`, `stub-cc-flags`, and `cc-link-flags` for custom build scripts.

### Standalone `mbt-v8` Repository Development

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

## Comparison with Other MoonBit JS Engines

Three active MoonBit Native JavaScript engine bindings exist with distinct design trade-offs: **`unmbt/v8` (`mbt-v8`)**, [`justjavac/moonbit-quickjs`](https://github.com/justjavac/moonbit-quickjs), and [`mizchi/v8.mbt`](https://github.com/mizchi/v8-mbt) (`mizchi/v8-mbt` redirects to `mizchi/v8.mbt`).

| Dimension | `unmbt/v8` (`mbt-v8`) | `justjavac/moonbit-quickjs` | `mizchi/v8.mbt` |
| :--- | :--- | :--- | :--- |
| **Underlying Engine** | **V8 `15.9.128.73`** (full JIT: Ignition / Sparkplug / Maglev / TurboFan) | **QuickJS** (pure interpreter, no JIT) | **V8** via `rusty_v8` (full JIT) |
| **FFI & Toolchain** | Direct thin C++20 shim + prebuilt `libv8_monolith` (**zero Rust, zero Node.js**) | Vendored QuickJS C source compiled by MoonBit `native-stub` (**zero download**) | MoonBit -> C FFI -> Rust C ABI bridge -> `rusty_v8` (Cargo/Rust for source builds; Node `.mjs` consumer setup) |
| **Binary Size & Setup** | Prebuilt static lib (~29–62 MB), 1-step `moonx scripts/fetch_v8.mbtx --configure` | Tiny footprint (<1 MB), works immediately after `moon add` | Large (Rust/V8 bridge download or Cargo build via `setup-consumer.mjs` / `just bootstrap`) |
| **Standards & Built-ins** | ES2025/2026 + **embedded ICU `Intl`** (no `icudtl.dat`) + **`Temporal`** + **`WebAssembly`** + static/dynamic `import()` + `import.meta.url` + cross-realm (`new_realm`) | Core ES2023/2024 + ESM loader (no built-in ICU `Intl`, `Temporal`, or `WebAssembly`; Atomics off on Windows) | Modern V8 ES standards + `eval_module_*` + preloaded dynamic `import()` |
| **TC39 Test262** | **97.19%** full suite (`52,591 / 54,111`, vs official V8 `d8` `97.65%`) | Bundled Test262 runner (QuickJS spec coverage) | No bundled Test262 conformance runner |
| **TypeScript Support** | **Built-in** pure MoonBit `unmbt/ts-strip` (`eval_ts`, `.ts` ESM, 1:1 line-number alignment) | Not built-in | Not built-in |
| **Code Cache / Snapshot / Zero-Copy** | **V8 Code Cache** (`kEagerCompile` sourceless) + **Heap Snapshot** + UTF-16 direct strings + zero-copy `V8Buffer` (`BackingStore`) | QuickJS bytecode + `ArrayBuffer` detach + JSON host callbacks | `SnapshotBuilder` / `RuntimeImage` + Deno-style ops |
| **Async & Runtime Layer** | Minimal core `moonbitlang/core/async` Promise / TLA / `setTimeout` / `setInterval` bridge | Sync execution + interrupt handler (host provides event loop) | Rich Deno-core-style async ops queue, resource table, minimal `Deno` / `Node` (`process`, `Buffer`) compat shims & `oden` CLI |
| **Sandbox & Memory Safety** | Per-eval watchdog `timeout_ms`, `max_heap_mb` (JS heap + `ArrayBuffer::Allocator`), verified 3-OS ASan + Linux LSan (0 leaks) | Interrupt flags + `new_context_with_intrinsics` allowlist + scoped `Runtime`/`Context` | V8 `Isolate` lifecycle + Rust bridge ownership |
| **License** | **MIT** | **MIT** | **Apache-2.0** |

### Which One Should I Choose?

- **Choose `unmbt/v8` (`mbt-v8`)** when you want **full V8 JIT performance**, **zero Rust / zero Node.js dependencies**, **native TypeScript execution** (`eval_ts` / `.ts` ESM with exact stack line numbers), **modern standards out of the box** (`Intl` with embedded ICU, `Temporal`, `WebAssembly`, dynamic `import()`, cross-realm), **V8 Code Cache / Heap Snapshots**, **zero-copy `V8Buffer`**, or **hardened untrusted-script sandboxing** (`timeout_ms` + `max_heap_mb`) under the **MIT** license.
- **Choose `justjavac/moonbit-quickjs`** when **tiny binary size**, **low memory overhead**, **zero prebuilt downloads** (`moon add` and build immediately), or **minimal intrinsic allowlists** (`new_context_with_intrinsics`) matter more than JIT throughput or `Intl`/`Temporal`/`WebAssembly`—for example, lightweight CLI plugins, rule/config scripting, or embedded tooling.
- **Choose `mizchi/v8.mbt`** when you want a **Deno-core-style runtime scaffold** out of the box (async ops queue, resource table, minimal `Deno`/`Node` compatibility globals like `process`/`Buffer`/`Deno.sleep`, or the `oden` CLI) and are comfortable depending on a Rust/`rusty_v8` bridge under **Apache-2.0**.

## License

MIT, see [LICENSE](LICENSE). Third-party components (V8, `unmbt/ts-strip`, `moonbitlang/core`, ...) keep their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
