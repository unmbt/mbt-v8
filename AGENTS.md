# `unmbt/v8`（`mbt-v8`）智能体工程总纲（AGENTS.md）

> **模块标识**：`unmbt/v8`（MoonBit Native 高性能 V8 引擎绑定——薄 C++20 Shim `v8_shim.cc` + 预编译 `libv8_monolith` 静态库，**零 Rust 工具链依赖**）  
> **支持目标**：仅 **`native` 后端**（`preferred_target = "native"`，`supported_targets = "native"`）  
> **目标编译器与工具链**：MoonBit `v1.0.0-rc1+`（`moon 0.1.20261126+`）+ 系统 C++20 工具链（Clang / GCC / MSVC），现代 `moon.mod` / `moon.pkg` DSL  
> **许可协议**：MIT（第三方依赖许可见 [`THIRD_PARTY_NOTICES.md`](./THIRD_PARTY_NOTICES.md)）  
> **文档用途**：面向 AI 编码智能体的顶层协作入口、C ABI / 双 GC 内存安全红线与阶段门禁。在修改任何代码前，必须先阅读本总纲与 [`docs/README.md`](./docs/README.md)，再按任务加载 `docs/spec/`、`docs/architecture/` 与 `docs/decisions/` 下的专项文档。

## 1. SDD 规格文档导航索引

| 文档路径 | 核心职责 | 必读时机 |
| :--- | :--- | :--- |
| [`docs/README.md`](./docs/README.md) | 文档总览、阅读顺序、平台支持矩阵与工具链基线 | 初次进入仓库或核对环境/平台基线时 |
| [`docs/sdd.md`](./docs/sdd.md) | SDD 规约、`REQ-V8-*` 追踪规则、五条不可变红线与五步交付节奏 | 规划新切片、评审安全边界或回写证据时 |
| [`docs/spec/requirements.md`](./docs/spec/requirements.md) | 项目硬边界、显式 Non-Goals 与全量 `REQ-V8-*` 验收追踪表 | 开工前锁边界、阶段验收后回写证据时 |
| [`docs/architecture/system-overview.md`](./docs/architecture/system-overview.md) | 薄 C++ Shim 分层链路、目录结构、`native-stub` 约束与 `moon.mod`/`moon.pkg` 基线 | Phase 0 搭建链路或调整模块分层时 |
| [`docs/architecture/memory-and-gc-model.md`](./docs/architecture/memory-and-gc-model.md) | `Platform` 单例、`MbtIsolate` 原子引用计数防 UAF、External Object Finalizer 与 Slot Table + `FuncRef` Trampoline | 实现句柄生命周期、宿主回调、重入或排查 UAF/泄漏时 |
| [`docs/architecture/build-and-prebuilt-v8.md`](./docs/architecture/build-and-prebuilt-v8.md) | 预编译 `libv8_monolith` 拉取与 CI 构建、`use_custom_libcxx=false` 与指针压缩宏对齐、三平台链接清单与 ASan 命令 | Phase 0 链接打通、跨平台适配或执行 ASan 压测时 |
| [`docs/spec/c-abi-contract.md`](./docs/spec/c-abi-contract.md) | MoonBit ↔ C ABI 类型映射红线、`V8ErrorOut` 错误帧格式与全量 C ABI 签名 | 修改 `csrc/v8_shim.h`、`csrc/v8_shim.cc` 或 `src/ffi.mbt` 时 |
| [`docs/spec/moonbit-api-contract.md`](./docs/spec/moonbit-api-contract.md) | 高层安全 API 契约（`init_v8`/`Isolate`/`Context`/`V8Value`/`V8Error`/`register_fn`/Code Cache/Snapshot/ESM/`eval_ts`/Async） | 实现或审阅公开 MoonBit API 与 `.mbti` 时 |
| [`docs/spec/roadmap-and-acceptance.md`](./docs/spec/roadmap-and-acceptance.md) | Phase 0 ~ Phase 4 路线图、10,000 次乱序 GC ASan 压测规范与 Benchmark 门禁 | 推进每个 Phase 与签收门禁时 |
| [`docs/decisions/README.md`](./docs/decisions/README.md) | 架构决策记录（ADR-001 ~ ADR-005） | 涉及底层选型、双 GC 模型或边界权衡时 |

## 2. 不可变红线与 FFI / 内存安全规范

| 约束维度 | 强制正确做法 | 严禁出现的致命/非法做法 |
| :--- | :--- | :--- |
| **红线 #1：V8 RAII 永不跨 FFI** | `v8::Locker`、`v8::Isolate::Scope`、`v8::HandleScope`、`v8::Context::Scope`、`v8::TryCatch` 全部收敛在 `v8_shim.cc` 单次调用的 C++ 栈帧内部 | **严禁**向 MoonBit 暴露裸 `v8::Local<T>`；**严禁**省略 `HandleScope` 或 `TryCatch` |
| **红线 #2：双 GC 引用计数守卫** | 每个 `Context`/`V8Value`（持 `v8::Global`）创建时令 `MbtIsolate::ref_count++`，销毁/Finalizer 时**先 `global.Reset()` 再 `ref_count--`**；仅 `ref_count == 0` 才调用 `isolate->Dispose()`；手动 `.dispose()` 与 Finalizer 必须幂等 | **严禁**先 `isolate->Dispose()` 后 `global.Reset()`（必然 UAF）；严禁在 V8 Weak Callback 内直接操作复杂 MoonBit 运行时对象 |
| **红线 #3：宿主回调 Slot + `FuncRef`** | V8 `FunctionTemplate` 仅存整数 `slot_id`，通过 `init_v8()` 注册的顶层闭函数 `FuncRef[(Int, Int, Bytes) -> Bytes]` 转发；MoonBit `FuncRef` 借用 `args_bytes` 并返回 owned `reply_bytes`，C++ 在调用返回后必须依次 `moonbit_decref(args_bytes)` 与 `moonbit_decref(reply_bytes)`；`Isolate` 销毁或 Finalizer 时清空对应 `isolate_id` 槽位表 | **严禁**将 MoonBit 闭包指针塞进 `v8::External` 交由 V8 GC 释放；严禁遗漏 `args_bytes` 或 `reply_bytes` 的 `moonbit_decref` |
| **红线 #4：C ABI 零隐式错位** | 所有导出函数加 `extern "C"` 与 `MOONBIT_FFI_EXPORT`；布尔一律用 `int32_t`（`0`/`1`）；可失败外部对象走状态码 + `#borrow(out)` `Ref[T]`（写新对象前先 `moonbit_decref(*out)`）；UTF-8 传参用 `@utf8.encode` + `#borrow` + `Moonbit_array_length` | **严禁**用 C99 1 字节 `bool` 绑定 MoonBit `Bool`（4 字节 ABI 错位）；**严禁**返回 `NULL` 给 GC 外部对象 `T?`（SIGSEGV）；**严禁**把 `String::to_bytes()`（UTF-16LE）当 UTF-8 `const char*` 传给 C++ |
| **红线 #5：ABI 宏与构建工具链对齐** | 预编译 `libv8_monolith` 统一对齐 `use_custom_libcxx = false` 与指针压缩/沙箱宏（`V8_COMPRESS_POINTERS`/`V8_ENABLE_SANDBOX`）；`moon.pkg` 显式对齐 `cc` 与 `stub-cc`；`native-stub` 文件位于包目录内 | **严禁**用默认 TCC 链接 C++ 静态库；**严禁**漏传与预编译库匹配的指针压缩宏（运行期直接 Segfault）；严禁使用废弃 `moon.pkg.json` 或要求本地源码编译 V8 |
| **红线 #6：Code Cache & Snapshot 边界** | `eval_with_code_cache` 必须检查 `cached_data->rejected`，被拒立刻 `raise V8Error::CodeCacheRejected`；`Isolate::new(snapshot?=...)` 由 `MbtIsolate` 完整拷贝并托管快照缓冲区直至 `Dispose` | **严禁**在脱源码模式下忽略 `rejected` 静默执行空白占位符返回 `undefined`；严禁仅借用临时 `Bytes` 指针给 `CreateParams.snapshot_blob` |

## 3. AI Vibe Coding 协同执行纪律

1. **强制小步闭环**：严格按 **Phase 0 → Phase 4** 串行推进；Phase 0 未跑通 `v8_version()` 前严禁提前编写高层封装；每个 Phase 内按单文件 / 单特性提交并立刻跑 `moon check --target native` + `moon test --target native`。
2. **C ABI 三处同步铁律**：只要改动任一 FFI 签名，必须在同一次编辑中同步更新 `csrc/v8_shim.h`、`csrc/v8_shim.cc`、`src/ffi.mbt` 三处并立刻编译测试。
3. **Phase 2 ASan 硬阻断门禁**：在开启 AddressSanitizer（`MOONBIT_ALLOCATOR=system` + `detect_leaks=1`）并跑通 `tests/memory_stress_test.mbt`（10,000 次 `eval` + 宿主回调 + 故意乱序销毁，**0 UAF、0 内存泄漏**）之前，**严禁**进入 Phase 3 实现 Code Cache、Heap Snapshot 或 ESM。
4. **ADR 不可覆写**：变更已 `Accepted` 的架构决策前，必须在 `docs/decisions/` 新增递增编号的 ADR，严禁修改历史 ADR 结论。
5. **验收门禁与证据回写**：每次提交与阶段收口前必须通过以下门禁，审阅 `pkg.generated.mbti` 变更，并在 [`docs/spec/requirements.md`](./docs/spec/requirements.md) 回写对应 `REQ-V8-*` 状态与验证命令证据：
   ```bash
   moon fmt --check
   moon info
   moon check --deny-warn --target native
   moon test --target native -v
   ```
   Phase 2 起涉及句柄/回调/内存逻辑变更时，同步执行 ASan 压测门禁（详见 [`docs/architecture/build-and-prebuilt-v8.md`](./docs/architecture/build-and-prebuilt-v8.md#5-addresssanitizer-内存安全验证)）：
   ```bash
   MOON_CC=/tmp/asan-cxx \
   MOONBIT_ALLOCATOR=system \
   ASAN_OPTIONS="detect_leaks=1:fast_unwind_on_malloc=0" \
   moon test --target native --release -v --target-dir _build-asan tests/memory_stress_test.mbt
   ```
