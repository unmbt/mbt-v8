# 高层 MoonBit 安全 API 契约

本文档定义 `unmbt/v8` 的对外公开 API 契约（单一事实源）。所有底层 FFI 细节、`Raw*` 句柄与引用计数均被完全隐藏，用户仅操作类型安全、内存安全且异常清晰的高层接口。

---

## 1. 公开类型与错误模型（`src/error.mbt` / `src/platform.mbt`）

```moonbit
///|
/// V8 引擎统一受检错误类型
pub(all) suberror V8Error {
  SyntaxError(message~ : String, stack~ : String, line~ : Int, column~ : Int)
  RuntimeError(message~ : String, stack~ : String, line~ : Int, column~ : Int)
  IsolateDisposed(message~ : String)
  InvalidArgument(message~ : String)
  CodeCacheRejected(message~ : String)
  ModuleError(message~ : String, stack~ : String, line~ : Int, column~ : Int)
  TypeScriptError(message~ : String, line~ : Int, column~ : Int)
  InternalError(message~ : String)
  ExecutionTerminated(message~ : String)
  OutOfMemory(message~ : String)
}

///|
/// 初始化全局 V8 Platform 单例（基于 std::call_once，多次调用幂等安全）
pub fn init_v8() -> Unit

///|
/// 返回当前链接的 libv8_monolith 版本字符串（例如 "12.9.202.28"）
pub fn v8_version() -> String
```

---

## 2. `Isolate` 与 `Context` 核心契约（`src/isolate.mbt`）

```moonbit
///|
/// 独立的 V8 引擎实例（内部持有带原子引用计数的 MbtIsolate 外部对象与 isolate_id）
pub struct Isolate {
  // 内部私有字段：raw : RawIsolate, id : Int, ...
}

///|
/// V8 执行上下文（持有对应 MbtIsolate 的强引用计数，保证永不先于 Context 释放 Isolate）
pub struct Context {
  // 内部私有字段：raw : RawContext, isolate : Isolate, ...
}

///|
/// 创建新的 V8 Isolate；未手动调用 init_v8() 时内部可自动确保已初始化。
/// - `snapshot`: 可选传入由 create_snapshot 生成的自定义 Heap Snapshot Bytes 加速冷启动（仅来自可信来源；FNV-1a 信封防损坏与版本错配，非密码学签名）。
/// - `max_heap_mb`: 可选堆与 ArrayBuffer 内存上限（MiB），超限时安全抛出 `V8Error::OutOfMemory` / JS `RangeError` 而非终止进程。
pub fn Isolate::new(snapshot? : Bytes, max_heap_mb? : Int) -> Isolate raise V8Error

///|
/// 作用域自动释放 Helper（内部 defer dispose）
pub fn[T] Isolate::with_new(snapshot? : Bytes, max_heap_mb? : Int, f : (Isolate) -> T raise) -> T raise

///|
/// 跨线程安全请求立即终止当前 Isolate 中正在运行的 JS 执行
pub fn Isolate::terminate_execution(self : Isolate) -> Unit

///|
/// 取消挂起的终止请求
pub fn Isolate::cancel_terminate_execution(self : Isolate) -> Unit

///|
/// 查询实时 V8 堆统计信息（GetHeapStatistics）
pub fn Isolate::heap_statistics(self : Isolate) -> HeapStatistics raise V8Error

///|
/// 显式确定性释放当前 Isolate 句柄并清理宿主回调表（幂等，重复调用安全）。
/// 底层 v8::Isolate::Dispose() 会在最后一个关联 Context / V8Value 释放时自动完成。
pub fn Isolate::dispose(self : Isolate) -> Unit

///|
/// 在指定 Isolate 下创建新的执行上下文
pub fn Context::new(isolate : Isolate) -> Context raise V8Error

///|
/// 作用域自动释放 Context Helper（内部 defer dispose）
pub fn[T] Context::with_new(isolate : Isolate, f : (Context) -> T raise) -> T raise

///|
/// 显式确定性释放 Context 句柄（幂等）
pub fn Context::dispose(self : Context) -> Unit

///|
/// 执行纯 JavaScript 代码并以字符串形式返回求值结果；可选 `timeout_ms` 限制 CPU 时限
pub fn Context::eval_js(
  self : Context,
  code : String,
  filename? : String = "<eval>",
  timeout_ms? : Int,
) -> String raise V8Error

///|
/// UTF-8 字节级直通执行纯 JS（免去外层 String 转码）
pub fn Context::eval_js_utf8(
  self : Context,
  code : Bytes,
  filename? : String = "<eval>",
  timeout_ms? : Int,
) -> Bytes raise V8Error
```

---

## 3. `V8Value` 强类型句柄契约（Phase 2：`src/value.mbt`）

```moonbit
///|
/// 指向 V8 堆值的安全持久化句柄（内部包装 v8::Global<v8::Value> 与 MbtIsolate 引用计数）
pub struct V8Value {
  // 内部私有字段
}

///|
pub(all) enum V8ValueKind {
  Undefined
  Null
  Boolean
  Number
  BigInt
  String
  Symbol
  Object
  Array
  Function
  Uint8Array
}

///|
pub fn Context::eval_value(
  self : Context,
  code : String,
  filename? : String = "<eval>",
) -> V8Value raise V8Error

///|
pub fn V8Value::kind(self : V8Value) -> V8ValueKind

///|
pub fn V8Value::to_string(self : V8Value, ctx : Context) -> String raise V8Error

///|
pub fn V8Value::to_json(self : V8Value, ctx : Context) -> String raise V8Error

///|
pub fn V8Value::to_double(self : V8Value, ctx : Context) -> Double raise V8Error

///|
pub fn V8Value::to_bool(self : V8Value, ctx : Context) -> Bool raise V8Error

///|
pub fn V8Value::to_bytes(self : V8Value, ctx : Context) -> Bytes raise V8Error

///|
pub fn V8Value::dispose(self : V8Value) -> Unit
```

---

## 4. 宿主函数注册契约（Phase 2：`src/host_fn.mbt`）

```moonbit
///|
/// 向当前 Context 的 globalThis 注册 MoonBit 宿主函数。
/// MVP 阶段参数与返回值走 UTF-8 字符串/JSON 编解码，支持重入 eval 与异常反向抛入 JS。
pub fn Context::register_fn(
  self : Context,
  name : String,
  handler : (Array[String]) -> String raise V8Error,
) -> Unit raise V8Error

///|
/// 首参动态传入借用 `Context` 视图的宿主函数注册，避免闭包捕获 `ctx` 导致忘记 `dispose()` 时的根锚定循环。
pub fn Context::register_ctx_fn(
  self : Context,
  name : String,
  handler : (Context, Array[String]) -> String raise V8Error,
) -> Unit raise V8Error

///|
/// 强类型宿主函数注册：直接接收与返回 `V8Value`（零字符串化开销，配合 `V8Buffer` 支持零拷贝二进制交互）。
pub fn Context::register_value_fn(
  self : Context,
  name : String,
  handler : (Context, Array[V8Value]) -> V8Value raise V8Error,
) -> Unit raise V8Error
```

---

## 5. V8 Code Cache 与 Heap Snapshot 契约（Phase 3：`src/cache.mbt`）

```moonbit
///|
/// 编译 JS 源码产出 V8 字节码缓存（Code Cache）。
/// - `eager = true`（默认）启用 `v8::ScriptCompiler::kEagerCompile`，编译全部内部函数，
///   支持脱源码分发（执行时只需传入与原源码等长的空白占位符即可）。
pub fn Isolate::compile_code_cache(
  self : Isolate,
  js_source : Bytes,
  eager? : Bool = true,
) -> Bytes raise V8Error

///|
/// 使用预编译 Code Cache 直接执行脚本。
/// 若缓存版本/架构/源码长度不匹配且 V8 拒绝消费缓存（cached_data->rejected == true），
/// 明确抛出 V8Error::CodeCacheRejected（脱源码模式下绝不静默执行空白占位符）。
pub fn Context::eval_with_code_cache(
  self : Context,
  source_or_placeholder : Bytes,
  cache : Bytes,
  filename? : String = "<cached>",
) -> String raise V8Error

///|
/// 执行初始化脚本并序列化 V8 堆快照（Heap Snapshot），用于毫秒级 Isolate 冷启动。
pub fn create_snapshot(bootstrap_js : Bytes) -> Bytes raise V8Error
```

---

## 6. ESM 模块加载与 TypeScript 集成契约（Phase 3：`src/module.mbt` & `src/ts.mbt`）

```moonbit
///|
/// 使用 unmbt/ts-strip 擦除类型后直接在 V8 执行 TypeScript 代码。
/// 由于 ts-strip 100% 保持行号，V8 报错堆栈行号精确指向原始 .ts 行号。
pub fn Context::eval_ts(
  self : Context,
  code : String,
  filename? : String = "<eval>.ts",
) -> String raise V8Error

///|
/// UTF-8 字节级直通执行 TS（直接走 ts-strip::strip_utf8 -> V8 UTF-8 零多余转码路径）
pub fn Context::eval_ts_utf8(
  self : Context,
  code : Bytes,
  filename? : String = "<eval>.ts",
) -> Bytes raise V8Error

///|
/// ESM 模块解析回调：(referrer_specifier, requested_specifier) -> (resolved_id, source_utf8)
/// 若 resolved_id 以 `.ts` / `.mts` 结尾，框架自动经 ts-strip::strip_utf8 擦除后再交给 V8 CompileModule。
pub fn Context::eval_esm(
  self : Context,
  entry_specifier : String,
  entry_source : Bytes,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
) -> String raise V8Error
```

---

## 7. 异步微任务进阶契约（Phase 4）

```moonbit
///|
/// 显式驱动 V8 微任务队列（排空当前所有已就绪的 Promise .then / queueMicrotask 回调）
pub fn Isolate::perform_microtask_checkpoint(self : Isolate) -> Unit

///|
/// 结合 moonbitlang/core/async 驱动携带 Promise / setTimeout / setInterval 的异步 JS/TS 脚本直到结算（同 Context 并发调用自动协作排队，可选 `timeout_ms` 限制同步 turn 与异步等待总时长）
pub async fn Context::eval_js_async(
  self : Context,
  code : String,
  filename? : String = "<async>",
  timeout_ms? : Int,
) -> String raise V8Error

///|
/// 异步执行携带顶层 `await` 的 JS/TS ES 模块图并提取结果（可选 `timeout_ms` 限制总时长）
pub async fn Context::eval_esm_async(
  self : Context,
  entry_specifier : String,
  entry_source : Bytes,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
  timeout_ms? : Int,
) -> String raise V8Error
```
