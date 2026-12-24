# SDD 规约与 AI Vibe Coding 协同守则

## 1. 目标

`mbt-v8` 涉及 **MoonBit GC/RC 运行时**与 **V8 C++ GC 引擎**双运行时交界，任何生命周期疏漏、ABI 签名错位或编译宏失配都可能直接导致 Segfault、Use-After-Free（UAF）或静默内存泄漏。因此本项目采用**强约束 SDD + AI Vibe Coding** 模式：每一条 C ABI 边界、双 GC 生命周期不变量与阶段验收门禁都必须在编码前冻结，并以 **AddressSanitizer（ASan）零错误** 作为硬性通关条件。

每个实现切片必须回答四个问题：

1. **跨 FFI 边界是什么？**（参数所有权是 `#borrow` 还是 `#owned`？`Bool` 是否转为 `int32_t`？异常是否通过 `V8ErrorOut` 收口？）
2. **双 GC 生命周期如何保证零 UAF？**（是否创建/持有了 `v8::Global`？是否正确增减 `MbtIsolate::ref_count`？手动 `.dispose()` 与 GC Finalizer 重复触发是否幂等？）
3. **V8 栈上 RAII 作用域是否全部收敛在 C++ 内部？**（是否具备完整的 `Locker` / `Isolate::Scope` / `HandleScope` / `Context::Scope` / `TryCatch`？）
4. **用哪个测试 + 哪条门禁命令（含 ASan）证明它成立？**

## 2. 需求追踪链路

```text
REQ-V8-* ──▶ spec/ (C ABI + MoonBit API) ──▶ v8_shim.h / v8_shim.cc / ffi.mbt 三处同步 ──▶ *_test.mbt + ASan 压测
```

需求编号分类：

- `REQ-V8-BUILD-*`：预编译 `libv8_monolith` 拉取脚本、CI 构建产物、ABI 宏与 C++ 标准库对齐、`moon.pkg` 现代配置。
- `REQ-V8-CORE-*`：`Platform` 单例、`Isolate` / `Context` 生命周期、`eval_js`、`TryCatch` 到 `V8Error` 精准映射（含行号/列号/堆栈）。
- `REQ-V8-MEM-*`：双 GC 内存安全（`MbtIsolate` 原子引用计数、`V8Value` External Object Finalizer、幂等 `dispose`、10,000 次乱序 GC ASan 压测）。
- `REQ-V8-HOST-*`：MoonBit 宿主函数注册（Slot Table + `FuncRef` Trampoline、重入调用、异常反向抛入 JS、销毁时槽位回收）。
- `REQ-V8-CACHE-*`：V8 Code Cache 字节码编译与执行（含 `kEagerCompile` 脱源码运行）及 V8 Heap Snapshot 冷启动。
- `REQ-V8-ESM-*`：V8 ESM 模块加载器（`CompileModule` / `InstantiateModule` / 模块解析回调）与可选接入 `unmbt/ts-strip` 支持 `eval_ts` / `.ts` ESM 导入。
- `REQ-V8-PERF-*`：UTF-16 直通字符串（`v8::String::NewFromTwoByte`）、`v8::BackingStore` 零拷贝 `Bytes`、微任务队列（`PerformMicrotaskCheckpoint`）与 `moonbitlang/core/async` 事件循环对接。

## 3. 五条不可变红线（Core Invariants）

编码 Agent 在任何 Phase 都**绝不可**突破以下红线：

1. **V8 栈上 RAII 永不跨 FFI**：`v8::Locker`、`v8::Isolate::Scope`、`v8::HandleScope`、`v8::Context::Scope`、`v8::TryCatch` 必须全部封装在 `v8_shim.cc` 的单次 C ABI 调用栈帧内部。**严禁**向 MoonBit 暴露裸 `v8::Local<T>`。
2. **双 GC 严格隔离与引用计数守卫**：
   - MoonBit 侧仅持有不透明外部对象句柄（`moonbit_make_external_object` 封装）；
   - 每个存活的 `Context` 与 `V8Value`（内部持有 `v8::Global`）必须持有 `MbtIsolate` 的强引用计数；只有 `ref_count == 0` 时才调用 `isolate->Dispose()`；
   - **严禁**在 V8 GC 弱回调（Weak Callback）中直接回调复杂的 MoonBit 运行时逻辑引发不可控重入，只允许通过安全槽位机制解耦。
3. **C ABI 零隐式错位**：
   - C ABI 函数签名不得使用 1 字节 C99 `bool` 对应 MoonBit `Bool`（必须统一用 `int32_t`）；
   - GC 托管外部对象绝不以返回 `NULL` 映射 `T?`（会导致 SIGSEGV），必须走状态码 + `#borrow` `Ref[T]` 或结构化 `V8ErrorOut`；
   - 绝不把 MoonBit `String::to_bytes()`（UTF-16LE）当 UTF-8 `const char*` 传给 C++。
4. **三处同步铁律**：凡涉及 C ABI 增删改，必须在同一次变更中同步更新 `v8_shim.h`、`v8_shim.cc` 与 `src/ffi.mbt` 三处签名并立即编译测试。
5. **ASan 强门禁（Phase 2 → Phase 3 不可绕过）**：未通过 AddressSanitizer（`detect_leaks=1`）下的 10,000 次 `eval` + 宿主回调 + 故意乱序 GC 回收压测（零 UAF、零泄漏）之前，**严禁**进入 Phase 3 实现 Code Cache、Snapshot 或 ESM。

## 4. 五步交付节奏

1. **确认阶段边界与需求**：在 [requirements.md](spec/requirements.md) 与 [roadmap-and-acceptance.md](spec/roadmap-and-acceptance.md) 锁定当前切片对应的 `REQ-V8-*`。
2. **先定 ABI 与 API 契约**：同步校验 [c-abi-contract.md](spec/c-abi-contract.md) 与 [moonbit-api-contract.md](spec/moonbit-api-contract.md)；若调整架构假设，先新增 ADR。
3. **小步实现与三处同步**：按单能力切片同步修改 `v8_shim.h` / `v8_shim.cc` / `src/ffi.mbt` 与高层安全封装 `.mbt`。
4. **立即编译与门禁验证**：
   ```bash
   moon fmt --check
   moon check --deny-warn --target native
   moon test --target native -v
   ```
   进入 Phase 2 后，每次涉及句柄/回调/内存逻辑变更必须补跑 ASan 压测命令（见 [build-and-prebuilt-v8.md](architecture/build-and-prebuilt-v8.md#5-addresssanitizer-内存安全验证)）。
5. **回写证据与审阅 `.mbti`**：审阅 `moon info` 生成的 `pkg.generated.mbti`，并在 [requirements.md](spec/requirements.md) 将对应需求置为 `Implemented` 并记录验证命令与结果。

## 5. AI Vibe Coding 协同守则（同步至 `AGENTS.md`）

1. **强制小步闭环**：每个 Phase 内按单文件 / 单特性拆分提交，每完成一个小特性必须先跑 `moon check --target native` + `moon test --target native`，**严禁**一次性生成跨越多个阶段的未测试代码。
2. **严禁破坏 FFI 红线**：禁止暴露裸 `v8::Local`、禁止省略 `HandleScope`/`TryCatch`、禁止忽略 `#borrow`/`#owned` 标注、禁止未过 ASan 跳过 Phase 2。
3. **三处同步即编即测**：改动 C ABI 必须同时更新 `v8_shim.h`、`v8_shim.cc`、`src/ffi.mbt` 并立刻执行 `moon test --target native`。
4. **先攻克 Phase 0 链路**：在 `v8_version()` 跑通并验证 C++ 标准库与指针压缩宏 100% 匹配之前，禁止提前堆砌高层业务代码。
5. **禁止本地从源码编译 V8**：依赖预编译 `libv8_monolith` 拉取脚本（`moonx scripts/fetch_v8.mbtx`），不得要求开发者或 CI 在本地临时执行 `depot_tools` / `gn` / `ninja` 全量构建 V8。
