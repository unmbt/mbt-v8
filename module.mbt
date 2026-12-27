///|
priv enum EsmResolverEntry {
  Plain((String, String) -> (String, Bytes) raise V8Error)
  Cached((String, String) -> (String, Bytes, Bytes?) raise V8Error)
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
fn encode_esm_ok_cached_reply(
  resolved_id : Bytes,
  source_utf8 : Bytes,
  cache_bytes : Bytes,
) -> Bytes {
  let id_len = resolved_id.length()
  let src_len = source_utf8.length()
  let cache_len = cache_bytes.length()
  let total = 1 + 4 + id_len + 4 + src_len + 4 + cache_len
  let arr = FixedArray::make(total, b'\x00')
  arr[0] = b'\x02'
  write_u32_le_arr(arr, 1, id_len.reinterpret_as_uint())
  for i in 0..<id_len {
    arr[5 + i] = resolved_id[i]
  }
  let src_off = 5 + id_len
  write_u32_le_arr(arr, src_off, src_len.reinterpret_as_uint())
  for i in 0..<src_len {
    arr[src_off + 4 + i] = source_utf8[i]
  }
  let cache_off = src_off + 4 + src_len
  write_u32_le_arr(arr, cache_off, cache_len.reinterpret_as_uint())
  for i in 0..<cache_len {
    arr[cache_off + 4 + i] = cache_bytes[i]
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
    Some(Plain(resolve)) => {
      let referrer = @utf8.decode_lossy(referrer_utf8)
      let specifier = @utf8.decode_lossy(specifier_utf8)
      try resolve(referrer, specifier) catch {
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
    Some(Cached(resolve)) => {
      let referrer = @utf8.decode_lossy(referrer_utf8)
      let specifier = @utf8.decode_lossy(specifier_utf8)
      try resolve(referrer, specifier) catch {
        err => encode_v8_error_for_esm(err)
      } noraise {
        (resolved_id, raw_source, cache_opt) => {
          let js_source = if is_ts_specifier(resolved_id) {
            strip_ts_utf8_or_raise(raw_source) catch {
              err => return encode_v8_error_for_esm(err)
            }
          } else {
            raw_source
          }
          match cache_opt {
            Some(cache_bytes) =>
              encode_esm_ok_cached_reply(
                @utf8.encode(resolved_id),
                js_source,
                cache_bytes,
              )
            None => encode_esm_ok_reply(@utf8.encode(resolved_id), js_source)
          }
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
let context_module_resolver_slot : Map[Int32, Int32] = Map([])

///|
fn take_context_module_resolver(context_id : Int32) -> EsmResolverEntry? {
  if context_module_resolver_slot.get(context_id) is Some(slot_id) {
    context_module_resolver_slot.remove(context_id)
    let entry = esm_resolver_registry.get(slot_id)
    esm_resolver_registry.remove(slot_id)
    entry
  } else {
    None
  }
}

///|
fn cleanup_context_module_resolver(context_id : Int32) -> Unit {
  ignore(take_context_module_resolver(context_id))
}

///|
/// Register a persistent per-`Context` module resolver used by dynamic
/// `import()` expressions (and `import.meta.url`).
///
/// Modules resolved with `.ts` / `.mts` / `.cts` specifiers are automatically
/// type-stripped via `unmbt/ts-strip`. The resolver closure is reclaimed in
/// O(1) when `clear_module_resolver()`, `Context::dispose()`, or
/// `Isolate::dispose()` is called.
pub fn Context::set_module_resolver(
  self : Context,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
) -> Unit raise V8Error {
  ensure_host_dispatcher()
  ensure_esm_resolver()
  let slot_id = alloc_esm_resolver_slot()
  esm_resolver_registry[slot_id] = Plain(resolve)

  let out_err = Ref(b"")
  let status = mbt_v8_context_set_module_resolver(self.raw, slot_id, out_err)
  if status != 0 {
    esm_resolver_registry.remove(slot_id)
    raise v8_error_from_status(status, out_err.val)
  }

  let prev_slot = context_module_resolver_slot.get(self.id)
  context_module_resolver_slot[self.id] = slot_id
  // Track context under isolate so Isolate::dispose() also frees this closure.
  let iso_id = self.isolate_id
  context_to_isolate[self.id] = iso_id
  match isolate_context_map.get(iso_id) {
    Some(set) => set[self.id] = ()
    None => {
      let set : Map[Int32, Unit] = Map([])
      set[self.id] = ()
      isolate_context_map[iso_id] = set
    }
  }
  if prev_slot is Some(old_id) {
    esm_resolver_registry.remove(old_id)
  }
}

///|
/// Remove any persistent module resolver attached to `self` and clear its
/// dynamic module cache.
pub fn Context::clear_module_resolver(self : Context) -> Unit {
  let out_err = Ref(b"")
  let status = mbt_v8_context_set_module_resolver(self.raw, 0, out_err)
  if status == 0 {
    cleanup_context_module_resolver(self.id)
    if !host_registry.contains(self.id) {
      host_cleanup_empty_slots(self.id)
    }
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
  esm_resolver_registry[slot_id] = Plain(resolve)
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
fn Context::eval_esm_start_with_slot(
  self : Context,
  entry_specifier : String,
  entry_js : Bytes,
  slot_id : Int32,
  timeout_ms : Int32,
  persist_mode~ : Int32 = 1,
) -> (V8Value, V8Value) raise V8Error {
  let out_eval = Ref(mbt_v8_value_placeholder())
  let out_ns = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_esm_start(
    self.raw,
    @utf8.encode(entry_specifier),
    entry_js,
    slot_id,
    timeout_ms,
    persist_mode,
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
/// Compile, instantiate, and start evaluating an ECMAScript module graph inside
/// `self`, returning `(eval_result, namespace_obj)` as `V8Value` handles.
///
/// - `eval_result` is V8's module evaluation result (a `Promise` in modern V8;
///   pair with `Context::perform_microtask_checkpoint`, `V8Value::promise_state`,
///   and `V8Value::promise_result` to drive and verify settlement).
/// - `namespace_obj` is the ES module namespace object (use `get_property` to
///   read `default` or named exports).
/// - Any entry or resolved module ending in `.ts` / `.mts` / `.cts` is
///   automatically type-stripped via `unmbt/ts-strip` with 1:1 line numbers.
/// - When `persist_modules = true` (default), synchronously fulfilled modules
///   are committed to this `Context`'s module cache so subsequent dynamic
///   `import()` calls and later `load_esm` calls reuse the same module
///   instances (errored or pending top-level `await` modules are never cached).
/// - Resolver lifetime note: `resolve` is only active synchronously during the
///   `load_esm` call. If exported async functions or post-`await` TLA code
///   invoke dynamic `import()` after `load_esm` returns, register a persistent
///   resolver via `Context::set_module_resolver` beforehand.
pub fn Context::load_esm(
  self : Context,
  entry_specifier : String,
  entry_source : Bytes,
  resolve : (String, String) -> (String, Bytes) raise V8Error,
  timeout_ms? : Int32,
  persist_modules~ : Bool = true,
) -> (V8Value, V8Value) raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  ensure_esm_resolver()
  let entry_js = if is_ts_specifier(entry_specifier) {
    strip_ts_utf8_or_raise(entry_source)
  } else {
    entry_source
  }

  let slot_id = alloc_esm_resolver_slot()
  esm_resolver_registry[slot_id] = Plain(resolve)
  defer esm_resolver_registry.remove(slot_id)

  self.eval_esm_start_with_slot(
    entry_specifier,
    entry_js,
    slot_id,
    t_ms,
    persist_mode=if persist_modules { 2 } else { 0 },
  )
}

///|
/// Compile, instantiate, and start evaluating an ECMAScript module graph with
/// optional V8 module Code Cache blobs (produced by
/// `Isolate::compile_module_code_cache`) for both the entry module and resolved
/// dependencies.
///
/// - When `strict_cache = false` (default), an empty or rejected cache safely
///   falls back to compiling from source.
/// - When `strict_cache = true`, an explicit `Some(bytes)` cache that is empty
///   or rejected by V8 immediately raises `V8Error::CodeCacheRejected` (`None`
///   compiles from source without consuming a cache).
/// - Resolver lifetime note: `resolve` is only active synchronously during the
///   `load_esm_with_cache` call; for post-`await` or request-time dynamic
///   `import()`, register a persistent resolver via `Context::set_module_resolver`.
/// - Cache invalidation note: V8 validates source byte length rather than a
///   cryptographic source hash (`--no-code-cache-source-hash-sha256` default),
///   so callers must key code caches by content hash or build revision when
///   module source changes.
pub fn Context::load_esm_with_cache(
  self : Context,
  entry_specifier : String,
  entry_source : Bytes,
  entry_code_cache? : Bytes,
  resolve : (String, String) -> (String, Bytes, Bytes?) raise V8Error,
  timeout_ms? : Int32,
  persist_modules~ : Bool = true,
  strict_cache~ : Bool = false,
) -> (V8Value, V8Value) raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  if strict_cache {
    if entry_code_cache is Some(c) && c.is_empty() {
      raise CodeCacheRejected(message="V8 module code cache is empty")
    }
  }
  ensure_esm_resolver()
  let entry_js = if is_ts_specifier(entry_specifier) {
    strip_ts_utf8_or_raise(entry_source)
  } else {
    entry_source
  }

  let slot_id = alloc_esm_resolver_slot()
  esm_resolver_registry[slot_id] = Cached(resolve)
  defer esm_resolver_registry.remove(slot_id)

  let entry_cache = match entry_code_cache {
    Some(c) => c
    None => b""
  }
  let out_eval = Ref(mbt_v8_value_placeholder())
  let out_ns = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let persist_mode = if persist_modules { 2 } else { 0 }
  let strict_flag = if strict_cache { 1 } else { 0 }
  let status = mbt_v8_context_eval_esm_start_cached(
    self.raw,
    @utf8.encode(entry_specifier),
    entry_js,
    entry_cache,
    slot_id,
    t_ms,
    persist_mode,
    strict_flag,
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
    let slot_id = alloc_esm_resolver_slot()
    esm_resolver_registry[slot_id] = Plain(resolve)
    let prev_slot = Ref(0)
    let installed_slot = mbt_v8_context_set_active_esm_slot(
        self.raw,
        slot_id,
        prev_slot,
      ) ==
      0
    defer {
      if installed_slot {
        let _ignored = Ref(0)
        ignore(
          mbt_v8_context_set_active_esm_slot(self.raw, prev_slot.val, _ignored),
        )
      }
      esm_resolver_registry.remove(slot_id)
    }

    let start_budget = remaining_budget_ms(deadline)
    let (eval_val, ns_val) = self.eval_esm_start_with_slot(
      entry_specifier, entry_js, slot_id, start_budget,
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
