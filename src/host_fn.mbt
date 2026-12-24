///|
priv struct HostFnEntry {
  handler : (Array[String]) -> String raise V8Error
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
    Some(e) => {
      let args = decode_host_args(args_encoded)
      try (e.handler)(args) catch {
        err => encode_host_reply(b'\x01', @utf8.encode("\{err}"))
      } noraise {
        res => encode_host_reply(b'\x00', @utf8.encode(res))
      }
    }
  }
}

///|
fn host_cleanup_context(context_id : Int32) -> Unit {
  // Retain removed entries in a local binding until ALL map mutations finish.
  // Otherwise deterministic RC could drop a closure capturing `Context` or
  // `Isolate` mid-way through `Map::remove` and re-enter cleanup on a
  // half-mutated Map!
  let kept = host_registry.get(context_id)
  if kept is Some(_) {
    host_registry.remove(context_id)
  }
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
  ignore(kept)
}

///|
fn host_cleanup_isolate(isolate_id : Int32) -> Unit {
  let kept : Array[Array[HostFnEntry]] = []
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
        context_to_isolate.remove(ctx_id)
      }
    }
    None => ()
  }
  // Drop retained closures only after all registry maps are fully consistent.
  kept.clear()
}

///|
fn ensure_host_dispatcher() -> Unit {
  if !host_dispatcher_installed.val {
    host_dispatcher_installed.val = true
    mbt_v8_set_host_dispatcher(fn(context_id, slot_id, args_encoded) {
      host_dispatch_trampoline(context_id, slot_id, args_encoded)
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
/// Register a MoonBit host function on `globalThis[name]` of this `Context`.
/// Supports re-entrant `ctx.eval_js(...)` calls and propagating `V8Error` back
/// into JavaScript as a catchable `Error`.
pub fn Context::register_fn(
  self : Context,
  name : String,
  handler : (Array[String]) -> String raise V8Error,
) -> Unit raise V8Error {
  ensure_host_dispatcher()
  let ctx_id = self.id
  let iso_id = self.isolate.id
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
  slots.push({ handler, })

  let out_err = Ref(b"")
  let status = mbt_v8_context_register_fn(
    self.raw,
    @utf8.encode(name),
    slot_id,
    out_err,
  )
  if status != 0 {
    ignore(slots.pop())
    if slots.is_empty() {
      host_cleanup_context(ctx_id)
    }
    raise v8_error_from_status(status, out_err.val)
  }
}
