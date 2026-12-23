# 项目定位、硬边界与需求规格矩阵

## 1. 项目定位与硬边界

- **核心定位**：`mbt-v8`（模块名 `unmbt/v8`）是面向 **MoonBit Native 后端**的高性能 V8 JavaScript 引擎绑定，采用**薄 C++ Shim `v8_shim.cc` + 预编译 `libv8_monolith` 静态库**，不依赖 Rust/Cargo 工具链，也不要求在本地源码构建 V8。
- **核心架构约束**：
  1. **粗粒度 C ABI**：所有 V8 栈上 RAII 对象（`v8::Locker`、`v8::Isolate::Scope`、`v8::HandleScope`、`v8::Context::Scope`、`v8::TryCatch`）**严禁跨越 FFI 边界**，全部收敛在 `v8_shim.cc` 单次调用内部。
  2. **双 GC 严格隔离**：MoonBit 侧只持有不透明外部对象句柄（`moonbit_make_external_object`）；V8 侧通过整数 `(isolate_id, slot_id)` 回调 MoonBit `FuncRef` Trampoline，绝不直接向 V8 GC 暴露 MoonBit 对象指针。
  3. **现代 MoonBit 清单**：使用现代 `moon.mod` + `moon.pkg` 配置 `preferred_target = "native"`、`supported_targets = "native"`、`native-stub`、`stub-cc`、`stub-cc-flags` 与 `cc-link-flags`。
- **显式 Non-Goals（编码 Agent 严禁越界实现）**：
  1. **不支持 `js` / `wasm` / `wasm-gc` 后端**：本包为纯 `native` 引擎绑定。
  2. **不引入 Rust / `rusty_v8` 桥接层**：坚持 C++20 薄 Shim 直连 `libv8_monolith`。
  3. **不在构建期本地从源码编译 V8**：依赖预编译 `libv8_monolith` 拉取脚本与 CI Release 产物。
  4. **不提供 Node.js 兼容层（如 `fs` / `http` / `process`）**：`mbt-v8` 聚焦纯净、安全、高性能的 V8 引擎绑定与宿主扩展原语，具体运行时 API 由上层应用通过 `register_fn` / ESM 加载器按需注入。
  5. **不做跨平台/跨版本字节码兼容承诺**：V8 Code Cache 与 Heap Snapshot 严格绑定 V8 版本、CPU 架构与编译选项，文档与 API 注释必须明示。

## 2. 功能与非功能需求规格矩阵

> **状态追踪**：每完成一个 Phase 并通过门禁后，编码 Agent 必须将对应 `REQ-V8-*` 更新为 `Implemented` 并填入测试文件与门禁证据（Phase 2 起必须包含 ASan 证据）。

| 需求编号 | 所属阶段 | 规格描述 | 验收标准（Acceptance Criteria） | 状态 | 验证证据 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **REQ-V8-BUILD-01** | Phase 0 | **预编译 `libv8_monolith` 拉取与校验**：提供 `scripts/fetch_v8.mjs`（按 OS/Arch 拉取、校验 SHA-256、解压至 `third_party/v8/`）与 `scripts/build_v8_ci.yml`（三平台 CI 构建模板，固定 `use_custom_libcxx = false` 与 `v8_monolithic = true`）。 | 本机执行 `node scripts/fetch_v8.mjs` 幂等成功，SHA-256 校验篡改能立即报错失败；`build_meta.json` 与编译宏一致。 | Accepted | — |
| **REQ-V8-BUILD-02** | Phase 0 | **现代 `moon.pkg` 链接与最小 `v8_version()` 通路**：配置 `moon.mod` + `src/moon.pkg`（对齐 `cc` / `stub-cc` 与指针压缩/沙箱宏），编写最小 `v8_shim.h` / `v8_shim.cc` 暴露 `v8_version()`。 | `moon run --target native`（或 `moon test --target native`）成功打印当前 V8 版本号，无链接警告/符号缺失/崩溃。 | Accepted | — |
| **REQ-V8-CORE-01** | Phase 1 | **全局 `Platform` 单例与 `Isolate` / `Context` 生命周期**：`init_v8()` 通过 `std::call_once` 幂等初始化默认多线程 `v8::Platform`（启用完整 JIT）；支持 `Isolate::new()`、`Isolate::dispose()`（幂等）、`Context::new(isolate)` 与多 `Isolate` 串行/交替创建销毁。 | 重复调用 `init_v8()` 无副作用；顺序与交替创建/销毁多个 `Isolate` 与 `Context` 全部通过；已 `dispose` 的 `Isolate` 再执行 `eval` 返回 `V8Error::IsolateDisposed` 而非崩溃。 | Accepted | — |
| **REQ-V8-CORE-02** | Phase 1 | **基础 `eval_js` 与 `TryCatch` 异常映射**：实现 `Context::eval_js(code, filename?=...)`，以 UTF-8 `Bytes` + `#borrow` 传参，将 V8 语法错误与运行时异常（含 `message`、`stack`、`line`、`column`）精确映射为 MoonBit `raise V8Error`。 | 基础算术/对象/JSON/闭包求值通过；故意语法错误与多行脚本内 `throw new Error("boom")` 精准校验 `line`、`column` 与堆栈文本。 | Accepted | — |
| **REQ-V8-MEM-01** | Phase 2 | **`V8Value` 句柄封装与 `MbtIsolate` 原子引用计数**：实现不透明 `V8Value`（持有 `v8::Global<v8::Value>`）与基础类型/JSON/Bytes 编解码；每个 `Context`/`V8Value` 增减 `MbtIsolate::ref_count`，仅在 `ref_count == 0` 时调用 `isolate->Dispose()`；全部外部对象绑定 C Finalizer 并支持显式 `.dispose()`。 | 故意在 `Isolate` 离开作用域或手动 `.dispose()` 后再释放 `Context` / `V8Value`（乱序销毁），零 UAF、零 Double-Free。 | Accepted | — |
| **REQ-V8-HOST-01** | Phase 2 | **MoonBit 宿主函数回调（Slot Table + `FuncRef` Trampoline）**：实现 `Context::register_fn(name, handler)`，通过 `(isolate_id, slot_id)` 与闭函数 `FuncRef` 分发至 MoonBit 闭包；支持 JS→MoonBit→JS 重入调用、MoonBit 异常转译为 JS `Error` 抛出、以及 `Isolate` 销毁时自动释放槽位表。 | 覆盖正常传参返回、空参/多参、重入 `ctx.eval_js`、MoonBit 抛错被 JS `try/catch` 捕获以及嵌套抛回 MoonBit 全部单测。 | Accepted | — |
| **REQ-V8-MEM-02** | Phase 2 | **ASan 10,000 次高强度内存压测门禁**：在 `MOONBIT_ALLOCATOR=system` + AddressSanitizer（`detect_leaks=1`）下执行 `tests/memory_stress_test.mbt`（10,000 次 `eval` + 宿主回调 + 故意乱序释放 `Isolate`/`Context`/`V8Value`）。 | ASan / LSan 报告 **0 UAF、0 Heap-Buffer-Overflow、0 内存泄漏**；未通过禁止进入 Phase 3。 | Accepted | — |
| **REQ-V8-CACHE-01** | Phase 3 | **V8 Code Cache 字节码编译与脱源码执行**：实现 `Isolate::compile_code_cache(js_source, eager?=true)`（支持 `kEagerCompile`）与 `Context::eval_with_code_cache(source_or_placeholder, cache, filename?=...)`，支持传等长空白占位符脱源码执行并校验 `rejected` 标志。 | 常规缓存加速与 `eager=true` 传等长空白占位符脱源码执行均返回正确结果；传入损坏或版本不匹配缓存时返回明确 `V8Error`。 | Accepted | — |
| **REQ-V8-CACHE-02** | Phase 3 | **V8 Heap Snapshot 冷启动**：实现 `create_snapshot(bootstrap_js)` 与 `Isolate::new(snapshot?=...)`，正确管理快照缓冲区在 `Isolate` 全生命周期内的存活性。 | 从快照创建的新 `Isolate` 无需重新执行 bootstrap 即可直接访问预置全局对象与函数，且多次创建销毁无 ASan 泄漏。 | Accepted | — |
| **REQ-V8-ESM-01** | Phase 3 | **ESM 模块加载器与 `ts-strip` 原生集成**：实现 V8 `CompileModule` / `InstantiateModule` / `Evaluate` 与宿主模块解析器回调；接入 `unmbt/ts-strip` 提供 `Context::eval_ts` 与 `.ts` ESM `import` 支持。 | 多文件 `.ts` ESM `import` / `export` 链路执行通过；`.ts` 内抛出异常的 V8 堆栈行号与原 `.ts` 文件 1:1 精确对齐；非擦除 TS 语法透传 `StripError` 为清晰 `V8Error`。 | Accepted | — |
| **REQ-V8-PERF-01** | Phase 4 | **UTF-16 直通字符串与 `BackingStore` 零拷贝 `Bytes`**：利用 MoonBit `String` 底层 UTF-16 直通 `v8::String::NewFromTwoByte` 消除 UTF-8↔UTF-16 转码；提供基于 `v8::BackingStore` 的大二进制缓冲区零拷贝/低拷贝通道。 | 含 ASCII、中文、Emoji 代理对（Surrogate Pairs）的 UTF-16 直通往返测试全绿；FFI 吞吐 Benchmark 显著优于 UTF-8 路径且 ASan 零越界。 | Deferred | — |
| **REQ-V8-PERF-02** | Phase 4 | **微任务队列与 `moonbitlang/core/async` 事件循环对接**：暴露 `Isolate::perform_microtask_checkpoint()`，对接 MoonBit `moonbitlang/core/async` 驱动 JS `Promise`、`setTimeout` 与 `async/await`。 | JS `async/await` + `Promise` 链 + 基于 MoonBit 定时器的 `setTimeout` 协作测试全绿，并产出冷启动与 FFI 吞吐 Benchmark 报告。 | Deferred | — |
