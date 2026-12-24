///|
let next_isolate_id : Ref[Int32] = Ref(1)

///|
let next_context_id : Ref[Int32] = Ref(1)

///|
/// An independent V8 engine instance backed by an atomically reference-counted
/// C++ `MbtIsolateCore` external object.
pub struct Isolate {
  priv raw : RawIsolate
  priv id : Int32
}

///|
/// A V8 execution context retaining a strong reference to its parent `Isolate`.
pub struct Context {
  priv raw : RawContext
  priv isolate : Isolate
  priv id : Int32
  priv mut timer_bridge_installed : Bool
}

///|
/// Create a new V8 `Isolate`. Automatically ensures `init_v8()` has run.
/// Optionally accepts a custom V8 Heap Snapshot (`Bytes`) to accelerate cold start.
pub fn Isolate::new(snapshot? : Bytes) -> Isolate raise V8Error {
  init_v8()
  let id = next_isolate_id.val
  next_isolate_id.val = id + 1
  let snap_bytes = match snapshot {
    Some(b) => b
    None => b""
  }
  let out_iso = Ref(mbt_v8_isolate_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_isolate_new(id, snap_bytes, out_iso, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_iso.val, id, }
}

///|
/// Deterministically mark this `Isolate` as disposed and release its primary
/// handle (idempotent). The underlying `v8::Isolate::Dispose()` executes safely
/// when the last dependent `Context` / `V8Value` / `V8Buffer` handle is released.
pub fn Isolate::dispose(self : Isolate) -> Unit {
  host_cleanup_isolate(self.id)
  mbt_v8_isolate_dispose(self.raw)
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
  let ctx_id = next_context_id.val
  next_context_id.val = ctx_id + 1
  let out_ctx = Ref(mbt_v8_context_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_new(isolate.raw, ctx_id, out_ctx, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_ctx.val, isolate, id: ctx_id, timer_bridge_installed: false, }
}

///|
/// Deterministically release this `Context` handle (idempotent) and free its
/// registered host callback slots.
pub fn Context::dispose(self : Context) -> Unit {
  ignore(self.isolate)
  host_cleanup_context(self.id)
  mbt_v8_context_dispose(self.raw)
}

///|
/// Evaluate UTF-8 encoded JavaScript bytes directly and return UTF-8 result bytes.
pub fn Context::eval_js_utf8(
  self : Context,
  code : Bytes,
  filename~ : String = "<eval>",
) -> Bytes raise V8Error {
  let filename_utf8 = @utf8.encode(filename)
  let out_result = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_utf8(
    self.raw,
    code,
    filename_utf8,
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
pub fn Context::eval_js(
  self : Context,
  code : String,
  filename~ : String = "<eval>",
) -> String raise V8Error {
  let out_result = Ref("")
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_utf16(
    self.raw,
    code,
    filename,
    out_result,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_result.val
}
