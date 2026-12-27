///|
priv enum HostFnEntry {
  Plain((Array[String]) -> String raise V8Error)
  WithCtx((Context, Array[String]) -> String raise V8Error)
  ValueFn((Context, Array[V8Value]) -> V8Value raise V8Error)
  Tombstone
}

///|
/// Per-context slot table holding MoonBit host callbacks.
/// V8 only ever sees integer `(context_id, slot_id)` — zero MoonBit GC pointers
/// cross into V8's heap. Slots are reclaimed in O(1) on `Context::dispose`
/// (or its GC finalizer) as well as on `Isolate::dispose`.
let host_registry : Map[Int32, Array[HostFnEntry]] = Map([])

///|
/// Maps isolate_id -> set of live context_ids that registered host functions,
/// paired with reverse lookup `context_to_isolate` for O(1) cleanup without
/// unbounded array growth on long-lived Isolates.
let isolate_context_map : Map[Int32, Map[Int32, Unit]] = Map([])

///|
let context_to_isolate : Map[Int32, Int32] = Map([])

///|
let host_dispatcher_installed : Ref[Bool] = Ref(false)

///|
fn encode_host_reply(tag : Byte, payload_utf8 : Bytes) -> Bytes {
  let len = payload_utf8.length()
  let arr = FixedArray::make(len + 1, b'\x00')
  arr[0] = tag
  for i in 0..<len {
    arr[i + 1] = payload_utf8[i]
  }
  Bytes::from_array(arr)
}

///|
fn decode_host_args(args_encoded : Bytes) -> Array[String] {
  let len = args_encoded.length()
  if len < 4 {
    return []
  }
  let argc = read_u32_le(args_encoded, 0).reinterpret_as_int()
  if argc <= 0 {
    return []
  }
  let args : Array[String] = []
  let mut cursor = 4
  for _ in 0..<argc {
    if cursor > len - 4 {
      break
    }
    let arg_len = read_u32_le(args_encoded, cursor).reinterpret_as_int()
    cursor += 4
    if arg_len < 0 || arg_len > len - cursor {
      break
    }
    args.push(@utf8.decode_lossy(args_encoded[cursor:cursor + arg_len]))
    cursor += arg_len
  }
  args
}

///|
fn borrow_current_host_context() -> Context? {
  let out_ctx = Ref(mbt_v8_context_placeholder())
  let out_iso_id = Ref(0)
  let out_ctx_id = Ref(0)
  let status = mbt_v8_host_current_context(out_ctx, out_iso_id, out_ctx_id)
  if status != 0 {
    return None
  }
  Some({
    raw: out_ctx.val,
    isolate: None,
    isolate_id: out_iso_id.val,
    id: out_ctx_id.val,
  })
}

///|
fn host_dispatch_trampoline(
  context_id : Int32,
  slot_id : Int32,
  args_encoded : Bytes,
) -> Bytes {
  let entry = match host_registry.get(context_id) {
    Some(slots) =>
      if slot_id >= 0 && slot_id < slots.length() {
        Some(slots[slot_id])
      } else {
        None
      }
    None => None
  }
  match entry {
    None =>
      encode_host_reply(
        b'\x01',
        @utf8.encode(
          "Host callback slot \{slot_id} not found for context \{context_id}",
        ),
      )
    Some(Plain(handler)) => {
      let args = decode_host_args(args_encoded)
      try handler(args) catch {
        err => encode_host_reply(b'\x01', @utf8.encode("\{err}"))
      } noraise {
        res => encode_host_reply(b'\x00', @utf8.encode(res))
      }
    }
    Some(WithCtx(handler)) =>
      match borrow_current_host_context() {
        None =>
          encode_host_reply(b'\x01', @utf8.encode("Context has been disposed"))
        Some(ctx) => {
          let args = decode_host_args(args_encoded)
          try handler(ctx, args) catch {
            err => encode_host_reply(b'\x01', @utf8.encode("\{err}"))
          } noraise {
            res => encode_host_reply(b'\x00', @utf8.encode(res))
          }
        }
      }
    Some(ValueFn(_)) =>
      encode_host_reply(
        b'\x01',
        @utf8.encode("Host callback slot kind mismatch"),
      )
    Some(Tombstone) =>
      encode_host_reply(
        b'\x01',
        @utf8.encode(
          "Host callback slot \{slot_id} not found for context \{context_id}",
        ),
      )
  }
}

///|
fn value_host_dispatch_trampoline(
  context_id : Int32,
  slot_id : Int32,
  argc : Int32,
) -> Unit {
  let entry = match host_registry.get(context_id) {
    Some(slots) =>
      if slot_id >= 0 && slot_id < slots.length() {
        Some(slots[slot_id])
      } else {
        None
      }
    None => None
  }
  match entry {
    Some(ValueFn(handler)) =>
      match borrow_current_host_context() {
        None =>
          mbt_v8_host_set_return_error(
            @utf8.encode("Context has been disposed"),
          )
        Some(ctx) => {
          let args : Array[V8Value] = []
          for i in 0..<argc {
            let out_val = Ref(mbt_v8_value_placeholder())
            if mbt_v8_host_get_arg_value(i, out_val) != 0 {
              mbt_v8_host_set_return_error(
                @utf8.encode("Failed to read host callback argument \{i}"),
              )
              return
            }
            args.push({ raw: out_val.val, })
          }
          try handler(ctx, args) catch {
            err => mbt_v8_host_set_return_error(@utf8.encode("\{err}"))
          } noraise {
            ret => ignore(mbt_v8_host_set_return_value(ret.raw))
          }
        }
      }
    _ =>
      mbt_v8_host_set_return_error(
        @utf8.encode(
          "Value host callback slot \{slot_id} not found for context \{context_id}",
        ),
      )
  }
}

///|
/// Clean up empty host callback slots after a failed first `register_*` call
/// without removing a still-live Context from `active_context_ids` or
/// `context_async_locks` (H4 fix).
fn host_cleanup_empty_slots(context_id : Int32) -> Unit {
  let kept = host_registry.get(context_id)
  if kept is Some(_) {
    host_registry.remove(context_id)
  }
  // H1 fix: only unlink context from isolate_context_map when no persistent
  // module resolver is still attached to this context.
  if !context_module_resolver_slot.contains(context_id) {
    match context_to_isolate.get(context_id) {
      Some(iso_id) => {
        context_to_isolate.remove(context_id)
        if isolate_context_map.get(iso_id) is Some(ctx_set) {
          ctx_set.remove(context_id)
          if ctx_set.is_empty() {
            isolate_context_map.remove(iso_id)
          }
        }
      }
      None => ()
    }
  }
  ignore(kept)
}

///|
fn host_cleanup_context(context_id : Int32) -> Unit {
  let kept_resolver = take_context_module_resolver(context_id)
  host_cleanup_empty_slots(context_id)
  active_context_ids.remove(context_id)
  context_async_locks.remove(context_id)
  ignore(kept_resolver)
}

///|
fn host_cleanup_isolate(isolate_id : Int32) -> Unit {
  let kept : Array[Array[HostFnEntry]] = []
  let kept_resolvers : Array[EsmResolverEntry] = []
  active_isolate_ids.remove(isolate_id)
  match isolate_context_map.get(isolate_id) {
    Some(ctx_set) => {
      let ctx_ids : Array[Int32] = []
      for ctx_id, _ in ctx_set {
        ctx_ids.push(ctx_id)
      }
      isolate_context_map.remove(isolate_id)
      for ctx_id in ctx_ids {
        if host_registry.get(ctx_id) is Some(entries) {
          kept.push(entries)
          host_registry.remove(ctx_id)
        }
        if take_context_module_resolver(ctx_id) is Some(entry) {
          kept_resolvers.push(entry)
        }
        context_to_isolate.remove(ctx_id)
        context_async_locks.remove(ctx_id)
      }
    }
    None => ()
  }
  // Drop retained closures only after all registry maps are fully consistent.
  kept.clear()
  kept_resolvers.clear()
}

///|
fn ensure_host_dispatcher() -> Unit {
  if !host_dispatcher_installed.val {
    host_dispatcher_installed.val = true
    mbt_v8_set_host_dispatcher(fn(context_id, slot_id, args_encoded) {
      host_dispatch_trampoline(context_id, slot_id, args_encoded)
    })
    mbt_v8_set_value_host_dispatcher(fn(context_id, slot_id, argc) {
      value_host_dispatch_trampoline(context_id, slot_id, argc)
    })
    mbt_v8_set_isolate_cleanup(fn(isolate_id) {
      host_cleanup_isolate(isolate_id)
    })
    mbt_v8_set_context_cleanup(fn(context_id) {
      host_cleanup_context(context_id)
    })
  }
}

///|
fn Context::alloc_host_slot(
  self : Context,
  entry : HostFnEntry,
) -> (Int32, Array[HostFnEntry]) {
  ensure_host_dispatcher()
  let ctx_id = self.id
  let iso_id = self.isolate_id
  let slots = match host_registry.get(ctx_id) {
    Some(arr) => arr
    None => {
      let arr : Array[HostFnEntry] = []
      host_registry[ctx_id] = arr
      context_to_isolate[ctx_id] = iso_id
      let ctx_set = match isolate_context_map.get(iso_id) {
        Some(set) => set
        None => {
          let set : Map[Int32, Unit] = Map([])
          isolate_context_map[iso_id] = set
          set
        }
      }
      ctx_set[ctx_id] = ()
      arr
    }
  }
  let slot_id = slots.length()
  slots.push(entry)
  (slot_id, slots)
}

///|
/// Roll back a specific `slot_id` safely even if a re-entrant JS setter
/// registered additional slots (or disposed the context) before this call
/// failed.
fn rollback_host_slot(
  context_id : Int32,
  slot_id : Int32,
  slots : Array[HostFnEntry],
) -> Unit {
  if slot_id >= 0 && slot_id < slots.length() {
    if slot_id == slots.length() - 1 {
      ignore(slots.pop())
    } else {
      slots[slot_id] = Tombstone
    }
  }
  while !slots.is_empty() && slots[slots.length() - 1] is Tombstone {
    ignore(slots.pop())
  }
  if slots.is_empty() && host_registry.contains(context_id) {
    host_cleanup_empty_slots(context_id)
  }
}

///|
/// Register a MoonBit host function on `globalThis[name]` of this `Context`.
/// Supports re-entrant `ctx.eval_js(...)` calls and propagating `V8Error` back
/// into JavaScript as a catchable `Error`.
///
/// Lifecycle note: if `handler` captures `self` (`Context`) or its `Isolate`,
/// the global callback registry holds a strong reference until `ctx.dispose()`
/// or `iso.dispose()` is called. Prefer `Context::register_ctx_fn` or scoped
/// `Context::with_new` / `Isolate::with_new` to avoid retention cycles.
pub fn Context::register_fn(
  self : Context,
  name : String,
  handler : (Array[String]) -> String raise V8Error,
) -> Unit raise V8Error {
  let (slot_id, slots) = self.alloc_host_slot(Plain(handler))
  let out_err = Ref(b"")
  let status = mbt_v8_context_register_fn(
    self.raw,
    @utf8.encode(name),
    slot_id,
    out_err,
  )
  if status != 0 {
    rollback_host_slot(self.id, slot_id, slots)
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Register a MoonBit host function whose first argument receives a borrowed
/// `Context` view at call time instead of capturing `self` in the closure.
///
/// Because `handler` does not need to capture `self`, forgetting `.dispose()`
/// cannot create a root-anchoring reference cycle — GC finalizers reclaim the
/// `Context`, `Isolate`, and host callback slots automatically.
pub fn Context::register_ctx_fn(
  self : Context,
  name : String,
  handler : (Context, Array[String]) -> String raise V8Error,
) -> Unit raise V8Error {
  let (slot_id, slots) = self.alloc_host_slot(WithCtx(handler))
  let out_err = Ref(b"")
  let status = mbt_v8_context_register_fn(
    self.raw,
    @utf8.encode(name),
    slot_id,
    out_err,
  )
  if status != 0 {
    rollback_host_slot(self.id, slot_id, slots)
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Register a strongly-typed MoonBit host function receiving raw `V8Value`
/// arguments and returning a `V8Value` (zero stringification overhead).
///
/// Works seamlessly with `V8Value::to_double`, `V8Value::to_json`,
/// `V8Value::to_buffer` (zero-copy binary access), and `Context::new_*`
/// primitive constructors. Receives a borrowed `Context` view as the first
/// argument so closures never need to capture `self`.
pub fn Context::register_value_fn(
  self : Context,
  name : String,
  handler : (Context, Array[V8Value]) -> V8Value raise V8Error,
) -> Unit raise V8Error {
  let (slot_id, slots) = self.alloc_host_slot(ValueFn(handler))
  let out_err = Ref(b"")
  let status = mbt_v8_context_register_value_fn(
    self.raw,
    @utf8.encode(name),
    slot_id,
    out_err,
  )
  if status != 0 {
    rollback_host_slot(self.id, slot_id, slots)
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Create a standalone strongly-typed JS `Function` `V8Value` backed by a
/// MoonBit handler without attaching it to `globalThis`.
///
/// The returned `V8Value` can be attached to private host objects via
/// `V8Value::set_property` or passed directly as a callback argument.
///
/// Lifecycle note: each call allocates a slot in the `Context`'s host callback
/// table that remains retained until `ctx.dispose()` or `iso.dispose()` is
/// called (even if the returned JS `Function` is garbage-collected earlier).
/// Create reusable host functions during context bootstrap rather than
/// allocating unboundedly per request on long-lived contexts.
pub fn Context::new_value_fn(
  self : Context,
  name~ : String = "",
  handler : (Context, Array[V8Value]) -> V8Value raise V8Error,
) -> V8Value raise V8Error {
  let (slot_id, slots) = self.alloc_host_slot(ValueFn(handler))
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_context_new_value_fn(
    self.raw,
    @utf8.encode(name),
    slot_id,
    out_val,
    out_err,
  )
  if status != 0 {
    rollback_host_slot(self.id, slot_id, slots)
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}
