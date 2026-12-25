# mbt-v8

[English](./README.md) | 简体中文

面向 MoonBit Native 后端的高性能 V8 引擎绑定——采用**薄 C++ Shim + 预编译 `libv8_monolith` 静态库**方案，**完全不依赖 Rust 工具链**。

## 核心特性

- **直连薄 C++ Shim 架构**：`MoonBit -> C FFI -> 薄 C++ Shim -> V8`。省去中间 Rust 桥接层，所有 V8 栈上 RAII 对象（`HandleScope`、`TryCatch`、`Context::Scope`）均严格收敛在 C++ 侧，减少跨 FFI 次数。
- **免本地编译 V8**：按当前系统与架构自动拉取预编译 `libv8_monolith` 静态库与头文件，无需安装 `depot_tools`、`gn` 或 `ninja`。
- **完整 V8 JIT 开箱即用**：默认初始化 V8 多线程 Platform，自动启用 Ignition + Sparkplug + Maglev + TurboFan 完整编译管线。
- **双 GC 安全生命周期**：通过带引用计数的 `MbtIsolate` 包装与 Slot ID 宿主回调分发机制，彻底避免 MoonBit 与 V8 回收顺序不一致导致的 UAF 与内存泄漏。
- **原生集成 TypeScript 与字节码能力**：
  - 集成纯 MoonBit [`ts_strip`](https://github.com/unmbt/ts_strip)，支持直接执行 `.ts` 且报错行号精确对齐。
  - 支持 V8 **Code Cache** 字节码编译与加载（支持 `kEagerCompile` 脱源码运行）。
  - 支持 V8 **Heap Snapshot** 堆快照，实现毫秒级冷启动。

## 平台支持

仅支持 **MoonBit `native` 后端**。

| 平台 | 架构 | 预编译 `libv8_monolith` | 状态 |
| :--- | :--- | :--- | :--- |
| macOS | `arm64` (Apple Silicon) | 提供 | 已支持 |
| Linux | `x86_64` (glibc) | 提供 | 已支持 |
| Windows | `x86_64` (MSVC) | 提供 | 已支持（Phase 0 已验证） |

> **macOS 分发提示**：本地开发期未签名的二进制默认可直接运行 V8 JIT；若发布时启用了 Hardened Runtime 代码签名，请在 entitlements 中加入 `com.apple.security.cs.allow-jit`。

## 安装

```bash
moon add unmbt/v8
```

拉取匹配当前平台的预编译 V8 静态库并自动对齐 `moon.pkg`（纯 MoonBit `.mbtx`，零 Node.js 依赖）：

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

## 开源协议

MIT，见 [LICENSE](LICENSE)。第三方组件（V8、`unmbt/ts-strip`、`moonbitlang/core` 等）沿用各自许可，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
