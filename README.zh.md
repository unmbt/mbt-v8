# mbt-v8

[English](./README.md) | 简体中文

面向 MoonBit Native 后端的高性能 V8 引擎绑定——采用**薄 C++ Shim + 预编译 `libv8_monolith` 静态库**方案，**完全不依赖 Rust 工具链**。

## 核心特性

- **直连薄 C++20 Shim 架构**：`MoonBit -> C FFI -> 薄 C++20 Shim -> V8 15.9.128.73`。省去中间 Rust 桥接层，所有 V8 栈上 RAII 对象（`HandleScope`、`TryCatch`、`Context::Scope`、`Locker`）均严格收敛在 C++ 侧，零 Rust、零 Node.js 工具链依赖。
- **免本地编译 V8**：按当前系统与架构自动拉取仓库内置纯 MoonBit [`v8-builder/`](./v8-builder/README.md) 可复现产出的预编译 `libv8_monolith` 静态库与头文件，无需安装 `depot_tools`、`gn` 或 `ninja`。
- **完整 V8 15.9 JIT + 现代 Web 标准**：开箱启用 Ignition + Sparkplug + Maglev + TurboFan 完整编译管线、**内嵌 ICU `Intl`**（无需外部 `icudtl.dat`）、**`Temporal`**、**`WebAssembly`** 与 ES2025/2026 特性；全量 TC39 Test262 通过率达 **97.19%**（`52,591 / 54,111`，与 V8 官方 `d8` 的 `97.65%` 仅差 `0.46%`）。
- **双 GC 安全生命周期与沙箱加固**：原子引用计数 `MbtIsolate` + Slot ID 宿主回调分发，支持单次求值 `timeout_ms` 看门狗强杀、`max_heap_mb` 堆与 `ArrayBuffer` 内存上限，通过三平台 ASan 与 Linux LSan（0 泄漏）门禁。
- **原生集成 TypeScript、ESM、字节码与零拷贝互操作**：
  - 集成纯 MoonBit [`ts-strip`](https://github.com/unmbt/ts-strip)，支持直接执行 `.ts` 且报错行号精确 1:1 对齐。
  - 完整 ES 模块支持：静态 `import`/`export`、**动态 `import()`**、`import.meta.url`、Top-Level `await`、`Context::load_esm()` / `load_esm_with_cache()`（返回模块命名空间并打通静态/动态单例模块缓存）与 `moonbitlang/core/async` 异步事件循环。
  - **嵌入式服务端 / SSR 运行时原语**：直接构造与操作 JS 对象/数组/二进制/函数（`new_object`、`new_array`、`new_int32`、`new_uint8_array`、`new_value_fn`、`get_property`/`set_property`/`delete_property`、`get_index`/`set_index`、保留 `this` 与 `timeout_ms` 看门狗的 `V8Value::call`）、自定义微任务泵 `Promise` 检查与解包（`PromiseState`、`promise_state`、`promise_result`、`promise_reason`）以及显式低内存回收提示（`Isolate::low_memory_notification`）。
  - 支持跨 Realm（`Context::new_realm()` / `Context::global_object()`）、安全 `Context::detach_array_buffer()`、UTF-16 零转码快路径与零拷贝 `V8Buffer`（`std::shared_ptr<v8::BackingStore>` + `V8Buffer::to_value()`）。
  - 支持 V8 **脚本与 ESM 模块级 Code Cache**（`compile_code_cache` / `compile_module_code_cache` + `load_esm_with_cache`）与 V8 **Heap Snapshot** 堆快照毫秒级冷启动。

## 平台支持

仅支持 **MoonBit `native` 后端**（V8 `15.9.128.73`，对齐 Chrome 159 Stable）。

| 平台 | 架构 | 预编译 `libv8_monolith` | 状态 |
| :--- | :--- | :--- | :--- |
| macOS | `arm64` (Apple Silicon) | 提供（`~29 MB`） | CI 与 ASan 已验证 |
| Linux | `x86_64` (glibc) | 提供（`~35 MB`） | CI 与 ASan/LSan 已验证 |
| Windows | `x86_64` (MSVC) | 提供（`~62 MB`） | CI 与 ASan 已验证 |

> **macOS 分发提示**：本地开发期未签名的二进制默认可直接运行 V8 JIT；若发布时启用了 Hardened Runtime 代码签名，请在 entitlements 中加入 `com.apple.security.cs.allow-jit`。

## 安装

### 下游消费项目接入（推荐）

在你的 MoonBit Native 项目中添加 `unmbt/v8`（或在 `moon.work` 中作为本地成员引入），然后执行一步 `--consumer` 配置：自动拉取当前平台匹配的 `libv8_monolith`，并将规范化链接路径写入 `unmbt/v8/moon.pkg` 与消费包 `moon.pkg`：

```bash
moon add unmbt/v8
moonx .mooncakes/unmbt/v8/scripts/fetch_v8.mbtx --consumer
moon test --target native
```

对于多包 `moon.work` 工作区，`fetch_v8.mbtx --consumer` 会自动向上查找所在 `moon.work`，优先定位本地 `mbt-v8` 成员，其次自动定位工作区根 `.mooncakes/unmbt/v8`。既可在工作区根目录配合 `--target-pkg` 执行，也可直接在嵌套子包目录免 `--pkg-dir` 执行：

```bash
# 在工作区根目录执行：
moonx .mooncakes/unmbt/v8/scripts/fetch_v8.mbtx --consumer --target-pkg packages/my-app/moon.pkg

# 或直接在 packages/my-app/ 目录执行（自动探测工作区根 .mooncakes/unmbt/v8 并更新 ./moon.pkg）：
moonx ../../.mooncakes/unmbt/v8/scripts/fetch_v8.mbtx --consumer
```

可附加 `--print-link-json` 在标准输出仅打印纯 JSON 格式的 `cc`、`stub-cc`、`stub-cc-flags` 与 `cc-link-flags` 供自定义构建脚本消费。

> **下游库与多包工作区接入注意事项**：
> - **切勿将 `--consumer` 写入的本机绝对路径提交到 Git**：`--consumer` 会把当前 OS 的 `cc` 与本机规范化绝对路径写入目标 `moon.pkg`；在 CI 或本机环境按平台动态运行 `--consumer`，提交共享库源码前请保持仓库内 `moon.pkg` 干净。
> - **传递依赖提示**：因 `unmbt/v8` 内置独立 CLI（`cmd/main`），`moon.mod` 依赖 `unmbt/cac@0.1.2`。
> - **`load_esm(..., persist_modules=true)` 与顶层 `await`**：为防止未决/失败模块污染持久缓存，仅当模块图同步 settled 且无报错时才会发布到 Context 的统一静/动态模块缓存；含未决顶层 `await` 的入口模块不会自动写入持久缓存。

### 独立开发 `mbt-v8` 仓库

拉取匹配当前平台的预编译 V8 静态库并自动对齐工作区 `moon.pkg`（纯 MoonBit `.mbtx`，零 Node.js 依赖）：

```bash
moonx scripts/fetch_v8.mbtx --configure
```

> **代理与镜像支持**：内置代理优先级 `MBT_V8_PROXY` > `HTTPS_PROXY`/`ALL_PROXY`/`HTTP_PROXY` > Windows/macOS 系统代理自动探测（可设 `MBT_V8_NO_SYSTEM_PROXY=1` 关闭）；另支持 `MBT_V8_MIRROR`（GitHub Release 镜像前缀）、`MBT_V8_URL` 与 `MBT_V8_LOCAL_ARCHIVE`（离线包），所有途径均强制执行纯 MoonBit SHA-256 校验。可用 `--dry-run` 预检解析到的代理与地址。

在项目 `moon.mod` 中指定默认编译目标为 `native`：

```moonbit
preferred_target = "native"
```

## 快速上手

### 1. 执行 JavaScript 与 TypeScript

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
    e => println("V8 错误: \{e}")
  }
}
```

### 2. 在 JavaScript 中调用 MoonBit 宿主函数

```moonbit
ctx.register_fn("greet_from_mbt", fn(args) {
  let name = if args.length() > 0 { args[0] } else { "world" }
  "Hello from MoonBit, \{name}!"
})

let out = ctx.eval_js("greet_from_mbt('V8')")
println(out) // Hello from MoonBit, V8!
```

### 3. 编译与运行 V8 字节码（Code Cache）

```moonbit
let source = b"function fib(n) { return n <= 1 ? n : fib(n - 1) + fib(n - 2); } fib(20)"

// 启用 kEagerCompile 编译字节码缓存
let cache = isolate.compile_code_cache(source, eager=true)

// 直接加载字节码执行
let result = ctx.eval_with_code_cache(source, cache, filename="fib.js")
println(result) // 6765
```

> **注意**：V8 的 Code Cache 与 Heap Snapshot 严格绑定 V8 版本号、CPU 架构与编译选项，适用于冷启动加速和同架构分发缓存，不可跨平台或跨 V8 版本通用。

### 4. 使用堆快照（Heap Snapshot）加速冷启动

```moonbit
let snapshot = @v8.create_snapshot(b"globalThis.APP_VERSION = '1.0.0';")
let fast_isolate = @v8.Isolate::new(snapshot=snapshot)
let fast_ctx = @v8.Context::new(fast_isolate)
println(fast_ctx.eval_js("APP_VERSION")) // 1.0.0
fast_isolate.dispose()
```

### 5. 嵌入式服务端 / SSR：ESM 命名空间、`V8Value::call`、`Promise` 泵与模块 Code Cache

```moonbit
// 服务启动期预编译一次 ESM 模块 Code Cache
let entry_src = b"export default { async fetch(req) { return 'ok:' + req.url; } };"
let mod_cache = isolate.compile_module_code_cache("entry.mjs", entry_src)

// 在 Worker Context 中加载并共享统一静/动态模块缓存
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

// 直接传递结构化对象或私有宿主函数（不污染 globalThis）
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

## 架构总览

```text
MoonBit 安全高层 API（Isolate / Context / V8Error / ts_strip）
        │
        ▼  extern "C" FFI（#borrow 与外部对象 Finalizer）
薄 C++ Shim 层（csrc/v8_shim.cc）
  ├── 完整收敛 V8 栈上 RAII 作用域（HandleScope / TryCatch / Locker）
  ├── 引用计数 MbtIsolate 保障 v8::Global 与 Isolate 的安全释放顺序
  └── 基于 Slot ID 的宿主函数回调分发器
        │
        ▼  静态链接
预编译 libv8_monolith（完整 JIT + Code Cache + Snapshot）
```

## 原生 CLI、Test262 与内存安全测试

```bash
# 类型检查与全工作区测试（unmbt/v8 + README.mbt.md + unmbt/v8_test262）
moon check --deny-warn --target native
moon test --target native

# 构建独立原生 CLI（mbt-v8）并执行 JS / TypeScript / ESM
moon build --release --target native cmd/main
moon run --release cmd/main -- --ts -e "const add = (a: number, b: number): number => a + b; add(20, 22)"

# 运行 TC39 Test262 规范一致性套件（详见 test262/README.md）
moon build --release --target native test262/cmd/main
moon run --release test262/cmd/main -- language/expressions/addition built-ins/JSON built-ins/Set

# 运行跨平台 AddressSanitizer 内存安全门禁（Linux LSan / macOS Clang / Windows MSVC）
moonx scripts/run_asan.mbtx
```

## 与其他 MoonBit JS 引擎绑定对比

目前 MoonBit Native 生态中有三个活跃的 JS 引擎绑定项目，各自定位与架构取舍不同：**`unmbt/v8`（`mbt-v8`）**、[`justjavac/moonbit-quickjs`](https://github.com/justjavac/moonbit-quickjs) 与 [`mizchi/v8.mbt`](https://github.com/mizchi/v8-mbt)（`mizchi/v8-mbt` 重定向至 `mizchi/v8.mbt`）。

| 对比维度 | `unmbt/v8`（`mbt-v8`） | `justjavac/moonbit-quickjs` | `mizchi/v8.mbt` |
| :--- | :--- | :--- | :--- |
| **底层引擎** | **V8 `15.9.128.73`**（完整 JIT：Ignition / Sparkplug / Maglev / TurboFan） | **QuickJS**（纯解释器，无 JIT） | **V8**（经由 `rusty_v8`，完整 JIT） |
| **桥接架构与工具链** | 薄 C++20 Shim + 预编译 `libv8_monolith`（**零 Rust、零 Node.js 依赖**） | 直接内嵌 QuickJS C 源码经 `native-stub` 编译（**零外部下载**） | MoonBit -> C FFI -> Rust C ABI 桥接层 -> `rusty_v8`（源码/本地构建需 Rust 工具链，消费端用 Node `.mjs` 脚本配置） |
| **体积与接入成本** | 预编译静态库（~29–62 MB），一条 `moonx ...fetch_v8.mbtx --consumer`（本仓开发 `--configure`）完成接入 | 极致轻量（<1 MB），`moon add` 后直接编译，无需额外拉取产物 | 产物较大，需下载桥接库或通过 `setup-consumer.mjs` / `just bootstrap` 构建 |
| **语言与 Web 标准** | ES2025/2026 + **内嵌 ICU `Intl`**（无外部 `icudtl.dat`）+ **`Temporal`** + **`WebAssembly`** + 静态/动态 `import()` + `import.meta.url` + 跨 Realm（`new_realm`） | 核心 ES2023/2024 + ESM 加载器（不含内嵌 ICU `Intl`、`Temporal`、`WebAssembly`；Windows 下关闭 Atomics） | 现代 V8 ES 标准 + `eval_module_*` + 预加载动态 `import()` |
| **TC39 Test262 验证** | 全量实测 **97.19%**（`52,591 / 54,111`，V8 官方 `d8` 为 `97.65%`） | 内置 Test262 Runner（QuickJS 规范覆盖） | 无内置 Test262 一致性套件 |
| **TypeScript 支持** | **内置**纯 MoonBit `unmbt/ts-strip`（`eval_ts`、`.ts` ESM、报错行号 1:1 对齐） | 未内置 | 未内置 |
| **字节码 / 快照 / 零拷贝** | **V8 Code Cache**（`kEagerCompile` 脱源码）+ **Heap Snapshot** + UTF-16 零转码快路径 + 零拷贝 `V8Buffer`（`BackingStore`） | QuickJS 字节码 + `ArrayBuffer` detach + JSON 宿主回调 | `SnapshotBuilder` / `RuntimeImage` + Deno 风格异步 Ops |
| **异步与运行时层** | 精简核心 `moonbitlang/core/async` Promise / TLA / `setTimeout` / `setInterval` 桥接 | 同步执行 + 中断标记（由宿主自建事件循环） | 内置 Deno-core 风格异步 Ops 队列、资源表、最小 `Deno` / `Node`（`process`/`Buffer`）兼容层与 `oden` CLI |
| **沙箱与内存安全** | 单次 `timeout_ms` 看门狗、`max_heap_mb`（JS 堆 + `ArrayBuffer::Allocator`）、三平台 ASan + Linux LSan 零泄漏验证 | 中断标记 + `new_context_with_intrinsics` 内置对象白名单 + `scope()` 显式作用域 | V8 `Isolate` 生命周期 + Rust 桥接层所有权管理 |
| **开源协议** | **MIT** | **MIT** | **Apache-2.0** |

### 不同场景应该怎么选？

- **选 `unmbt/v8`（`mbt-v8`）**：需要 **V8 完整 JIT 高性能**、希望 **完全不引入 Rust / Node.js 工具链**、需要开箱即用的 **TypeScript 执行**（行号精确对齐）、完整现代标准（**内嵌 ICU `Intl`、`Temporal`、`WebAssembly`、动态 `import()`、跨 Realm**）、**Code Cache / Heap Snapshot 冷启动加速**、**零拷贝 `V8Buffer`**，或需要对不可信脚本做严格 **`timeout_ms` + `max_heap_mb` 沙箱隔离**，且偏好 **MIT** 协议时。
- **选 `justjavac/moonbit-quickjs`**：更看重 **极小的二进制体积与低内存占用**、希望 **`moon add` 零下载开箱编译**，或需要按需裁剪内建对象白名单（`new_context_with_intrinsics`），而对 JIT 算力、`Intl` / `Temporal` / `WebAssembly` 没有强需求的场景（如轻量 CLI 插件、规则/配置脚本、嵌入式工具）。
- **选 `mizchi/v8.mbt`**：想要现成的 **Deno-core 风格运行时脚手架**（内置异步 Ops 队列、资源表、最小 `Deno`/`Node` 兼容层如 `process`/`Buffer`/`Deno.sleep` 或 `oden` CLI 生态），并且可以接受引入 Rust/`rusty_v8` 桥接层与 **Apache-2.0** 协议时。

## 开源协议

MIT，见 [LICENSE](LICENSE)。第三方组件（V8、`unmbt/ts-strip`、`moonbitlang/core` 等）沿用各自许可，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
