# Phase 4 对抗审核、架构审视与后续优化清单

> 审核基线：Phase 0–4 全部实现完成后（V8 `13.1.201.22`，Windows x64 MSVC 14.42）。
> 验证状态：Debug / Release / MSVC ASan 均 `38/38` 通过。
> 本文档是**评审记录**，不改变已 `Accepted` 的 ADR；其中 §3、§4 的落地项如需实现，应另开 ADR（下一个编号 `007`）。

---

## 1. 已发现并已修复的漏洞（代码已落地 + 回归测试）

| # | 严重度 | 漏洞 | 成因 | 修复 | 回归测试 |
| :-- | :-- | :-- | :-- | :-- | :-- |
| V1 | 高 | 宿主回调内重入 `ctx.dispose()` + `iso.dispose()` 导致 UAF | 进入 `script->Run` 前未钉住 `MbtIsolateCore`，回调内销毁使 `ref_count` 归零并 `isolate->Dispose()`，而 V8 栈帧仍存活 | 新增 RAII `CorePin`，在所有进入 V8 的入口（早于 `v8::Locker`）`retain()`，退栈解锁后才 `release()` | `security_audit_test.mbt`：re-entrant dispose |
| V2 | 高 | `Map::remove` 期间 Finalizer 重入同一 `Map` 触发 Panic | `register_fn` 闭包捕获 `ctx`；清理时旧条目 RC 归零，同步触发 `mbt_context_finalizer` → `host_cleanup_context` 重入半修改的 `host_registry` | 清理函数先把待删条目暂存局部变量，待所有 Map 变更完成后再释放 | `memory_stress_test.mbt`（实测复现崩溃栈）、`memory_wbtest.mbt` |
| V3 | 高 | 损坏/跨版本 Heap Snapshot 使宿主进程被 V8 `CHECK` abort | `Isolate::New` 对非法 `snapshot_blob` 直接 FATAL，不返回 `nullptr` | `create_snapshot` 输出自校验信封 `[MBTV8SNP][V8 版本][长度][FNV-1a 64]`；`isolate_new` 校验失败返回 `InvalidArgument` | 损坏/篡改/截断三种用例 |
| V4 | 中 | 长生命周期 Isolate + 短生命周期 Context 时 `host_registry` 无限增长 | 槽位表按 `isolate_id` 索引，Context 销毁不回收 | 改为按 `context_id` 索引，增加 `context_to_isolate` 反向表与 `mbt_v8_set_context_cleanup`；C++ 用 `BigInt` 打包 `(context_id, slot_id)` | 白盒测试：100 个短命 Context 后三张表长度归基线 |
| V5 | 中 | Detached / Resizable `ArrayBuffer` 越界与 `INT32_MAX` 溢出 | 未检查 `WasDetached()`；`V8Buffer` 缓存了创建时长度；错误帧长度加法可有符号溢出 | 拦截 detached；`effective_buffer_length()` 动态对标 `BackingStore::ByteLength()`；长度 > `INT32_MAX` 拒绝；支持 `SharedArrayBuffer`；错误帧/参数帧解码改为减法比较 | detached、`resize(8)` 缩容后读越界用例 |
| V6 | 中 | ESM `GetIdentityHash()` 碰撞与 `default` getter 异常被吞 | 31 位哈希直接当 key；`Get("default")` 失败被忽略 | 改 `unordered_multimap` + `Global::Get == referrer` 精确比对；检查 `TryCatch` | 既有 ESM 用例 |
| V7 | 中 | `eval_js_async` 定时器桥暴露内部钩子且可被原型污染 | 钩子挂在 `globalThis`，依赖可被覆盖的 `Map.prototype` / `Promise.prototype` | IIFE 捕获后 `delete` 全局钩子；缓存原型方法；`fire_timer` / `clear_timers` 设为不可配置不可写不可枚举 | 原型污染 + 覆盖尝试用例 |

---

## 2. 已知但**尚未修复**的问题

| # | 严重度 | 问题 | 影响 | 建议修复方向 |
| :-- | :-- | :-- | :-- | :-- |
| U1 | 高（对不可信脚本） | 无 CPU 时限：`while(true){}` 永久阻塞当前线程 | 多租户/不可信脚本场景无法使用 | 暴露 `Isolate::terminate_execution()`（V8 `TerminateExecution` 跨线程安全）+ 带超时的 `eval_*`；终止后 `CancelTerminateExecution()` 复用 Isolate |
| U2 | 高（对不可信脚本） | 无堆上限：`new Array(1e9)` 触发 `V8::FatalProcessOutOfMemory` 直接终止进程 | 同上 | `Isolate::new(max_heap_mb?)` → `ResourceConstraints::ConfigureDefaultsFromHeapSize`；`AddNearHeapLimitCallback` 中调用 `TerminateExecution()` 并临时放宽上限，转为 `V8Error` |
| U3 | 中 | 根锚定循环：全局 `host_registry` 持有闭包，闭包捕获 `ctx`/`iso` 时若用户忘记 `dispose()`，对象驻留至进程结束 | 资源泄漏（非内存安全问题） | 提供 `Isolate::with_new` / `Context::with_new` 作用域 helper（内部 `defer dispose`）；新增 `register_ctx_fn`（回调首参传入 `Context`，避免捕获） |
| U4 | 中 | `eval_js_async` 的 `defer` 内用 `eval_js("__mbt_v8_clear_timers()")` 清理，若 Context 已被回调销毁则静默忽略；且同一 Context 不允许并发调用 | 边界可用性 | 清理改为 C ABI 直接操作；同 Context 并发调用改为排队而非报错 |
| U5 | 中 | 定时器 ID 经 `String` 往返并 `parse_int`，`setTimeout` 延迟上限被截断为 `2147483647`；`eval_js_async` 仅处理 `setTimeout`，无 `setInterval` | 与 JS 规范有偏差 | 定时器桥改用整数通道；补 `setInterval`/`clearInterval` |
| U6 | 低 | 快照信封用 FNV-1a 仅防损坏/版本错配，**不防恶意构造**（非密码学校验） | 快照必须来自可信来源（V8 官方文档同样要求） | 文档明示；若需防篡改，使用签名/HMAC（宿主层） |
| U7 | 低 | 全局可变状态（`host_registry`、`esm_resolver_registry`、`next_*_id`）无同步；`next_isolate_id` / `next_context_id` 为 `Int32` 无溢出处理 | 当前 MoonBit native 为单线程调度模型，实际风险低；ID 约 21 亿次后回绕 | 文档明确「同一 Isolate 仅单线程使用」；ID 回绕时检测并跳过占用中的 ID |
| U8 | 低 | `register_fn` 参数一律 `ToString` 后 UTF-8 编码 | 对象参数变 `"[object Object]"`；高频二进制回调开销大 | 新增 `register_value_fn`（`V8Value` 入出参）并结合 `V8Buffer` |
| U9 | 低 | Linux / macOS 的 `libv8_monolith` 链接与 LSan（`detect_leaks=1`）未实测；`fetch_v8.mbtx` 的 macOS `scutil` 解析仅有逻辑无实机验证 | 跨平台承诺尚缺证据 | GitHub Actions 三平台矩阵跑 Debug/Release/ASan |
| U10 | 信息 | ASan 仅在 Windows MSVC 下 `38/38`；MSVC ASan 的 `detect_leaks` 不可用，泄漏由 `live_*` 计数器间接证明 | 泄漏证据强度弱于 Linux LSan | 同 U9 |

---

## 3. 架构审视

### 3.1 做对了的设计（应保持）

1. **粗粒度 C ABI**：所有 V8 栈上 RAII 对象不跨 FFI，单次调用内部完成 `Locker/Scope/HandleScope/TryCatch`，ABI 面小、易审计。
2. **`MbtIsolateCore` 原子引用计数**：`Global::Reset()` 严格先于 `core->release()`；`isolate->Dispose()` 仅在 `ref_count == 0`。V1 的修复（`CorePin`）是在此模型上补齐「调用期间钉住」，没有推翻模型。
3. **整数 Slot + `FuncRef` 回调**：V8 堆中不含任何 MoonBit 对象指针，双 GC 互不可见。
4. **借用语义经生成 C 代码确认**（MoonBit native 调用约定借用参数、返回值 RC=1）并固化到红线。
5. **自带不变量探针**：`live_{isolates,contexts,values,buffers}` 计数 + 全局表长度断言，使「零泄漏」可在无 LSan 平台上测试。
6. **零 Rust、预编译 V8、`.mbtx` 自动化**：工具链简单，MSVC 适配器把平台差异隔离在 `scripts/`。

### 3.2 设计层面的风险与取舍

| 主题 | 现状 | 评价 |
| :-- | :-- | :-- |
| 全局注册表 + 闭包 | 全局 `Map` 强持有用户闭包 | 简单但产生 U3；需靠作用域 helper 兜底 |
| 单文件 shim | `csrc/v8_shim.cc` 约 2.4k 行，含 8 个子系统 | 可读性/合并冲突成本上升，见 §4.4 |
| `moon` 增量构建只跟踪入口文件 mtime | 改 `csrc/*` 必须手动 touch `src/v8_shim_entry.cc` | 易踩坑；见 §4.5 |
| 错误通道 | 二进制帧 + 状态码，解码在 MoonBit | 稳健；V5 已把长度比较改为减法，避免溢出 |
| 异步模型 | `eval_js_async` 内自建宏任务循环，一次只触发一个宏任务并排空微任务 | 符合规范顺序；暂无顶层 `await` ESM、`setInterval` |
| 性能收益 | UTF-16 直通 `4.58 µs` vs UTF-8 `31.41 µs`（≈6.9×） | 达标 |
| Code Cache 基准 | 热 Isolate 内与源码编译持平（`8.60 µs` vs `8.41 µs`） | V8 对同源码有进程内编译缓存；Code Cache 价值在**冷 Isolate 首次编译**与**脱源码分发**，基准应改为每次新建 Isolate 对比 |
| Snapshot 基准 | 轻量预置下 `1.03 ms` vs `1.17 ms` | 差距小；预置大型库后才显著，基准应使用重型 bootstrap |

---

## 4. 后续可优化项（按优先级）

### 4.1 P0：不可信脚本防护（U1 + U2）
- API 草案：`Isolate::new(snapshot?, max_heap_mb?)`、`Isolate::terminate_execution()`、`Context::eval_js(..., timeout_ms?)`。
- 需新增 `V8Error::ExecutionTerminated` / `OutOfMemory`（属公开 API 变更，需同步 `moonbit-api-contract.md`、`c-abi-contract.md`）。
- 验收：`while(true){}` 超时返回错误且 Isolate 可继续使用；`new Array(1e9)` 返回错误而非进程退出；ASan 全绿。

### 4.2 P1：生命周期人体工学（U3）
- `Isolate::with_new(f)` / `Context::with_new(iso, f)`；`register_ctx_fn`。
- 文档明确「忘记 dispose + 闭包捕获 ctx = 驻留」的行为。

### 4.3 P1：异步完整性（U4、U5）
- 增加 `setInterval` / `clearInterval`；定时器桥整数通道。
- 拆分 `eval_esm` 为「编译+实例化+求值 → Promise 句柄」，复用 `eval_js_async` 驱动器以支持顶层 `await`。

### 4.4 P2：C++ shim 模块化
拟拆分（仍由 `src/v8_shim_entry.cc` 统一 `#include`，保持单个 native-stub）：

```text
csrc/shim_internal.h   # 共享结构体、CorePin、错误帧工具
csrc/shim_core.cc      # Platform / Isolate / Context
csrc/shim_value.cc     # V8Value / UTF-8 / UTF-16
csrc/shim_host.cc      # register_fn 蹦床
csrc/shim_cache.cc     # Code Cache / Snapshot
csrc/shim_esm.cc       # ESM
csrc/shim_buffer.cc    # V8Buffer
csrc/shim_promise.cc   # microtask / promise
```

### 4.5 P2：构建体验
- 让 `v8_shim_entry.cc` 的依赖更新自动化（例如 `scripts/` 下提供 `touch_entry.mbtx`，或在入口文件内用 `__COUNTER__`/生成的版本头文件）。
- 把 ASan 开关改为环境变量驱动（目前需临时编辑 `src/moon.pkg` 的 `cc-flags` 后再还原，易遗漏）。

### 4.6 P2：测试与基准修正
- Code Cache / Snapshot 基准改为「每次新建 Isolate」并使用重型 bootstrap（≥ 数百 KB 脚本）。
- 增加模糊测试：`V8ErrorOut` 帧解码、宿主参数帧解码、ESM 解析回复帧。

### 4.7 P3：跨平台与可观测性（U9、U10）
- GitHub Actions：`win32-x64`（MSVC ASan）、`linux-x64`（clang ASan + `detect_leaks=1`）、`darwin-arm64`。
- 暴露 `Isolate::heap_statistics()`（`GetHeapStatistics`）用于监控。

### 4.8 P3：强类型宿主回调（U8）
- `register_value_fn(name, (Array[V8Value]) -> V8Value raise V8Error)`，二进制数据通过 `V8Buffer` 传递。

---

## 5. 建议的落地顺序

`4.1 (P0)` → `4.2` → `4.3` → `4.4 / 4.5` → `4.6` → `4.7 / 4.8`。
每一步均需：更新 `docs/spec/*`（若涉及公开 API / C ABI）、新增 ADR（编号 `007+`）、补充回归测试并通过 Debug / Release / ASan 三道门禁。

---

## 6. 落地进度更新（ADR-007 实施记录）

| 项 | 原编号 | 状态 | 实现与验证要点 |
| :-- | :-- | :-- | :-- |
| CPU 时限与 `terminate_execution` | U1 / §4.1 | **已落地** | `Isolate::{terminate_execution,cancel_terminate_execution}`、`timeout_ms?`（全 eval 路径）、`EvalGuard` 嵌套安全与退出自动恢复、`V8Error::ExecutionTerminated` |
| 堆上限与 OOM 防护 | U2 / §4.1 | **已落地** | `Isolate::new(max_heap_mb?)`、`NearHeapLimitCallback` + `AutomaticallyRestoreInitialHeapLimit(0.5)`、`BoundedArrayBufferAllocator` + `NewBackingStore` 前置配额校验、`V8Error::OutOfMemory` |
| 生命周期人体工学 | U3 / §4.2 | **已落地** | `Isolate::with_new`、`Context::with_new`、`MbtContextCore` 非拥有视图 + `Context::register_ctx_fn`（白盒证实忘记 `.dispose()` 仍零泄漏） |
| 异步定时器、并发与顶层 `await` ESM | U4 / U5 / §4.3 | **已落地** | C++ 原生整数通道定时器桥（`globalThis` 零 `__mbt_v8_*` 属性残留）、`setInterval`/`clearInterval`、每 `Context` `@async.Mutex` 并发排队、`Context::eval_esm_async` |
| C++ Shim 模块化 | §4.4 | **已落地** | 拆分为 `csrc/shim_internal.h` + `shim_{core,value,host,cache,esm,buffer,promise}.cc`，`csrc/v8_shim.cc` 保留为薄聚合入口 |
| 构建与 ASan 体验 | §4.5 | **已落地** | `scripts/touch_entry.mbtx`（内容指纹幂等刷新入口）、`scripts/run_asan.mbtx`（免手改 `src/moon.pkg` 的跨平台 ASan 门禁） |
| 基准修正与二进制帧模糊测试 | §4.6 | **已落地** | Code Cache 改冷 Isolate 对比（**2.88 ms vs 5.43 ms，1.89×**）、Snapshot 改重型 bootstrap（**4.06 ms vs 4.88 ms**）、500 轮随机 + 边界畸形帧模糊测试 |
| 跨平台 CI 与堆观测 | U9 / U10 / §4.7 | **已落地（CI 待云端实跑）** | `.github/workflows/ci.yml`（`linux-x64` 含 LSan、`darwin-arm64`、`win32-x64` MSVC ASan）与 `Isolate::heap_statistics()` |
| 强类型宿主回调 | U8 / §4.8 | **已落地** | `Context::register_value_fn`（配合 `V8Buffer` 零拷贝）与 `Context::{undefined,null,new_bool,new_number,new_string}` |
| 快照安全边界 & ID 回绕防护 | U6 / U7 | **已落地** | 文档与 docstring 明确 FNV-1a 非密码学签名及单线程契约；`alloc_next_id` / `alloc_esm_resolver_slot` 安全跳过占用 ID 与 `INT32_MAX` 回绕 |

---

## 7. 二轮对抗审查（ADR-007 复审与修复记录）

在 ADR-007 实现后引入独立对抗审计子智能体执行两轮全量审查，发现并全部闭环以下问题：

| 级别 | 编号 | 发现问题 | 修复方案 |
| :--- | :--- | :--- | :--- |
| 严重 | C1 | `v8_host_callback_trampoline` / `write_error_frame` / `create_snapshot` 的 `size_t -> int32_t` 截断堆溢出 | 增加 `256 MiB` 宿主参数帧上限与减法溢出检查；错误帧字段上限 `16 MiB`；快照总长防 `INT32_MAX` 溢出 |
| 严重 | C2 | 跨线程 `terminate_execution` 与 `isolate_dispose` 竞争 `MbtIsolateHandle` 导致 UAF | 引入 64 路条带锁 `g_isolate_handle_locks` 保护句柄释放与 `retain` 交接 |
| 严重 | C3 | `@process.run` 默认接受非零退出码，导致 `run_asan.mbtx` / `cxx_stub.mbtx` / `fetch_v8.mbtx` 静默吞错 | 所有脚本显式校验 `res.exit_code != 0` 并 `fail(...)` |
| 高 | H1 | `eval_*` 在格式化异常前停掉看门狗，恶意 `get name()` / `Error.prepareStackTrace` 可绕过 `timeout_ms` | 保持 `EvalGuard` 存活至 `write_try_catch_error` 结束；仅对 `IsNativeError()` 读取真实属性并在每步后复检终止状态 |
| 高 | H2 | 定时器桥 JS 实现依赖 `Function.prototype.call`，被原型污染后可泄露私有 `timers` 并在清理期挂死 | 彻底迁至纯 C++ `MbtTimerEntry` 表 + 原生 `FunctionTemplate` + `isolate->EnqueueMicrotask`，`clear_timers` 零 JS 执行 |
| 高 | H3 | 对借用 `Context` 视图调用 `dispose()` 会错误销毁主拥有 `Context` 并清空全局注册表 | `mbt_v8_{isolate,context}_dispose` 按 `is_owner` 分支并以 `disposed.exchange(true)` 保证单次清理，移除 MoonBit 侧冗余清理 |
| 高 | H4 | 首次 `register_*` 失败回滚时误删仍存活 `Context` 的 `active_context_ids` / `context_async_locks` | 拆分 `host_cleanup_empty_slots` 仅清理空槽位表，不触碰活跃 ID 与异步互斥锁 |
| 高 | H5 | `V8Buffer::attach_global` 对 `SharedArrayBuffer` 或缩容过偏移的 Resizable `ArrayBuffer` 触发 V8 `CHECK` abort | 区分 `IsShared()` 走 `v8::SharedArrayBuffer::New`，拦截 `byte_offset > store_len`，补充 `get/set_byte` 空指针检查 |
| 高 | H6 | 定时器回调内同轮 `setInterval` + `clearInterval` 导致清理丢失产生僵尸间隔空转 | 合并为单一因果有序队列 `Array[TimerEvent]`，单点按序排空 |
| 高 | H7 | Windows CI 在 `shell: bash` 下调用 GNU `tar` 无法解压 `.7z` | `fetch_v8.mbtx` 在 Windows 显式调用 `C:\Windows\System32\tar.exe`（bsdtar） |
| 中 | M1–M3, M5 | 9 处入口缺 `EvalGuard`、微任务 OOM 被吞、嵌套内层超时污染外层、ESM `toJSON` 异常被吞、异步 API 缺 `timeout_ms` | 全入口补齐 `EvalGuard`；新增可失败 `mbt_v8_context_perform_microtask_checkpoint`；每帧 `EvalGuard` 独立追踪 `local_timeout`（含 N3 竞态重申）；ESM 传播 `toJSON` 异常；`eval_js_async`/`eval_esm_async` 补全 `timeout_ms?` 预算控制（含 N2 防 slot 泄漏） |
| 低 | L1–L4, N1–N3 | Linux/macOS SHA-256 未固定、ESM 边键 NUL 歧义与解析循环超时检查、Unix `cc`/`run_asan.mbtx` 注入语法（N1）、`eval_esm_async` 超时 slot 泄漏（N2）、看门狗嵌套退出竞态（N3）、`.stack` getter 保护 | 固定全 4 平台 SHA-256 摘要（L1）；边键改长度前缀、循环每步查终止；Unix `"cc"` 改 `"clang"` 并修复 `inject_unix_asan`（N1）；`eval_esm_start_with_resolver` 独立 `defer` 回收（N2）；引入 `MbtIsolateCore::termination_mu` 彻底线性化看门狗与终止取消（N3）；新增 4,096 定时器上限（置于 `NumberValue` 之后防 `valueOf` 重入绕过）、事件合并与已释放 `Context`/`Isolate` 零 `context_async_locks` 泄漏校验 |

> **最终门禁实测**：Windows x64 MSVC 14.44 下 `moon fmt --check`、`moon info`、`moon check --deny-warn --target native`、Debug、Release、MSVC ASan（`MOONBIT_ALLOCATOR=system` + `moonx scripts/run_asan.mbtx`）全部 **`52/52` 通过，0 警告、0 泄漏、0 ASan 报错**；经独立对抗审计子智能体三轮复审确认 **0 剩余严重/高/中/低危可操作漏洞**。
