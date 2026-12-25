///|
priv struct EsmResolverEntry {
  resolve : (String, String) -> (String, Bytes) raise V8Error
}

///|
let esm_resolver_registry : Map[Int32, EsmResolverEntry] = Map([])

///|
let next_esm_resolver_slot : Ref[Int32] = Ref(1)

///|
let esm_resolver_installed : Ref[Bool] = Ref(false)

///|
fn alloc_esm_resolver_slot() -> Int32 {
  let mut id = next_esm_resolver_slot.val
  if id <= 0 {
    id = 1
  }
  while esm_resolver_registry.contains(id) {
    id = if id == 2147483647 { 1 } else { id + 1 }
  }
  next_esm_resolver_slot.val = if id == 2147483647 { 1 } else { id + 1 }
  id
}

///|
fn is_ts_specifier(specifier : String) -> Bool {
  specifier.has_suffix(".ts") ||
  specifier.has_suffix(".mts") ||
  specifier.has_suffix(".cts")
}

///|
fn write_u32_le_arr(
  arr : FixedArray[Byte],
  offset : Int32,
  val : UInt32,
) -> Unit {
  arr[offset] = (val & 0xFFU).to_byte()
  arr[offset + 1] = ((val >> 8) & 0xFFU).to_byte()
  arr[offset + 2] = ((val >> 16) & 0xFFU).to_byte()
  arr[offset + 3] = ((val >> 24) & 0xFFU).to_byte()
}

///|
fn encode_esm_ok_reply(resolved_id : Bytes, source_utf8 : Bytes) -> Bytes {
  let id_len = resolved_id.length()
  let src_len = source_utf8.length()
  let total = 1 + 4 + id_len + 4 + src_len
  let arr = FixedArray::make(total, b'\x00')
  arr[0] = b'\x00'
  write_u32_le_arr(arr, 1, id_len.reinterpret_as_uint())
  for i in 0..<id_len {
    arr[5 + i] = resolved_id[i]
  }
  let src_off = 5 + id_len
  write_u32_le_arr(arr, src_off, src_len.reinterpret_as_uint())
  for i in 0..<src_len {
    arr[src_off + 4 + i] = source_utf8[i]
  }
  Bytes::from_array(arr)
}

///|
fn encode_esm_err_reply(
  status : Int32,
  line : Int32,
  column : Int32,
  message : String,
) -> Bytes {
  let msg_utf8 = @utf8.encode(message)
  let msg_len = msg_utf8.length()
  let total = 1 + 4 + 4 + 4 + 4 + msg_len
  let arr = FixedArray::make(total, b'\x00')
  arr[0] = b'\x01'
  write_u32_le_arr(arr, 1, status.reinterpret_as_uint())
  write_u32_le_arr(arr, 5, line.reinterpret_as_uint())
  write_u32_le_arr(arr, 9, column.reinterpret_as_uint())
  write_u32_le_arr(arr, 13, msg_len.reinterpret_as_uint())
  for i in 0..<msg_len {
    arr[17 + i] = msg_utf8[i]
  }
  Bytes::from_array(arr)
}

///|
fn encode_v8_error_for_esm(err : V8Error) -> Bytes {
  match err {
    SyntaxError(message~, line~, column~, ..) =>
      encode_esm_err_reply(1, line, column, message)
    RuntimeError(message~, line~, column~, ..) =>
      encode_esm_err_reply(2, line, column, message)
    IsolateDisposed(message~) => encode_esm_err_reply(3, -1, -1, message)
    InvalidArgument(message~) => encode_esm_err_reply(4, -1, -1, message)
    CodeCacheRejected(message~) => encode_esm_err_reply(5, -1, -1, message)
    ModuleError(message~, line~, column~, ..) =>
      encode_esm_err_reply(6, line, column, message)
    TypeScriptError(message~, line~, column~) =>
      encode_esm_err_reply(8, line, column, message)
    ExecutionTerminated(message~) => encode_esm_err_reply(9, -1, -1, message)
    OutOfMemory(message~) => encode_esm_err_reply(10, -1, -1, message)
    InternalError(message~) => encode_esm_err_reply(7, -1, -1, message)
  }
}

///|
fn esm_resolve_trampoline(
  _isolate_id : Int32,
  slot_id : Int32,
  referrer_utf8 : Bytes,
  specifier_utf8 : Bytes,
) -> Bytes {
  match esm_resolver_registry.get(slot_id) {
    None =>
      encode_esm_err_reply(6, -1, -1, "ESM resolver slot \{slot_id} not found")
    Some(entry) => {
      let referrer = @utf8.decode_lossy(referrer_utf8)
      let specifier = @utf8.decode_lossy(specifier_utf8)
      try (entry.resolve)(referrer, specifier) catch {
        err => encode_v8_error_for_esm(err)
      } noraise {
        (resolved_id, raw_source) => {
          let js_source = if is_ts_specifier(resolved_id) {
            strip_ts_utf8_or_raise(raw_source) catch {
              err => return encode_v8_error_for_esm(err)
            }
          } else {
            raw_source
          }
          encode_esm_ok_reply(@utf8.encode(resolved_id), js_source)
        }
      }
    }
  }
}

///|
fn ensure_esm_resolver() -> Unit {
  if !esm_resolver_installed.val {
    esm_resolver_installed.val = true
    mbt_v8_set_esm_resolver(fn(iso_id, slot_id, referrer, specifier) {
      esm_resolve_trampoline(iso_id, slot_id, referrer, specifier)
    })
  }
}

///|
/// Compile, instantiate, and evaluate an ECMAScript module graph inside `self`.
///
/// - `resolve(referrer_specifier, requested_specifier)` returns
///   `(resolved_id, source_utf8)`.
/// - Any entry or resolved module ending in `.ts` / `.mts` / `.cts` is
///   automatically stripped via `unmbt/ts-strip` with 1:1 line-number
///   preservation before compilation by V8.
/// - Returns the stringified `default` export if present, else the completion
///   value or JSON of named exports.
pub fn Context::eval_esm(
  self : Context,
  entry_specifier : String,
  entry_source : Bytes,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
  timeout_ms? : Int32,
) -> String raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  ensure_esm_resolver()
  let entry_js = if is_ts_specifier(entry_specifier) {
    strip_ts_utf8_or_raise(entry_source)
  } else {
    entry_source
  }

  let slot_id = alloc_esm_resolver_slot()
  esm_resolver_registry[slot_id] = { resolve, }
  defer esm_resolver_registry.remove(slot_id)

  let out_result = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_esm(
    self.raw,
    @utf8.encode(entry_specifier),
    entry_js,
    slot_id,
    t_ms,
    out_result,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  @utf8.decode_lossy(out_result.val)
}

///|
fn Context::eval_esm_start_with_resolver(
  self : Context,
  entry_specifier : String,
  entry_js : Bytes,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
  timeout_ms : Int32,
) -> (V8Value, V8Value) raise V8Error {
  let slot_id = alloc_esm_resolver_slot()
  esm_resolver_registry[slot_id] = { resolve, }
  defer esm_resolver_registry.remove(slot_id)

  let out_eval = Ref(mbt_v8_value_placeholder())
  let out_ns = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_esm_start(
    self.raw,
    @utf8.encode(entry_specifier),
    entry_js,
    slot_id,
    timeout_ms,
    out_eval,
    out_ns,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  ({ raw: out_eval.val, }, { raw: out_ns.val, })
}

///|
/// Compile, instantiate, and asynchronously evaluate an ECMAScript module graph
/// (including top-level `await`, `Promise`, `setTimeout`, `setInterval`, and
/// `.ts` / `.mts` / `.cts` modules) driven by `moonbitlang/core/async`.
/// Optional `timeout_ms` bounds both synchronous JS turns and async waits.
pub async fn Context::eval_esm_async(
  self : Context,
  entry_specifier : String,
  entry_source : Bytes,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
  timeout_ms? : Int32,
) -> String raise V8Error {
  ensure_esm_resolver()
  let entry_js = if is_ts_specifier(entry_specifier) {
    strip_ts_utf8_or_raise(entry_source)
  } else {
    entry_source
  }

  self.run_serialized_async(timeout_ms, deadline => {
    let start_budget = remaining_budget_ms(deadline)
    let (eval_val, ns_val) = self.eval_esm_start_with_resolver(
      entry_specifier, entry_js, resolve, start_budget,
    )
    defer {
      eval_val.dispose()
      ns_val.dispose()
    }

    self.drive_promise_until_settled(eval_val, deadline)

    let out_str = Ref("")
    let out_ext_err = Ref(b"")
    let ext_status = mbt_v8_esm_extract_result_utf16(
      self.raw,
      eval_val.raw,
      ns_val.raw,
      remaining_budget_ms(deadline),
      out_str,
      out_ext_err,
    )
    if ext_status != 0 {
      raise v8_error_from_status(ext_status, out_ext_err.val)
    }
    out_str.val
  })
}
