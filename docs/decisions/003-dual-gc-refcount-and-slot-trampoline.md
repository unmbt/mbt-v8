# ADR-003：双 GC 严格隔离（`MbtIsolate` 原子引用计数 + Slot Table / `FuncRef` Trampoline）

- 状态：Accepted
- 日期：2026-12-23
- 关联：`REQ-V8-MEM-01`、`REQ-V8-MEM-02`、`REQ-V8-HOST-01`

## 背景

`mbt-v8` 横跨 MoonBit（自动引用计数/GC）与 V8（C++ 托管 GC）两个独立内存管理器，面临两类经典致命崩溃：

1. **句柄销毁顺序倒置引发 UAF**：若 MoonBit 先回收 `Isolate` 并调用 `v8::Isolate::Dispose()`，之后再由某个存活的 `Context` 或 `V8Value` 的 Finalizer 调用 `v8::Global::Reset()`，必然立刻触发 Use-After-Free 崩溃；
2. **跨 GC 闭包引用与重入崩溃**：若将 MoonBit 闭包指针直接存入 V8 `v8::External` 并依赖 V8 Weak Callback 调用 `moonbit_decref`，不仅存在跨线程触碰 MoonBit RC 堆的风险，还会与 V8 GC 周期产生不可控重入。

## 决策

1. **侵入式原子引用计数容器 `MbtIsolate`**：
   - C++ 侧封装 `struct MbtIsolate { v8::Isolate* isolate; ArrayBuffer::Allocator* allocator; std::atomic<int32_t> ref_count; std::atomic<bool> disposed; int32_t isolate_id; }`；
   - 每个 `Context`、`V8Value`（内部持 `v8::Global<...>`）构造时 `ref_count++`，析构/Finalizer 时**先 `global.Reset()` 再 `ref_count--`**；
   - **仅当 `ref_count == 0`** 时才真正调用 `isolate->Dispose()` 并释放 `allocator` 与 `MbtIsolate`；
   - 所有外部对象均由 `moonbit_make_external_object` 绑定幂等 C Finalizer，同时提供显式 `.dispose()` 支持确定性资源归还。
2. **Slot Table + `FuncRef` Trampoline 宿主回调**：
   - MoonBit 侧维护按 `isolate_id` 分组的 `Array[HostCallback?]` 槽位表；
   - V8 侧 `v8::FunctionTemplate::New` 仅保存轻量整数 `slot_id`，**完全不持有任何 MoonBit 指针**；
   - `init_v8()` 时向 C++ 注册一个顶层无捕获闭函数 `FuncRef[(Int32, Int32, Bytes) -> Bytes]` 作为统一分发入口（无需将库改成 `foreign_library`）；
   - `Isolate` 销毁时一次性清空该 `isolate_id` 对应的 MoonBit 槽位表，释放所有闭包引用；
   - 宿主函数错误经约定二进制标签（`0x01`）回传给 C++ 并通过 `isolate->ThrowException(...)` 抛入 JS。
3. **ASan 硬阻断门禁**：
   - Phase 2 必须在 `MOONBIT_ALLOCATOR=system` + `-fsanitize=address` + `detect_leaks=1` 下通过 10,000 次 `eval` + 宿主回调 + 故意乱序销毁压测（零 UAF、零泄漏），否则禁止进入 Phase 3。

## 后果

- 无论用户手动 `.dispose()` 的顺序如何、也无论 MoonBit GC 以何种顺序触发 Finalizer，`v8::Global::Reset()` 严格先于 `v8::Isolate::Dispose()` 成立；
- V8 侧零 MoonBit 对象裸指针持有，彻底隔离双 GC 并发与重入风险；
- 宿主函数注册/销毁与异常双向传播逻辑简单透明、易于 ASan 全量覆盖验证。
