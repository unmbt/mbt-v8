# ADR-007：不可信脚本沙箱防护、生命周期人体工学、完整异步模型与模块化 C++ Shim

- **状态**：Accepted
- **日期**：2026-12-25
- **关联文档**：[`docs/reviews/phase4-adversarial-audit.md`](../reviews/phase4-adversarial-audit.md)、[`docs/spec/c-abi-contract.md`](../spec/c-abi-contract.md)、[`docs/spec/moonbit-api-contract.md`](../spec/moonbit-api-contract.md)

## 背景

在 Phase 4 对抗审核（[`phase4-adversarial-audit.md`](../reviews/phase4-adversarial-audit.md)）中，团队在全部 7 项高/中危内存安全漏洞（V1–V7）修复后，梳理出以下面向生产环境与不可信脚本场景的关键能力缺口（U1–U9）：

1. **不可信脚本防护缺失（U1/U2）**：死循环 `while(true){}` 会永久阻塞执行线程；恶意堆分配或巨型 `TypedArray` 会触发 `V8::FatalProcessOutOfMemory` 导致宿主进程直接退出。
2. **根锚定循环与生命周期人体工学（U3）**：若用户在 `register_fn` 闭包中捕获 `ctx` 且忘记 `dispose()`，全局 `host_registry` 会导致对象驻留；同时缺少强类型宿主回调（U8）与堆统计观测接口。
3. **异步定时器与 ESM 完整性（U4/U5）**：原定时器桥经字符串往返与 `parse_int`，且在 `globalThis` 暴露 `__mbt_v8_*` 属性、不支持 `setInterval`、同 `Context` 并发 `eval_js_async` 报错而非排队、ESM 不支持顶层 `await`。
4. **C++ Shim 可维护性与构建体验**：`csrc/v8_shim.cc` 达 2.5k 行难以维护；`moon` 增量构建需手动 touch 入口文件；ASan 需手动修改 `src/moon.pkg`。

## 决策

### 1. 不可信脚本 CPU 时限与堆上限（U1 + U2）
- 新增 `V8Error::ExecutionTerminated`（状态码 `9`）与 `V8Error::OutOfMemory`（状态码 `10`）。
- 暴露 `Isolate::terminate_execution()` 与 `Isolate::cancel_terminate_execution()`（透传 V8 跨线程安全的 `TerminateExecution`），并在 `eval_js` / `eval_js_utf8` / `eval_value` / `eval_with_code_cache` / `eval_ts` / `eval_ts_utf8` / `eval_esm` 增加可选 `timeout_ms? : Int32`。
- C++ 侧引入 RAII `EvalGuard`：仅当 `timeout_ms > 0` 时启动短生命周期 C++ 看门狗线程（在 `CorePin` 释放前 `join()`），追踪 `eval_depth` 嵌套深度并在最外层退出时自动 `CancelTerminateExecution()`，确保 `Isolate` 终止后可立即复用。
- `Isolate::new(snapshot?, max_heap_mb?)` 配置 `ResourceConstraints::ConfigureDefaultsFromHeapSize`，注册 `AddNearHeapLimitCallback`（触发 `TerminateExecution()` 并临时扩充余量供安全退栈）与 `AutomaticallyRestoreInitialHeapLimit(0.5)`；同时通过 `BoundedArrayBufferAllocator`（包装 V8 默认沙箱分配器）对 `ArrayBuffer`/`V8Buffer` 施加同等字节上限，并在 `new_buffer`/`buffer_from_bytes` 调用不可失败的 `NewBackingStore` 前预检配额并触发 `LowMemoryNotification()`，彻底消除进程级 OOM abort。

### 2. `MbtContextCore`、作用域 Helper 与强类型回调（U3 + U7 + U8）
- 将 `MbtContextHandle` 拆分为引用计数的 `MbtContextCore` 与轻句柄（区分 `is_owner` 主拥有者与回调借用视图）。
- 提供 `Isolate::with_new` / `Context::with_new` 作用域自动释放 helper，以及 `Context::register_ctx_fn` 与 `Context::register_value_fn`（首参动态传入非拥有 `Context` 视图，闭包无需捕获外部 `ctx`，即便忘记 `.dispose()` 亦零泄漏）。
- `register_value_fn` 通过仅传 3 个原始 `Int32` 的 `FuncRef[(Int32, Int32, Int32) -> Unit]` 与 `thread_local ActiveHostCallFrame` 交换 `V8Value`，支持与 `V8Buffer` 零拷贝二进制联动，并新增 `Context::{undefined,null,new_bool,new_number,new_string}` 原语构造器。
- 对 `next_isolate_id`、`next_context_id`、`next_esm_resolver_slot` 增加 `INT32_MAX` 回绕与占用跳过逻辑（U7）。

### 3. 原生整数通道定时器桥、并发排队与顶层 `await` ESM（U4 + U5）
- 定时器桥改由 C++ `mbt_v8_context_install_timer_bridge` 安装：私有原生 `v8::Function` 通过 `FuncRef[(Int32, Int32, Int32, Int32) -> Unit]` 直传整数 `(context_id, op, timer_id, delay_ms)`，并将 `fireTimer`/`clearTimers` 存入 `MbtContextCore` 的 `v8::Global<v8::Function>`，`globalThis` 上零 `__mbt_v8_*` 属性残留；新增 `setInterval`/`clearInterval`。
- 每 `Context` 维护独立 `@async.Mutex`，使同一 `Context` 上的并发 `eval_js_async` / `eval_esm_async` 协作排队而非直接报错；`defer` 清理改由 C ABI `mbt_v8_context_clear_timers` 安全执行。
- 拆分 ESM 求值为 `mbt_v8_context_eval_esm_start` + `mbt_v8_esm_extract_result_utf16`，新增 `Context::eval_esm_async` 复用同一异步事件循环，原生支持 JS/TS ES 模块中的顶层 `await`。

### 4. 模块化 C++ Shim、自动化脚本与可观测性
- 将 `csrc/v8_shim.cc` 拆分为 `shim_internal.h` + `shim_{core,value,host,cache,esm,buffer,promise}.cc`（仍经单 `native-stub` 入口聚合编译，保持链接配置不变）。
- 新增 `Isolate::heap_statistics()`（88 字节二进制帧映射 `v8::HeapStatistics`）。
- 新增纯 MoonBit 自动化脚本 `scripts/touch_entry.mbtx`（按 `csrc/` 指纹幂等刷新 `src/v8_shim_entry.cc`）、`scripts/run_asan.mbtx`（免手改 `src/moon.pkg` 的跨平台 ASan 门禁）及 `.github/workflows/ci.yml` 三平台 CI 工作流。

## 后果与取舍

- **正面收益**：不可信脚本超时与 OOM 均可安全捕获并复用 `Isolate`；消除 `register_ctx_fn`/`register_value_fn` 的根锚定泄漏；补齐 `setInterval`、并发异步排队、顶层 `await` ESM 与强类型零拷贝宿主回调；C++ 维护成本和 ASan 验证门槛显著降低。
- **取舍**：`timeout_ms > 0` 时每次调用会启停一个短生命周期 C++ 看门狗线程（默认不传 `timeout_ms` 时零额外线程开销）；快照信封 FNV-1a 仍仅作损坏与版本错配防护，防恶意篡改需由宿主层签名（U6）。
