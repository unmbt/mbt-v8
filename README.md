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
  - Full ES Modules: static `import`/`export`, **dynamic `import()`**, `import.meta.url`, top-level `await`, `Context::load_esm()` / `load_esm_with_cache()` returning module namespaces with unified static+dynamic singleton module caching, and `moonbitlang/core/async` Promise/Timer event loop.
  - **Embedded Server / SSR Runtime Primitives**: direct `V8Value` object/array/function manipulation (`new_object`, `new_array`, `new_int32`, `new_uint8_array`, `new_value_fn`, `get_property`/`set_property`/`delete_property`, `get_index`/`set_index`, `V8Value::call` with `this` binding and `timeout_ms`), custom microtask-pump `Promise` inspection (`PromiseState`, `promise_state`, `promise_result`, `promise_reason`), and explicit GC pressure control (`Isolate::low_memory_notification`).
  - Cross-realm `Context::new_realm()` / `Context::global_object()`, safe `Context::detach_array_buffer()`, UTF-16 direct string fast-path, and zero-copy `V8Buffer` (`std::shared_ptr<v8::BackingStore>` + `V8Buffer::to_value()`).
  - V8 **Script & ESM Module Code Cache** (`compile_code_cache` / `compile_module_code_cache` + `load_esm_with_cache`) and V8 **Heap Snapshots** for millisecond cold starts.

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

For multi-package `moon.work` workspaces, `fetch_v8.mbtx --consumer` automatically walks up to the enclosing `moon.work` and detects either a local `mbt-v8` member or workspace-root `.mooncakes/unmbt/v8`. You can run it either from the workspace root with `--target-pkg` or directly inside a nested package directory:

```bash
# From workspace root:
moonx .mooncakes/unmbt/v8/scripts/fetch_v8.mbtx --consumer --target-pkg packages/my-app/moon.pkg

# Or from inside packages/my-app/ (auto-detects workspace-root .mooncakes/unmbt/v8 and patches ./moon.pkg):
moonx ../../.mooncakes/unmbt/v8/scripts/fetch_v8.mbtx --consumer
```

Pass `--print-link-json` to inspect the resolved `cc`, `stub-cc`, `stub-cc-flags`, and `cc-link-flags` for custom build scripts.

> **Important Notes for Downstream Libraries & Multi-Package Workspaces**:
> - **Do not commit machine-local paths patched by `--consumer`**: `--consumer` writes platform-specific `cc` and canonical absolute library paths into your target `moon.pkg`. Run `--consumer` dynamically in CI / local setup and keep shared library `moon.pkg` files free of machine-local paths before committing.
> - **Transitive CLI dependency**: `unmbt/v8` bundles its standalone `cmd/main` CLI, so `moon.mod` depends on `unmbt/cac@0.1.2`.
> - **`load_esm(..., persist_modules=true)` & Top-Level `await`**: To prevent cache poisoning, only module graphs that settle synchronously without error are published into the Context's unified static+dynamic module cache; entry modules with pending top-level `await` are not auto-cached.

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

### 5. Embedded Runtime / SSR: ESM Namespace, `V8Value::call`, `Promise` Pump & Module Code Cache

```moonbit
// Precompile an ESM module code cache once (e.g. during server startup)
let entry_src = b"export default { async fetch(req) { return 'ok:' + req.url; } };"
let mod_cache = isolate.compile_module_code_cache("entry.mjs", entry_src)

// Load into a worker Context with unified static+dynamic module caching
let (eval_p, ns) = ctx.load_esm_with_cache(
  "entry.mjs",
  entry_src,
  entry_code_cache=mod_cache,
  (_ref, spec) => { raise @v8.V8Error::ModuleError(message="missing \{spec}", stack="", line=-1, column=-1) },
  timeout_ms=500,
)
ctx.perform_microtask_checkpoint(timeout_ms=500)
let def_obj = ns.get_property(ctx, "default")
let fetch_fn = def_obj.get_property(ctx, "fetch")

// Pass structured objects / private host callbacks without touching globalThis
let req = ctx.new_object()
req.set_property(ctx, "url", ctx.new_string("/home"))
let resp_p = fetch_fn.call(ctx, def_obj, [req], timeout_ms=500)
ctx.perform_microtask_checkpoint(timeout_ms=500)
if resp_p.promise_state(ctx) is Fulfilled {
  let out = resp_p.promise_result(ctx)
  println(out.to_string(ctx)) // ok:/home
  out.dispose()
}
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
| **Binary Size & Setup** | Prebuilt static lib (~29–62 MB), 1-step `moonx ...fetch_v8.mbtx --consumer` (or `--configure` for repo dev) | Tiny footprint (<1 MB), works immediately after `moon add` | Large (Rust/V8 bridge download or Cargo build via `setup-consumer.mjs` / `just bootstrap`) |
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
