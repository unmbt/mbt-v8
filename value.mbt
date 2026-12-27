///|
/// A persistent, GC-safe handle to a V8 heap value backed by `v8::Global<v8::Value>`
/// and an atomic strong reference to its owning `MbtIsolateCore`.
struct V8Value {
  raw : RawValue
}

///|
/// Coarse V8 runtime value classification.
#derive(Debug, Eq)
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
/// Evaluate JavaScript source code via the UTF-16 direct fast-path and return a
/// persistent `V8Value` handle.
pub fn Context::eval_value(
  self : Context,
  code : String,
  filename~ : String = "<eval>",
  timeout_ms? : Int32,
) -> V8Value raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_value_utf16(
    self.raw,
    code,
    filename,
    t_ms,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
fn Context::new_primitive_value(
  self : Context,
  kind : Int32,
  bool_val : Int32,
  num_val : Double,
  str_val : String,
) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_new_primitive(
    self.raw,
    kind,
    bool_val,
    num_val,
    str_val,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Create a `V8Value` holding JS `undefined` in this `Context`.
pub fn Context::undefined(self : Context) -> V8Value raise V8Error {
  self.new_primitive_value(0, 0, 0.0, "")
}

///|
/// Create a `V8Value` holding JS `null` in this `Context`.
pub fn Context::null(self : Context) -> V8Value raise V8Error {
  self.new_primitive_value(1, 0, 0.0, "")
}

///|
/// Create a `V8Value` holding a JS `Boolean` in this `Context`.
pub fn Context::new_bool(self : Context, value : Bool) -> V8Value raise V8Error {
  self.new_primitive_value(2, if value { 1 } else { 0 }, 0.0, "")
}

///|
/// Create a `V8Value` holding a JS `Number` in this `Context`.
pub fn Context::new_number(
  self : Context,
  value : Double,
) -> V8Value raise V8Error {
  self.new_primitive_value(3, 0, value, "")
}

///|
/// Create a `V8Value` holding a JS `String` in this `Context` via UTF-16 direct copy.
pub fn Context::new_string(
  self : Context,
  value : String,
) -> V8Value raise V8Error {
  self.new_primitive_value(5, 0, 0.0, value)
}

///|
/// Create a `V8Value` holding a 32-bit signed integer JS `Number` in this `Context`.
pub fn Context::new_int32(
  self : Context,
  value : Int32,
) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_new_int32(self.raw, value, out_val, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Create a new empty JS `Object` (`{}`) in this `Context`.
pub fn Context::new_object(self : Context) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_new_object(self.raw, out_val, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Create a new JS `Array` of `length` (default `0`) in this `Context`.
pub fn Context::new_array(
  self : Context,
  length~ : Int32 = 0,
) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_new_array(self.raw, length, out_val, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Create a new JS `Uint8Array` copied from `data` in this `Context`.
/// Respects the Isolate's `max_heap_mb` `ArrayBuffer` ceiling if configured.
pub fn Context::new_uint8_array(
  self : Context,
  data : Bytes,
) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_new_uint8_array(self.raw, data, out_val, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Return the kind of this `V8Value` (`Undefined` if already disposed).
pub fn V8Value::kind(self : V8Value) -> V8ValueKind {
  match mbt_v8_value_type_tag(self.raw) {
    0 => Undefined
    1 => Null
    2 => Boolean
    3 => Number
    4 => BigInt
    5 => String
    6 => Symbol
    7 => Object
    8 => Array
    9 => Function
    10 => Uint8Array
    _ => Undefined
  }
}

///|
/// Convert this `V8Value` to a MoonBit `String` inside `ctx` via UTF-16 direct copy.
pub fn V8Value::to_string(
  self : V8Value,
  ctx : Context,
) -> String raise V8Error {
  let out_str = Ref("")
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_utf16(ctx.raw, self.raw, out_str, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_str.val
}

///|
/// Serialize this `V8Value` via `JSON.stringify` inside `ctx`.
pub fn V8Value::to_json(self : V8Value, ctx : Context) -> String raise V8Error {
  let out_json = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_json(ctx.raw, self.raw, out_json, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  @utf8.decode_lossy(out_json.val)
}

///|
/// Coerce this `V8Value` to a `Double` (`NumberValue`) inside `ctx`.
pub fn V8Value::to_double(
  self : V8Value,
  ctx : Context,
) -> Double raise V8Error {
  let out_num = Ref(0.0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_double(ctx.raw, self.raw, out_num, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_num.val
}

///|
/// Coerce this `V8Value` to an `Int32` (`Int32Value`) inside `ctx`.
/// Optional `timeout_ms` guards against malicious `valueOf`/`toPrimitive` hooks.
pub fn V8Value::to_int32(
  self : V8Value,
  ctx : Context,
  timeout_ms? : Int32,
) -> Int32 raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_num = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_int32(ctx.raw, self.raw, t_ms, out_num, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_num.val
}

///|
/// Read property `key` from this JS `Object` inside `ctx`.
/// Optional `timeout_ms` guards against infinite-loop getters or Proxy traps.
pub fn V8Value::get_property(
  self : V8Value,
  ctx : Context,
  key : String,
  timeout_ms? : Int32,
) -> V8Value raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_get_property(
    ctx.raw,
    self.raw,
    key,
    t_ms,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Set property `key` to `val` on this JS `Object` inside `ctx`.
/// Optional `timeout_ms` guards against infinite-loop setters or Proxy traps.
pub fn V8Value::set_property(
  self : V8Value,
  ctx : Context,
  key : String,
  val : V8Value,
  timeout_ms? : Int32,
) -> Unit raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_err = Ref(b"")
  let status = mbt_v8_value_set_property(
    ctx.raw,
    self.raw,
    key,
    val.raw,
    t_ms,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Delete property `key` from this JS `Object` inside `ctx`, returning whether
/// the deletion succeeded.
/// Optional `timeout_ms` guards against infinite-loop Proxy `deleteProperty` traps.
pub fn V8Value::delete_property(
  self : V8Value,
  ctx : Context,
  key : String,
  timeout_ms? : Int32,
) -> Bool raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_deleted = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_delete_property(
    ctx.raw,
    self.raw,
    key,
    t_ms,
    out_deleted,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_deleted.val != 0
}

///|
/// Read element at non-negative integer `index` from this JS `Object`/`Array`.
/// Optional `timeout_ms` guards against infinite-loop getters or Proxy traps.
pub fn V8Value::get_index(
  self : V8Value,
  ctx : Context,
  index : Int32,
  timeout_ms? : Int32,
) -> V8Value raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_get_index(
    ctx.raw,
    self.raw,
    index,
    t_ms,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Set element at non-negative integer `index` to `val` on this JS `Object`/`Array`.
/// Optional `timeout_ms` guards against infinite-loop setters or Proxy traps.
pub fn V8Value::set_index(
  self : V8Value,
  ctx : Context,
  index : Int32,
  val : V8Value,
  timeout_ms? : Int32,
) -> Unit raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_err = Ref(b"")
  let status = mbt_v8_value_set_index(
    ctx.raw,
    self.raw,
    index,
    val.raw,
    t_ms,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Return the length of this JS `Array` inside `ctx`.
/// Raises `InvalidArgument` if `self` is not a JS `Array`.
pub fn V8Value::array_length(
  self : V8Value,
  ctx : Context,
) -> Int32 raise V8Error {
  let out_len = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_array_length(ctx.raw, self.raw, out_len, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_len.val
}

///|
/// Invoke this JS `Function` inside `ctx` with `this` bound to `recv` and
/// arguments `args`. Optional `timeout_ms` enforces a synchronous watchdog.
pub fn V8Value::call(
  self : V8Value,
  ctx : Context,
  recv : V8Value,
  args : Array[V8Value],
  timeout_ms? : Int32,
) -> V8Value raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let raw_args : FixedArray[RawValue] = FixedArray::makei(args.length(), i => {
    args[i].raw
  })
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_call(
    ctx.raw,
    self.raw,
    recv.raw,
    raw_args,
    t_ms,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Coerce this `V8Value` to a `Bool` (`BooleanValue`) inside `ctx`.
pub fn V8Value::to_bool(self : V8Value, ctx : Context) -> Bool raise V8Error {
  let out_flag = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_bool(ctx.raw, self.raw, out_flag, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_flag.val != 0
}

///|
/// Copy raw bytes from a `Uint8Array`, `ArrayBufferView`, `ArrayBuffer`, or UTF-8 `String`.
pub fn V8Value::to_bytes(self : V8Value, ctx : Context) -> Bytes raise V8Error {
  let out_bytes = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_bytes(ctx.raw, self.raw, out_bytes, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_bytes.val
}

///|
/// Share the underlying `v8::BackingStore` of a JS `Uint8Array`,
/// `ArrayBufferView`, or `ArrayBuffer` as a zero-copy `V8Buffer` handle.
pub fn V8Value::to_buffer(
  self : V8Value,
  ctx : Context,
) -> V8Buffer raise V8Error {
  let out_buf = Ref(mbt_v8_buffer_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_to_buffer(ctx.raw, self.raw, out_buf, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_buf.val, }
}

///|
/// Return the global object (`globalThis`) of `self` as a `V8Value`.
/// Useful for cross-realm access across multiple `Context`s in the same `Isolate`.
pub fn Context::global_object(self : Context) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_global_object(self.raw, out_val, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Safely detach a non-shared, detachable JavaScript `ArrayBuffer` (`value`)
/// belonging to the same `Isolate` as `self`. Raises `InvalidArgument` for
/// non-`ArrayBuffer`, `SharedArrayBuffer`, or non-detachable buffers.
pub fn Context::detach_array_buffer(
  self : Context,
  value : V8Value,
) -> Unit raise V8Error {
  let out_err = Ref(b"")
  let status = mbt_v8_context_detach_array_buffer(self.raw, value.raw, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Deterministically release this `V8Value` handle and decrement its owning
/// `Isolate`'s reference count (idempotent).
pub fn V8Value::dispose(self : V8Value) -> Unit {
  mbt_v8_value_dispose(self.raw)
}
