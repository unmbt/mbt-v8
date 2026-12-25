# C ABI 底层契约（`v8_shim.h` / `v8_shim.cc` / `src/ffi.mbt`）

本文档定义 MoonBit 与薄 C++ Shim 之间的唯一底层二进制接口契约。**三处同步铁律**：凡修改下述任意签名，必须同步更新 `csrc/v8_shim.h`、`csrc/v8_shim.cc` 与 `src/ffi.mbt` 并立即编测。

---

## 1. MoonBit ↔ C ABI 类型映射红线

| C / C++ ABI 类型 | MoonBit FFI 类型 | 强制约束与坑点说明 |
| :--- | :--- | :--- |
| `int32_t` | `Int` / `Int32` | **所有布尔标志一律使用 `int32_t`（`0` / `1`）**，严禁直接用 C99 1 字节 `bool` 绑定 MoonBit `Bool`（MoonBit `Bool` ABI 为 4 字节） |
| `int64_t` / `uint64_t` | `Int64` / `UInt64` | 用于时间戳、大整数与字节长度 |
| `double` | `Double` | 对应 JS `Number` |
| `moonbit_bytes_t`（入参） | `Bytes` + `#borrow(p)` | 传参读取必须以 `Moonbit_array_length(p)` 获取精确字节数，避免 `\0` 截断；**严禁**传入 `String::to_bytes()` 当 UTF-8 |
| `moonbit_bytes_t`（出参/返回） | `Bytes` | 必须在 C++ 侧经 `moonbit_make_bytes(len, 0)` 分配并返回（初始 RC=1，所有权移交 MoonBit） |
| `moonbit_string_t`（Phase 4） | `String` + `#borrow(s)` | MoonBit `String` 底层为 UTF-16LE（`const uint16_t*`），长度由 `Moonbit_array_length(s)` 获取，直喂 `v8::String::NewFromTwoByte` |
| `void*`（GC 托管外部对象） | 不透明 `type MbtIsolate` / `MbtContext` / `MbtValue` | 经 `moonbit_make_external_object(finalizer, size)` 创建；**绝不返回 `NULL` 给 `T?`**！失败时通过状态码 + `#borrow` `Ref[T]` 或错误通道返回 |
| `Ref[T]` 输出参数 | `#borrow(out)` `Ref[T]` | C++ 写入新外部对象前**必须**先 `moonbit_decref(*out)` 释放旧占位对象，再赋值 `*out = new_obj` |
| 回调分发器 | `FuncRef[(Int32, Int32, Bytes) -> Bytes]` | 顶层无捕获闭函数；C++ 端读取返回的 `moonbit_bytes_t` 后**必须** `moonbit_decref(reply)` |

---

## 2. 状态码与结构化错误通道（`V8ErrorOut`）

为避免在 C 结构体里手搓复杂多字段字符串内存布局，同时做到零泄漏、易三处同步，规定统一使用 **错误状态码 + 错误承载缓冲区（`Ref[Bytes]`）** 模式：

```c
// csrc/v8_shim.h
#pragma once
#include <stdint.h>
#include <moonbit.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
  MBT_V8_OK = 0,
  MBT_V8_ERR_SYNTAX = 1,
  MBT_V8_ERR_RUNTIME = 2,
  MBT_V8_ERR_ISOLATE_DISPOSED = 3,
  MBT_V8_ERR_INVALID_ARG = 4,
  MBT_V8_ERR_CODE_CACHE_REJECTED = 5,
  MBT_V8_ERR_MODULE = 6,
  MBT_V8_ERR_INTERNAL = 7,
  MBT_V8_ERR_TYPESCRIPT = 8,
  MBT_V8_ERR_TERMINATED = 9,
  MBT_V8_ERR_OUT_OF_MEMORY = 10,
} mbt_v8_status_t;
```

### 错误载荷编码约定（`err_out : Ref[Bytes]`）

当任意 C ABI 函数返回非 `MBT_V8_OK` 状态码时，C++ 侧通过 `v8::TryCatch` 提取结构化信息并写入 `err_out`（采用简单稳定的二进制帧格式，避免依赖 JSON 转义开销或截断）：

```text
[line: int32 LE (4B)][column: int32 LE (4B)]
[msg_len: uint32 LE (4B)][msg_utf8: msg_len B]
[stack_len: uint32 LE (4B)][stack_utf8: stack_len B]
```

- 无行号/列号时填 `-1`；无堆栈时 `stack_len = 0`。
- C++ 写入 `*err_out` 前先执行 `moonbit_decref(*err_out)`，再分配新的 `moonbit_make_bytes(total_len, 0)` 写入，由 MoonBit 侧 `error.mbt` 解码为 `V8Error`。
- 正常成功（`MBT_V8_OK`）时**不触碰 `*err_out`**（零额外分配！）。

---

## 3. 核心 C ABI 函数签名清单（按 Phase 演进）

所有函数均须标注 `MOONBIT_FFI_EXPORT` 并置于 `extern "C"` 块内：

### Phase 0：版本探测通路
```c
MOONBIT_FFI_EXPORT
moonbit_bytes_t mbt_v8_version(void);
```

### Phase 1：Platform、Isolate、Context 与基础 `eval_js`
```c
MOONBIT_FFI_EXPORT
void mbt_v8_platform_init(void);

MOONBIT_FFI_EXPORT
void *mbt_v8_isolate_placeholder(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_new(
  int32_t isolate_id,
  moonbit_bytes_t snapshot_or_empty, // borrowed; len==0 表示无快照
  int32_t max_heap_mb,               // <=0 表示默认无显式上限
  void **out_isolate,                // Ref[RawIsolate]
  moonbit_bytes_t *out_err           // Ref[Bytes]
);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_dispose(void *isolate_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_terminate_execution(void *isolate_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_cancel_terminate_execution(void *isolate_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_heap_statistics(
  void *isolate_handle,
  moonbit_bytes_t *out_stats_bytes,  // 88 字节（11 * uint64 LE）
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void *mbt_v8_context_placeholder(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_new(
  void *isolate_handle,
  void **out_context,                // Ref[RawContext]
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_context_dispose(void *context_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf8(
  void *context_handle,
  moonbit_bytes_t code_utf8,         // borrowed
  moonbit_bytes_t filename_utf8,     // borrowed
  moonbit_bytes_t *out_result_utf8,  // Ref[Bytes]
  moonbit_bytes_t *out_err           // Ref[Bytes]
);
```

### Phase 2：`V8Value` 句柄与宿主回调 Trampoline
```c
typedef moonbit_bytes_t (*mbt_v8_host_dispatch_fn)(
  int32_t isolate_id,
  int32_t slot_id,
  moonbit_bytes_t args_encoded
);

MOONBIT_FFI_EXPORT
void mbt_v8_set_host_dispatcher(mbt_v8_host_dispatch_fn dispatcher);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_register_fn(
  void *context_handle,
  moonbit_bytes_t name_utf8,         // borrowed
  int32_t slot_id,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void *mbt_v8_value_placeholder(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_value(
  void *context_handle,
  moonbit_bytes_t code_utf8,
  moonbit_bytes_t filename_utf8,
  void **out_value,                  // Ref[RawValue]
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_value_dispose(void *value_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_type_tag(void *value_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_utf8(
  void *context_handle,
  void *value_handle,
  moonbit_bytes_t *out_utf8,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_json(
  void *context_handle,
  void *value_handle,
  moonbit_bytes_t *out_json_utf8,
  moonbit_bytes_t *out_err
);
```

#### 宿主回调参数与返回值二进制帧约定（MVP）
- **入参帧（`args_encoded`）**：`[argc: uint32 LE]` 后接 `argc` 组 `[len: uint32 LE][arg_utf8_bytes]`（MVP 阶段在 C++ 侧将各 JS 参数转为 UTF-8 字符串或 JSON 文本；Phase 3 可扩展强类型 `V8Value` 变体）。
- **返回帧（`reply_bytes`）**：
  - 首字节 `0x00`：成功，后续全部字节为返回字符串 UTF-8 载荷；
  - 首字节 `0x01`：错误，后续全部字节为异常消息 UTF-8 载荷，C++ 侧通过 `isolate->ThrowException(v8::Exception::Error(...))` 抛入 JS。

### Phase 3：Code Cache、Heap Snapshot 与 ESM 模块
```c
MOONBIT_FFI_EXPORT
int32_t mbt_v8_compile_code_cache(
  void *isolate_handle,
  moonbit_bytes_t js_source_utf8,    // borrowed
  int32_t eager,                     // 1 -> kEagerCompile, 0 -> kNoCompileOptions
  moonbit_bytes_t *out_cache,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_with_code_cache(
  void *context_handle,
  moonbit_bytes_t source_or_placeholder, // borrowed
  moonbit_bytes_t cache_bytes,           // borrowed
  moonbit_bytes_t filename_utf8,         // borrowed
  moonbit_bytes_t *out_result_utf8,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_create_snapshot(
  moonbit_bytes_t bootstrap_js_utf8, // borrowed
  moonbit_bytes_t *out_snapshot,
  moonbit_bytes_t *out_err
);

// ESM 模块编译、实例化（通过模块解析回调 ID 获取源码）与求值
MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm(
  void *context_handle,
  moonbit_bytes_t entry_specifier_utf8,
  moonbit_bytes_t entry_source_utf8,
  int32_t resolver_slot_id,
  moonbit_bytes_t *out_result_utf8,
  moonbit_bytes_t *out_err
);
```

### Phase 4+：UTF-16 直通、零拷贝、微任务、强类型回调、顶层 `await` ESM 与原生定时器桥
```c
MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf16(
  void *context_handle,
  moonbit_string_t code_utf16,       // borrowed
  moonbit_string_t filename_utf16,   // borrowed
  int32_t timeout_ms,                // <=0 表示无超时
  moonbit_string_t *out_result_utf16,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_perform_microtask_checkpoint(void *isolate_handle);

// 强类型 V8Value 宿主回调（3 个 Int32 传参 + thread_local 帧交换）
typedef void (*mbt_v8_value_host_dispatch_fn)(int32_t context_id, int32_t slot_id, int32_t argc);
MOONBIT_FFI_EXPORT void mbt_v8_set_value_host_dispatcher(mbt_v8_value_host_dispatch_fn dispatcher);
MOONBIT_FFI_EXPORT int32_t mbt_v8_context_register_value_fn(void *context_handle, moonbit_bytes_t name_utf8, int32_t slot_id, moonbit_bytes_t *out_err);
MOONBIT_FFI_EXPORT int32_t mbt_v8_host_current_context(void **out_isolate, void **out_context, int32_t *out_isolate_id, int32_t *out_context_id);
MOONBIT_FFI_EXPORT int32_t mbt_v8_host_get_arg_value(int32_t index, void **out_value);
MOONBIT_FFI_EXPORT int32_t mbt_v8_host_set_return_value(void *value_handle);
MOONBIT_FFI_EXPORT void mbt_v8_host_set_return_error(moonbit_bytes_t err_utf8);
MOONBIT_FFI_EXPORT int32_t mbt_v8_value_new_primitive(void *context_handle, int32_t kind, int32_t bool_val, double num_val, moonbit_string_t str_val, void **out_value, moonbit_bytes_t *out_err);

// 原生整数通道定时器桥（支持 setTimeout/setInterval，globalThis 零内部属性残留）
typedef void (*mbt_v8_timer_event_fn)(int32_t context_id, int32_t op, int32_t timer_id, int32_t delay_ms);
MOONBIT_FFI_EXPORT void mbt_v8_set_timer_callback(mbt_v8_timer_event_fn callback);
MOONBIT_FFI_EXPORT int32_t mbt_v8_context_install_timer_bridge(void *context_handle, moonbit_bytes_t *out_err);
MOONBIT_FFI_EXPORT int32_t mbt_v8_context_fire_timer(void *context_handle, int32_t timer_id, moonbit_bytes_t *out_err);
MOONBIT_FFI_EXPORT void mbt_v8_context_clear_timers(void *context_handle);

// 顶层 await ESM 异步求值拆分接口
MOONBIT_FFI_EXPORT int32_t mbt_v8_context_eval_esm_start(void *context_handle, moonbit_bytes_t entry_specifier_utf8, moonbit_bytes_t entry_source_utf8, int32_t resolver_slot_id, void **out_eval_value, void **out_namespace_value, moonbit_bytes_t *out_err);
MOONBIT_FFI_EXPORT int32_t mbt_v8_esm_extract_result_utf16(void *context_handle, void *eval_value_handle, void *namespace_value_handle, moonbit_string_t *out_result_utf16, moonbit_bytes_t *out_err);
```

---

## 4. `src/ffi.mbt` 对应绑定书写规范

```moonbit
///|
type RawIsolate

///|
type RawContext

///|
type RawValue

///|
extern "c" fn mbt_v8_version() -> Bytes = "mbt_v8_version"

///|
extern "c" fn mbt_v8_platform_init() -> Unit = "mbt_v8_platform_init"

///|
#borrow(ctx, code, filename, out_result, out_err)
extern "c" fn mbt_v8_context_eval_utf8(
  ctx : RawContext,
  code : Bytes,
  filename : Bytes,
  out_result : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int = "mbt_v8_context_eval_utf8"
```

- 所有 `extern "c"` 声明保持**包私有**（不加 `pub`）；
- 每个 GC 托管参数（`RawIsolate`、`RawContext`、`RawValue`、`Bytes`、`String`、`Ref[...]`）必须显式标注 `#borrow(...)` 或 `#owned(...)`；
- 每次调用后立即检查返回状态码，非 `0` 时解码 `out_err.val` 并 `raise V8Error`。
