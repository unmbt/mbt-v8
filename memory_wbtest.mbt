///|
extern "c" fn mbt_v8_live_isolates() -> Int32 = "mbt_v8_live_isolates"

///|
extern "c" fn mbt_v8_live_contexts() -> Int32 = "mbt_v8_live_contexts"

///|
extern "c" fn mbt_v8_live_values() -> Int32 = "mbt_v8_live_values"

///|
extern "c" fn mbt_v8_live_buffers() -> Int32 = "mbt_v8_live_buffers"

///|
fn run_out_of_order_epoch(epoch : Int32) -> Unit raise V8Error {
  let iso = Isolate::new()
  let ctx = Context::new(iso)
  ctx.register_fn("cb", args => {
    let x = if args.length() > 0 { args[0] } else { "" }
    "ok:\{x}"
  })
  let v1 = ctx.eval_value("cb('v1-\{epoch}')")
  let v2 = ctx.eval_value("({ epoch: \{epoch} })")
  let b1 = iso.new_buffer(64)
  b1.attach_global(ctx, "buf")
  let v3 = ctx.eval_value("buf.subarray(8, 24)")
  let b2 = v3.to_buffer(ctx)
  ignore(v1.to_string(ctx))
  ignore(v2.to_json(ctx))
  ignore(b2.length())

  if epoch % 3 == 0 {
    // Out-of-order: isolate first, leave ctx/v1/v2/v3/b1/b2 for RC finalizers
    iso.dispose()
  } else if epoch % 3 == 1 {
    // Explicit in-order
    b2.dispose()
    b1.dispose()
    v3.dispose()
    v1.dispose()
    v2.dispose()
    ctx.dispose()
    iso.dispose()
  } else {
    // Completely undisposed: all cleaned up via RC finalizers
    ignore(v2.kind())
  }
}

///|
fn run_undisposed_ctx_and_value_callbacks(iter : Int32) -> Unit raise {
  // Deliberately forget BOTH ctx.dispose() and iso.dispose() while registering
  // re-entrant `register_ctx_fn` and `register_value_fn` callbacks (U3 fix).
  let iso = Isolate::new()
  let ctx = Context::new(iso)
  ctx.register_ctx_fn("reenter", (c, args) => {
    let s = if args.length() > 0 { args[0] } else { "0" }
    c.eval_js("(\{s}) + 1")
  })
  ctx.register_value_fn("doubleIt", (c, args) => {
    let n = args[0].to_double(c)
    c.new_number(n * 2.0)
  })
  assert_eq(ctx.eval_js("reenter('\{iter}')"), "\{iter + 1}")
  assert_eq(ctx.eval_js("doubleIt(\{iter})"), "\{iter * 2}")
}

///|
test "zero live V8 isolates, contexts, values, buffers, and host slots after mixed disposal" {
  let base_iso = mbt_v8_live_isolates()
  let base_ctx = mbt_v8_live_contexts()
  let base_val = mbt_v8_live_values()
  let base_buf = mbt_v8_live_buffers()
  let base_reg = host_registry.length()
  let base_iso_map = isolate_context_map.length()
  let base_ctx_iso = context_to_isolate.length()

  for epoch in 0..<60 {
    run_out_of_order_epoch(epoch)
  }

  // U3 verification: register_ctx_fn & register_value_fn leave ZERO leaks even
  // when callers forget to call ctx.dispose() and iso.dispose()!
  for i in 0..<30 {
    run_undisposed_ctx_and_value_callbacks(i)
  }

  // Also verify 100 short-lived contexts on a single long-lived Isolate reclaim all host slots in O(1)
  let shared_iso = Isolate::new()
  for i in 0..<100 {
    let c = Context::new(shared_iso)
    c.register_fn("ping", _args => "pong-\{i}")
    assert_eq(c.eval_js("ping()"), "pong-\{i}")
    if i % 2 == 0 {
      c.dispose()
    }
    // odd i reclaimed via RC finalizer
  }
  assert_eq(host_registry.length(), base_reg)
  assert_eq(isolate_context_map.length(), base_iso_map)
  assert_eq(context_to_isolate.length(), base_ctx_iso)
  shared_iso.dispose()

  assert_eq(mbt_v8_live_isolates(), base_iso)
  assert_eq(mbt_v8_live_contexts(), base_ctx)
  assert_eq(mbt_v8_live_values(), base_val)
  assert_eq(mbt_v8_live_buffers(), base_buf)
  assert_eq(host_registry.length(), base_reg)
  assert_eq(isolate_context_map.length(), base_iso_map)
  assert_eq(context_to_isolate.length(), base_ctx_iso)
}

///|
test "U7: ID allocator wraps around INT32_MAX safely and skips occupied IDs" {
  let counter : Ref[Int32] = Ref(2147483646)
  let used : Map[Int32, Unit] = Map([])
  used[1] = ()
  used[2] = ()

  let a = alloc_next_id(counter, used)
  let b = alloc_next_id(counter, used)
  let c = alloc_next_id(counter, used)
  assert_eq(a, 2147483646)
  assert_eq(b, 2147483647)
  // Must wrap to 1, skip occupied 1 & 2, and yield 3 (never 0 or negative!)
  assert_eq(c, 3)
  assert_true(used.contains(2147483646))
  assert_true(used.contains(2147483647))
  assert_true(used.contains(3))
}

///|
test "P2 §4.6 fuzz: malformed binary frames never panic in error, host-args, and ESM codecs" {
  // 1. Edge/boundary error frames: empty, short, negative msg_len, overflow msg_len, overflow stack_len
  let edge_frames : Array[Bytes] = [
    b"", b"\x01\x02\x03", b"\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF",
    b"\x01\x00\x00\x00\x02\x00\x00\x00\xFF\xFF\xFF\x7F\x00\x00\x00\x00", b"\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\xFF\xFF\xFF\x7F",
    b"\x01\x00\x00\x00\x02\x00\x00\x00\x04\x00\x00\x00test\x00\x00\x00\x80",
  ]
  for frame in edge_frames {
    let (_line, _col, _msg, _stack) = decode_error_frame(frame)
    let _args = decode_host_args(frame)
  }

  // 2. Deterministic pseudo-random fuzzing (500 mutated frames of sizes 0..64)
  let mut seed : UInt32 = 0x12345678U
  for i in 0..<500 {
    let n = i % 65
    let arr = FixedArray::make(n, b'\x00')
    for j in 0..<n {
      seed = seed * 1664525U + 1013904223U
      arr[j] = ((seed >> 24) & 0xFFU).to_byte()
    }
    let f = Bytes::from_array(arr)
    ignore(decode_error_frame(f))
    ignore(decode_host_args(f))
  }

  // 3. Round-trip verification of ESM reply encoders
  let ok_rep = encode_esm_ok_reply(b"mod.js", b"export default 1;")
  assert_eq(ok_rep[0], b'\x00')
  assert_eq(read_u32_le(ok_rep, 1), 6U)
  assert_eq(read_u32_le(ok_rep, 11), 17U)

  let err_rep = encode_v8_error_for_esm(ExecutionTerminated(message="timeout"))
  assert_eq(err_rep[0], b'\x01')
  assert_eq(read_u32_le(err_rep, 1), 9U)
  let oom_rep = encode_v8_error_for_esm(OutOfMemory(message="oom"))
  assert_eq(read_u32_le(oom_rep, 1), 10U)
}

///|
async test "Closed-loop: disposed eval_js_async leaks zero async locks & eval_esm_async timeout leaks zero slots" {
  let base_locks = context_async_locks.length()
  let base_loops = active_async_loops.length()
  let base_esm = esm_resolver_registry.length()

  // 1. Disposed Context must not re-insert into context_async_locks
  let iso1 = Isolate::new()
  let ctx1 = Context::new(iso1)
  ctx1.dispose()
  try ctx1.eval_js_async("Promise.resolve(1)") catch {
    IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed on disposed ctx, got \{other}")
  } noraise {
    v => fail("expected IsolateDisposed, got \{v}")
  }
  assert_eq(context_async_locks.length(), base_locks)
  assert_eq(active_async_loops.length(), base_loops)
  iso1.dispose()

  // 2. Disposed Isolate must not insert into context_async_locks
  let iso2 = Isolate::new()
  let ctx2 = Context::new(iso2)
  iso2.dispose()
  try ctx2.eval_js_async("Promise.resolve(2)") catch {
    IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed on disposed iso, got \{other}")
  } noraise {
    v => fail("expected IsolateDisposed, got \{v}")
  }
  assert_eq(context_async_locks.length(), base_locks)
  ctx2.dispose()

  // 3. Timed-out eval_esm_async waiting on context mutex leaves zero leaked esm_resolver_registry entries (N2)
  let iso3 = Isolate::new()
  let ctx3 = Context::new(iso3)
  defer {
    ctx3.dispose()
    iso3.dispose()
  }
  @async.with_task_group(group => {
    let hold = group.spawn(() => {
      ctx3.eval_js_async("new Promise(r => setTimeout(() => r('held'), 80))")
    })
    @async.sleep(10)
    try
      ctx3.eval_esm_async(
        "blocked.js",
        b"export default 1;",
        (_r, _q) => {
          raise ModuleError(message="none", stack="", line=-1, column=-1)
        },
        timeout_ms=20,
      )
    catch {
      ExecutionTerminated(_) => ()
      other => fail("expected ExecutionTerminated on queued ESM, got \{other}")
    } noraise {
      v => fail("expected ExecutionTerminated, got \{v}")
    }
    assert_eq(hold.wait(), "held")
  })
  assert_eq(esm_resolver_registry.length(), base_esm)
}

///|
test "H1 + M2 + M3: module resolver cleanup after failed register_fn, new_realm disposal, and disposed clear_module_resolver" {
  let base_iso = mbt_v8_live_isolates()
  let base_ctx = mbt_v8_live_contexts()
  let base_val = mbt_v8_live_values()
  let base_esm = esm_resolver_registry.length()
  let base_mod_map = context_module_resolver_slot.length()
  let base_iso_map = isolate_context_map.length()
  let base_ctx_iso = context_to_isolate.length()

  // H1: set_module_resolver + failed first register_fn must NOT unlink context from isolate_context_map
  {
    let iso = Isolate::new()
    let ctx = Context::new(iso)
    ctx.set_module_resolver((_r, _s) => ("./m.js", b"export default 1;"))
    // Make globalThis non-extensible so register_fn fails on the first registration
    ignore(ctx.eval_js("Object.preventExtensions(globalThis)"))
    try ctx.register_fn("blocked", _args => "nope") catch {
      _ => ()
    } noraise {
      _ => ()
    }
    // Disposing only iso must still reclaim ctx's module resolver slot!
    iso.dispose()
    ctx.dispose()
  }
  assert_eq(esm_resolver_registry.length(), base_esm)
  assert_eq(context_module_resolver_slot.length(), base_mod_map)
  assert_eq(isolate_context_map.length(), base_iso_map)
  assert_eq(context_to_isolate.length(), base_ctx_iso)

  // M2: Repeated new_realm() + cross-realm global access + parent dispose leaves zero live handles
  {
    let iso = Isolate::new()
    let parent = Context::new(iso)
    let children : Array[Context] = []
    for i in 0..<10 {
      let child = parent.new_realm()
      let g = child.global_object()
      ignore(child.eval_js("globalThis.id = \{i}"))
      g.dispose()
      children.push(child)
    }
    // Dispose parent BEFORE children (verifies shared Symbol token does not leak parent NativeContext)
    parent.dispose()
    for c in children {
      assert_eq(c.eval_js("typeof globalThis.id"), "number")
      c.dispose()
    }
    iso.dispose()
  }

  assert_eq(mbt_v8_live_isolates(), base_iso)
  assert_eq(mbt_v8_live_contexts(), base_ctx)
  assert_eq(mbt_v8_live_values(), base_val)
  assert_eq(esm_resolver_registry.length(), base_esm)
  assert_eq(context_module_resolver_slot.length(), base_mod_map)

  // M2-P2: new_realm() called on a borrowed Context inside register_value_fn must
  // NOT pin a separate borrowed MbtIsolateHandle after deterministic .dispose().
  let saved : Array[Context] = []
  let iso_m2 = Isolate::new()
  let parent_m2 = Context::new(iso_m2)
  parent_m2.register_value_fn("mkRealm", (inner_ctx, _args) => {
    let child = inner_ctx.new_realm()
    saved.push(child)
    child.global_object()
  })
  assert_eq(parent_m2.eval_js("typeof mkRealm()"), "object")
  for c in saved {
    c.dispose()
  }
  parent_m2.dispose()
  iso_m2.dispose()
  // `saved` is still alive in scope; live isolates & contexts must already be 0!
  assert_eq(mbt_v8_live_isolates(), base_iso)
  assert_eq(mbt_v8_live_contexts(), base_ctx)
  ignore(saved)
}

///|
test "V8-SSR-01..04: zero live isolates/contexts/values/buffers/slots across new SSR APIs" {
  let base_iso = mbt_v8_live_isolates()
  let base_ctx = mbt_v8_live_contexts()
  let base_val = mbt_v8_live_values()
  let base_buf = mbt_v8_live_buffers()
  let base_reg = host_registry.length()
  let base_esm = esm_resolver_registry.length()

  for i in 0..<20 {
    let iso = Isolate::new()
    let ctx = Context::new(iso)

    let obj = ctx.new_object()
    let arr = ctx.new_array(length=2)
    let n = ctx.new_int32(i)
    let u8 = ctx.new_uint8_array(b"hello")
    let buf = iso.buffer_from_bytes(b"world")
    let buf_val = buf.to_value(ctx)
    let host_fn = ctx.new_value_fn(name="echo", (c, args) => {
      c.new_int32(args[0].to_int32(c) + 1)
    })

    obj.set_property(ctx, "n", n)
    obj.set_property(ctx, "u8", u8)
    obj.set_property(ctx, "buf", buf_val)
    obj.set_property(ctx, "echo", host_fn)
    arr.set_index(ctx, 0, n)
    arr.set_index(ctx, 1, obj)

    let got_fn = obj.get_property(ctx, "echo")
    let ret = got_fn.call(ctx, obj, [n])
    assert_eq(ret.to_int32(ctx), i + 1)
    assert_eq(arr.array_length(ctx), 2)
    assert_eq(obj.delete_property(ctx, "u8"), true)

    let p = ctx.eval_value("Promise.resolve({ ok: 1 })")
    assert_eq(p.promise_state(ctx), Fulfilled)
    let pr = p.promise_result(ctx)
    let ok = pr.get_property(ctx, "ok")
    assert_eq(ok.to_int32(ctx), 1)

    let rej = ctx.eval_value("Promise.reject({ code: 500 })")
    let reason = rej.promise_reason(ctx)
    let code = reason.get_property(ctx, "code")
    assert_eq(code.to_int32(ctx), 500)

    let (ev, ns) = ctx.load_esm(
      "m.mjs",
      b"export const v = 9;",
      (_r, _s) => {
        raise ModuleError(message="none", stack="", line=-1, column=-1)
      },
      persist_modules=i % 2 == 0,
    )
    ctx.perform_microtask_checkpoint(timeout_ms=100)
    let v_prop = ns.get_property(ctx, "v")
    assert_eq(v_prop.to_int32(ctx), 9)

    iso.low_memory_notification()

    if i % 2 == 0 {
      v_prop.dispose()
      ev.dispose()
      ns.dispose()
      code.dispose()
      reason.dispose()
      rej.dispose()
      ok.dispose()
      pr.dispose()
      p.dispose()
      ret.dispose()
      got_fn.dispose()
      host_fn.dispose()
      buf_val.dispose()
      buf.dispose()
      u8.dispose()
      n.dispose()
      arr.dispose()
      obj.dispose()
      ctx.dispose()
      iso.dispose()
    } else {
      // Rely on RC finalizers (and out-of-order dispose)
      iso.dispose()
    }
  }

  assert_eq(mbt_v8_live_isolates(), base_iso)
  assert_eq(mbt_v8_live_contexts(), base_ctx)
  assert_eq(mbt_v8_live_values(), base_val)
  assert_eq(mbt_v8_live_buffers(), base_buf)
  assert_eq(host_registry.length(), base_reg)
  assert_eq(esm_resolver_registry.length(), base_esm)
}

///|
test "V8-SSR-05: zero live isolates/contexts/values/slots across module code cache APIs" {
  let base_iso = mbt_v8_live_isolates()
  let base_ctx = mbt_v8_live_contexts()
  let base_val = mbt_v8_live_values()
  let base_buf = mbt_v8_live_buffers()
  let base_esm = esm_resolver_registry.length()

  let dep_src = b"export const add = (a: number, b: number): number => a + b;"
  let entry_src = b"import { add } from './dep.ts'; export const val = add(20, 22);"

  let warm_iso = Isolate::new()
  let dep_cache = warm_iso.compile_module_code_cache("./dep.ts", dep_src)
  let entry_cache = warm_iso.compile_module_code_cache("entry.ts", entry_src)
  warm_iso.dispose()

  for i in 0..<10 {
    let iso = Isolate::new()
    let ctx = Context::new(iso)
    let (ev, ns) = ctx.load_esm_with_cache(
      "entry.ts",
      entry_src,
      entry_code_cache=entry_cache,
      (_r, spec) => {
        if spec == "./dep.ts" {
          ("./dep.ts", dep_src, Some(dep_cache))
        } else {
          raise ModuleError(message="missing", stack="", line=-1, column=-1)
        }
      },
      persist_modules=i % 2 == 0,
      strict_cache=true,
    )
    ctx.perform_microtask_checkpoint(timeout_ms=200)
    let v = ns.get_property(ctx, "val")
    assert_eq(v.to_int32(ctx), 42)
    v.dispose()
    ev.dispose()
    ns.dispose()

    // Also exercise strict_cache rejection path (must leak nothing)
    try
      ctx.load_esm_with_cache(
        "reject.ts",
        entry_src,
        entry_code_cache=b"bad-cache-bytes",
        (_r, _s) => {
          raise ModuleError(message="none", stack="", line=-1, column=-1)
        },
        persist_modules=false,
        strict_cache=true,
      )
    catch {
      CodeCacheRejected(_) => ()
      other => fail("expected CodeCacheRejected, got \{other}")
    } noraise {
      (e, n) => {
        e.dispose()
        n.dispose()
        fail("expected CodeCacheRejected")
      }
    }

    ctx.dispose()
    iso.dispose()
  }

  assert_eq(mbt_v8_live_isolates(), base_iso)
  assert_eq(mbt_v8_live_contexts(), base_ctx)
  assert_eq(mbt_v8_live_values(), base_val)
  assert_eq(mbt_v8_live_buffers(), base_buf)
  assert_eq(esm_resolver_registry.length(), base_esm)
}
