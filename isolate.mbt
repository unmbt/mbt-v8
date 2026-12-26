///|
let next_isolate_id : Ref[Int32] = Ref(1)

///|
let next_context_id : Ref[Int32] = Ref(1)

///|
let active_isolate_ids : Map[Int32, Unit] = Map([])

///|
let active_context_ids : Map[Int32, Unit] = Map([])

///|
fn alloc_next_id(counter : Ref[Int32], in_use : Map[Int32, Unit]) -> Int32 {
  let mut id = counter.val
  if id <= 0 {
    id = 1
  }
  while in_use.contains(id) {
    id = if id == 2147483647 { 1 } else { id + 1 }
  }
  counter.val = if id == 2147483647 { 1 } else { id + 1 }
  in_use[id] = ()
  id
}

///|
/// V8 heap memory statistics snapshot returned by `Isolate::heap_statistics()`.
#derive(Debug, Eq)
pub(all) struct HeapStatistics {
  total_heap_size : UInt64
  total_heap_size_executable : UInt64
  total_physical_size : UInt64
  total_available_size : UInt64
  used_heap_size : UInt64
  heap_size_limit : UInt64
  malloced_memory : UInt64
  external_memory : UInt64
  peak_malloced_memory : UInt64
  number_of_native_contexts : UInt64
  number_of_detached_contexts : UInt64
}

///|
/// An independent V8 engine instance backed by an atomically reference-counted
/// C++ `MbtIsolateCore` external object.
///
/// Concurrency note: an `Isolate` and its `Context`s are intended for
/// single-threaded use (matching MoonBit native's scheduling model), except
/// `Isolate::terminate_execution()` / `cancel_terminate_execution()` which are
/// thread-safe per V8's API.
struct Isolate {
  raw : RawIsolate
  id : Int32
}

///|
/// A V8 execution context retaining a strong reference to its parent `Isolate`
/// (or `None` for non-owning borrowed host views, which rely on `MbtContextCore`
/// retaining `MbtIsolateCore` so deterministic `.dispose()` never pins an extra
/// borrowed `MbtIsolateHandle`).
struct Context {
  raw : RawContext
  isolate : Isolate?
  isolate_id : Int32
  id : Int32
}

///|
/// Create a new V8 `Isolate`. Automatically ensures `init_v8()` has run.
///
/// - `snapshot`: optional custom V8 Heap Snapshot produced by `create_snapshot`.
/// - `max_heap_mb`: optional V8 JS heap + `ArrayBuffer::Allocator` ceiling in MiB
///   for untrusted scripts. Exceeding the limit aborts JS cleanly and raises
///   `V8Error::OutOfMemory` (or JS `RangeError` for ArrayBuffers) instead of
///   terminating the host process. Note: resizable `ArrayBuffer` reservations
///   and `WebAssembly.Memory` allocate via V8's `PageAllocator` rather than
///   `ArrayBuffer::Allocator`.
/// - `max_host_args_bytes`: optional ceiling in bytes for encoded arguments
///   passed to string host callbacks (`register_fn` / `register_ctx_fn`).
///   Defaults to 16 MiB (or `min(16 MiB, max(1 MiB, max_heap_mb / 2))` when
///   `max_heap_mb` is set).
/// - `max_stack_kb`: optional JS recursion stack limit in KiB (`>= 64`, clamped
///   to `<= 960` KiB so it only tightens below V8's default limit).
pub fn Isolate::new(
  snapshot? : Bytes,
  max_heap_mb? : Int32,
  max_host_args_bytes? : Int32,
  max_stack_kb? : Int32,
) -> Isolate raise V8Error {
  init_v8()
  let heap_limit_mb = match max_heap_mb {
    None => 0
    Some(mb) =>
      if mb <= 0 {
        raise InvalidArgument(message="max_heap_mb must be > 0")
      } else {
        mb
      }
  }
  let host_args_limit = match max_host_args_bytes {
    None => 0
    Some(n) =>
      if n <= 0 {
        raise InvalidArgument(message="max_host_args_bytes must be > 0")
      } else {
        n
      }
  }
  let stack_limit_kb = match max_stack_kb {
    None => 0
    Some(kb) =>
      if kb < 64 {
        raise InvalidArgument(message="max_stack_kb must be >= 64")
      } else {
        kb
      }
  }
  let id = alloc_next_id(next_isolate_id, active_isolate_ids)
  let snap_bytes = match snapshot {
    Some(b) => b
    None => b""
  }
  let out_iso = Ref(mbt_v8_isolate_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_isolate_new(
    id, snap_bytes, heap_limit_mb, host_args_limit, stack_limit_kb, out_iso, out_err,
  )
  if status != 0 {
    active_isolate_ids.remove(id)
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_iso.val, id, }
}

///|
/// Scoped helper that creates an `Isolate`, runs `f`, and deterministically
/// calls `dispose()` on normal return or error (eliminating forgotten-dispose
/// resource retention).
pub fn[T] Isolate::with_new(
  snapshot? : Bytes,
  max_heap_mb? : Int32,
  max_host_args_bytes? : Int32,
  max_stack_kb? : Int32,
  f : (Isolate) -> T raise,
) -> T raise {
  let iso = Isolate::new(
    snapshot?,
    max_heap_mb?,
    max_host_args_bytes?,
    max_stack_kb?,
  )
  defer iso.dispose()
  f(iso)
}

///|
/// Deterministically mark this `Isolate` as disposed and release its primary
/// handle (idempotent). The underlying `v8::Isolate::Dispose()` executes safely
/// when the last dependent `Context` / `V8Value` / `V8Buffer` handle is released.
pub fn Isolate::dispose(self : Isolate) -> Unit {
  mbt_v8_isolate_dispose(self.raw)
}

///|
/// Request immediate termination of currently running JavaScript in this
/// `Isolate`. Thread-safe per V8's `TerminateExecution` API.
/// Active `eval_*` calls unwind cleanly with `V8Error::ExecutionTerminated` and
/// automatically cancel the termination state on exit so the `Isolate` can be
/// reused.
pub fn Isolate::terminate_execution(self : Isolate) -> Unit {
  mbt_v8_isolate_terminate_execution(self.raw)
}

///|
/// Explicitly cancel a pending termination request on this `Isolate`.
pub fn Isolate::cancel_terminate_execution(self : Isolate) -> Unit {
  mbt_v8_isolate_cancel_terminate_execution(self.raw)
}

///|
/// Notify V8 of low memory pressure so it performs aggressive garbage
/// collection (`v8::Isolate::LowMemoryNotification`). No-op if disposed.
pub fn Isolate::low_memory_notification(self : Isolate) -> Unit {
  mbt_v8_isolate_low_memory_notification(self.raw)
}

///|
/// Query live V8 heap statistics (`v8::Isolate::GetHeapStatistics`).
pub fn Isolate::heap_statistics(self : Isolate) -> HeapStatistics raise V8Error {
  let out_stats = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_isolate_heap_statistics(self.raw, out_stats, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  let buf = out_stats.val
  if buf.length() < 88 {
    raise InternalError(message="Malformed HeapStatistics frame")
  }
  {
    total_heap_size: read_u64_le(buf, 0),
    total_heap_size_executable: read_u64_le(buf, 8),
    total_physical_size: read_u64_le(buf, 16),
    total_available_size: read_u64_le(buf, 24),
    used_heap_size: read_u64_le(buf, 32),
    heap_size_limit: read_u64_le(buf, 40),
    malloced_memory: read_u64_le(buf, 48),
    external_memory: read_u64_le(buf, 56),
    peak_malloced_memory: read_u64_le(buf, 64),
    number_of_native_contexts: read_u64_le(buf, 72),
    number_of_detached_contexts: read_u64_le(buf, 80),
  }
}

///|
/// Explicitly drain V8's microtask queue (settled `Promise.then` and
/// `queueMicrotask` callbacks) for this `Isolate`.
pub fn Isolate::perform_microtask_checkpoint(self : Isolate) -> Unit {
  mbt_v8_isolate_perform_microtask_checkpoint(self.raw)
}

///|
/// Create a new execution `Context` within `isolate`.
pub fn Context::new(isolate : Isolate) -> Context raise V8Error {
  let ctx_id = alloc_next_id(next_context_id, active_context_ids)
  let out_ctx = Ref(mbt_v8_context_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_new(isolate.raw, ctx_id, out_ctx, out_err)
  if status != 0 {
    active_context_ids.remove(ctx_id)
    raise v8_error_from_status(status, out_err.val)
  }
  {
    raw: out_ctx.val,
    isolate: Some(isolate),
    isolate_id: isolate.id,
    id: ctx_id,
  }
}

///|
/// Create a sibling JavaScript Realm (`Context`) in the same `Isolate` that
/// shares `self`'s V8 security token, allowing direct cross-realm property
/// access via `Context::global_object()`. Unrelated `Context::new(isolate)`
/// instances continue to keep distinct V8 security tokens.
pub fn Context::new_realm(self : Context) -> Context raise V8Error {
  let ctx_id = alloc_next_id(next_context_id, active_context_ids)
  let out_ctx = Ref(mbt_v8_context_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_new_realm(self.raw, ctx_id, out_ctx, out_err)
  if status != 0 {
    active_context_ids.remove(ctx_id)
    raise v8_error_from_status(status, out_err.val)
  }
  {
    raw: out_ctx.val,
    isolate: self.isolate,
    isolate_id: self.isolate_id,
    id: ctx_id,
  }
}

///|
/// Scoped helper that creates a `Context` inside `isolate`, runs `f`, and
/// deterministically calls `dispose()` on exit.
pub fn[T] Context::with_new(
  isolate : Isolate,
  f : (Context) -> T raise,
) -> T raise {
  let ctx = Context::new(isolate)
  defer ctx.dispose()
  f(ctx)
}

///|
/// Deterministically release this `Context` handle (idempotent) and free its
/// registered host callback slots. Calling `dispose()` on a borrowed `Context`
/// view passed to `register_ctx_fn` / `register_value_fn` releases only that
/// view and does not dispose the owning `Context`.
pub fn Context::dispose(self : Context) -> Unit {
  ignore(self.isolate)
  mbt_v8_context_dispose(self.raw)
}

///|
/// Explicitly drain V8's microtask queue within `self`, optionally bounded by
/// `timeout_ms`. Unlike `Isolate::perform_microtask_checkpoint()`, this enforces
/// a watchdog timeout so infinite microtask loops unwind cleanly with
/// `V8Error::ExecutionTerminated`.
pub fn Context::perform_microtask_checkpoint(
  self : Context,
  timeout_ms? : Int32,
) -> Unit raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_err = Ref(b"")
  let status = mbt_v8_context_perform_microtask_checkpoint(
    self.raw,
    t_ms,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Evaluate UTF-8 encoded JavaScript bytes directly and return UTF-8 result bytes.
/// If `timeout_ms` is specified, execution exceeding the limit is terminated and
/// raises `V8Error::ExecutionTerminated` while keeping the `Isolate` reusable.
pub fn Context::eval_js_utf8(
  self : Context,
  code : Bytes,
  filename~ : String = "<eval>",
  timeout_ms? : Int32,
) -> Bytes raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let filename_utf8 = @utf8.encode(filename)
  let out_result = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_utf8(
    self.raw,
    code,
    filename_utf8,
    t_ms,
    out_result,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_result.val
}

///|
/// Evaluate JavaScript source code via the UTF-16 direct fast-path (zero UTF-8
/// transcoding) and return the stringified result.
/// If `timeout_ms` is specified, execution exceeding the limit is terminated and
/// raises `V8Error::ExecutionTerminated` while keeping the `Isolate` reusable.
pub fn Context::eval_js(
  self : Context,
  code : String,
  filename~ : String = "<eval>",
  timeout_ms? : Int32,
) -> String raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_result = Ref("")
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_utf16(
    self.raw,
    code,
    filename,
    t_ms,
    out_result,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_result.val
}
