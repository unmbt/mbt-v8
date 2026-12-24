# 双 GC 内存安全与宿主回调模型

`mbt-v8` 最核心的工程挑战在于同时协调 **MoonBit 引用计数/GC 运行时** 与 **V8 C++ GC 堆**。本文档定义不可破坏的双 GC 生命周期不变量与回调分发架构。

---

## 1. 全局 `Platform` 单例生命周期

V8 的全局 `v8::Platform` 与引擎初始化在单进程内只能执行一次：

```cpp
struct V8GlobalState {
  std::once_flag init_once;
  std::unique_ptr<v8::Platform> platform;
  bool initialized = false;
};
```

- `v8_platform_init()` 内部使用 `std::call_once` 保护：
  1. `platform = v8::platform::NewDefaultPlatform()`（启用完整多线程后台编译与 GC 线程，开启 Ignition + Sparkplug + Maglev + TurboFan 完整 JIT 管线）；
  2. `v8::V8::InitializePlatform(platform.get())`；
  3. `v8::V8::Initialize()`。
- 多次调用 `init_v8()` 严格幂等且线程安全。
- **不主动在测试中途调用 `V8::Dispose()`**：V8 官方明确规定同一进程内 `V8::Dispose()` 后不可重新 `V8::Initialize()`。进程退出时由操作系统回收全局 `Platform`，而单次测试创建的 `Isolate` 必须 100% 完整 `Dispose()` 并通过 ASan 零泄漏检测。

---

## 2. `MbtIsolate` 原子引用计数模型（根除 UAF）

### 致命风险场景

在双 GC 系统中，MoonBit 侧可能先后创建了 `iso : Isolate`、`ctx : Context` 与 `val : V8Value`。当作用域结束或 GC 触发时，MoonBit 的对象销毁顺序**不保证**先回收 `val` 和 `ctx` 再回收 `iso`！
如果 `iso` 的 Finalizer 先调用了 `v8::Isolate::Dispose()`，随后 `val` 的 Finalizer 再调用 `v8::Global<v8::Value>::Reset()`，进程会**立刻发生 Use-After-Free（SIGSEGV）**。

### 解决方案：侵入式原子引用计数容器

```mermaid
flowchart LR
    MbtIso["MoonBit Isolate (External Object)"] -->|"owns +1 ref"| Core
    MbtCtx["MoonBit Context (External Object)\nv8::Global<v8::Context>"] -->|"retains +1 ref"| Core
    MbtVal["MoonBit V8Value (External Object)\nv8::Global<v8::Value>"] -->|"retains +1 ref"| Core
    Core["C++ MbtIsolate\n- v8::Isolate* isolate\n- ArrayBuffer::Allocator*\n- std::atomic<int32_t> ref_count\n- std::atomic<bool> disposed\n- int32_t isolate_id"]
    Core -->|"ONLY when ref_count == 0:\nisolate->Dispose(); delete allocator; delete core;"| Freed["Safely Freed"]
```

### 严格状态转移规则

1. **创建 `Isolate`**：
   - 分配堆上 `MbtIsolate`（`ref_count = 1`, `disposed = false`），创建 `v8::Isolate::New(create_params)` 及专属 `ArrayBuffer::Allocator`（若使用自定义 `snapshot`，同时持有快照字节拷贝或确保其生命周期覆盖整个 `Isolate`！）。
   - 用 `moonbit_make_external_object(mbt_isolate_finalizer, sizeof(MbtIsolateHandle))` 包装，句柄内部记录 `MbtIsolate* core` 与 `bool released`。
2. **创建子句柄（`Context` / `V8Value` / `Module`）**：
   - 先检查 `core->disposed.load()`：若已显式 dispose，立即报错 `V8Error::IsolateDisposed` 拒绝创建；
   - 执行 `core->retain()`（`ref_count.fetch_add(1, std::memory_order_relaxed)`）；
   - 构造 `v8::Global<...>` 存入新分配的 MoonBit External Object（持有 `MbtIsolate* core` + `v8::Global<T> handle`）。
3. **销毁子句柄（显式 `.dispose()` 或 MoonBit Finalizer）**：
   - 幂等检查（防止手动 dispose + Finalizer 重复释放）；
   - 在 `v8::Locker` 保护下先调用 `handle.Reset()`（此时 `ref_count >= 1`，保证 `v8::Isolate*` 100% 存活！）；
   - 再调用 `core->release()`：若 `ref_count.fetch_sub(1, std::memory_order_acq_rel) == 1`，则真正执行：
     1. 释放挂载在该 `Isolate` 上的残余回调元数据；
     2. `core->isolate->Dispose()`；
     3. `delete core->allocator`；
     4. `delete core`。
4. **销毁 `Isolate`（显式 `iso.dispose()` 或 Finalizer）**：
   - 幂等设置 `handle->released = true` 和 `core->disposed.store(true)`；
   - 通知 MoonBit 侧清理该 `isolate_id` 对应的宿主回调表条目（释放 MoonBit 闭包引用，防循环泄漏）；
   - 调用 `core->release()`：
     - 若仍有未回收的 `Context` / `V8Value`，`ref_count > 0`，`v8::Isolate*` 暂不 Dispose，但禁止新 `eval`；
     - 待最后一个子句柄的 Finalizer 完成 `global.Reset()` 并 `core->release()` 使 `ref_count` 归零时，安全执行 `isolate->Dispose()`！

> **不变量保证**：`v8::Global::Reset()` 永远严格发生在 `v8::Isolate::Dispose()` 之前（Happens-Before 由 `std::memory_order_acq_rel` 保证），无论 MoonBit GC 以何种乱序触发 Finalizer，均实现 **零 UAF、零 Double-Free、零泄漏**。

---

## 3. 宿主回调模型：Slot Table + `FuncRef` Trampoline

### 为什么不直接把 MoonBit 闭包指针塞进 V8 `v8::External`？

1. 直接把 MoonBit 闭包对象通过 `#owned` 交给 V8 Weak Callback 释放，会在 V8 GC 标记/清扫线程或敏感阶段调用 `moonbit_decref`，极易破坏 MoonBit 运行时的非线程安全 RC 操作或引发跨 GC 重入崩溃；
2. 借助整数 `isolate_id` + `slot_id`，V8 侧**完全不持有任何 MoonBit GC 对象指针**，双 GC 边界 100% 物理隔离！

### 架构与调用时序

```mermaid
sequenceDiagram
    participant M as MoonBit App
    participant Reg as MoonBit Host Registry<br/>(isolate_id -> Array[HostCallback?])
    participant Shim as C++ v8_shim.cc
    participant V8 as V8 JS Engine

    Note over M,Shim: 启动初始化（init_v8）
    M->>Shim: v8_set_host_dispatcher(FuncRef trampoline)

    Note over M,V8: 注册宿主函数
    M->>Reg: allocate slot_id & store closure
    M->>Shim: v8_context_register_fn(ctx, name, slot_id)
    Shim->>V8: FunctionTemplate::New(cpp_trampoline, Integer(slot_id))

    Note over M,V8: JS 调用宿主函数（支持重入 eval）
    V8->>Shim: cpp_trampoline(FunctionCallbackInfo)
    Shim->>Shim: extract isolate_id & slot_id; encode args -> moonbit_bytes_t
    Shim->>Reg: call FuncRef(isolate_id, slot_id, args_bytes)
    Reg->>M: invoke MoonBit closure(args)
    M-->>Reg: return Ok(result_bytes) or Err(err_msg)
    Reg-->>Shim: return tagged reply Bytes (0x00=Ok, 0x01=Err)
    Shim->>Shim: read payload, moonbit_decref(reply_bytes)
    alt reply tag == 0x00 (Ok)
        Shim->>V8: info.GetReturnValue().Set(v8_str)
    else reply tag == 0x01 (Err)
        Shim->>V8: isolate->ThrowException(v8::Exception::Error(err_str))
    end
```

### 关键细节与安全红线

1. **为什么使用 `FuncRef` 而非 `foreign_library` + `#export_name`？**
   - `mbt-v8` 是一个普通的 MoonBit `library` 包（由 MoonBit 主程序驱动），而非被外部 C 主程序嵌入的 `foreign_library`。
   - MoonBit 支持将无捕获的顶层闭函数作为 `FuncRef[(Int32, Int32, Bytes) -> Bytes]` 直接传递给 C++ 存储为普通 C 函数指针 `moonbit_bytes_t (*)(int32_t, int32_t, moonbit_bytes_t)`，无需特殊链接模式，兼容 `moon test` 与任意用户可执行包！
2. **跨回调边界的引用计数规范（已通过 Phase 2 生成 C 审计 + ASan 实测锁定）**：
   - MoonBit Native 常规函数（包括 `FuncRef` 目标函数）采用**借用参数约定（caller-owned）**：C++ 侧通过 `moonbit_make_bytes` 分配 `args_bytes`（RC=1）传给 `FuncRef` 后，MoonBit 函数退出时**不会** `decref(args_bytes)`，因此 C++ 必须在 `dispatcher(...)` 返回后立即调用 `moonbit_decref(args_bytes)` 防止每次回调泄漏；
   - MoonBit `FuncRef` 返回的 `reply_bytes` 所有权归调用方 C++（RC=1），C++ 拷贝完结果数据进入 V8 后**必须**调用 `moonbit_decref(reply_bytes)` 防止泄漏！
3. **重入安全（JS → MoonBit → JS）**：
   - 宿主函数内部完全可以再次调用 `ctx.eval_js(...)`！
   - V8 的 `v8::Locker` 对同一线程是**可重入**的，`HandleScope` 与 `TryCatch` 是严格栈嵌套的；
   - MoonBit 侧 `HostRegistry` 仅按索引读取槽位，禁止在执行用户闭包期间持有会导致死锁的互斥锁或失效数组迭代器。
4. **异常双向传播**：
   - **MoonBit 抛错 → JS**：Trampoline 捕获 MoonBit 侧 `V8Error`，按约定编码 `0x01 + UTF-8 error message` 返回给 C++，C++ 调用 `isolate->ThrowException(v8::Exception::Error(...))` 使 JS `try { hostFn() } catch (e) {}` 可正常捕获；
   - **JS 抛错 → MoonBit**：若 JS 未捕获，外层 `eval_js` 的 `v8::TryCatch` 捕获该异常并映射回 MoonBit `raise V8Error`。
5. **槽位清理与防泄漏**：
   - 当 `Isolate` 销毁（`dispose()` 或 Finalizer）时，通过 `isolate_id` 一次性清空 `HostRegistry` 中该 `Isolate` 的整个槽位表，彻底释放所有 MoonBit 闭包引用；
   - 若未来支持动态注销单个宿主函数，需配合 `v8_context_unregister_fn` 与空槽复用列表（Free List），且在未注销前不回收正被 JS 引用的槽位。

---

## 4. 线程模型约束

- **单线程亲和 + `v8::Locker` 保护**：虽然 `v8::Locker` 允许同一 `Isolate` 在不同 OS 线程间串行切换进入，但 MoonBit 原生运行时（RC 堆与 `HostRegistry`）为单线程执行模型。
- 因此 `mbt-v8` 明确约束：所有 MoonBit API 调用（含 `Isolate` 创建、求值与宿主回调）均在 MoonBit 主运行时线程执行；V8 内部后台编译/GC 线程仅由 V8 `DefaultPlatform` 内部管理，绝不直接触碰 MoonBit 对象。
