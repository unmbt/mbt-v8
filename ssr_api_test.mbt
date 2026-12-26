///|
test "V8-SSR-01: object, array, int32, property, and index manipulation" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // new_int32 / to_int32
  let i1 = ctx.new_int32(42)
  assert_eq(i1.kind(), Number)
  assert_eq(i1.to_int32(ctx), 42)
  let i_neg = ctx.new_int32(-2147483648)
  assert_eq(i_neg.to_int32(ctx), -2147483648)
  i1.dispose()
  i_neg.dispose()

  // Symbol -> to_int32 raises RuntimeError (TypeError)
  let sym = ctx.eval_value("Symbol('s')")
  try sym.to_int32(ctx) catch {
    @v8.V8Error::RuntimeError(_) => ()
    other => fail("expected RuntimeError on Symbol.to_int32, got \{other}")
  } noraise {
    v => fail("expected RuntimeError, got \{v}")
  }
  sym.dispose()

  // new_object / set_property / get_property / delete_property
  let obj = ctx.new_object()
  assert_eq(obj.kind(), Object)
  let k_val = ctx.new_string("ciallo-v8")
  let n_val = ctx.new_int32(200)
  obj.set_property(ctx, "name", k_val)
  obj.set_property(ctx, "status", n_val)
  k_val.dispose()
  n_val.dispose()

  let got_name = obj.get_property(ctx, "name")
  assert_eq(got_name.to_string(ctx), "ciallo-v8")
  got_name.dispose()

  let got_status = obj.get_property(ctx, "status")
  assert_eq(got_status.to_int32(ctx), 200)
  got_status.dispose()

  assert_eq(obj.delete_property(ctx, "name"), true)
  let after_del = obj.get_property(ctx, "name")
  assert_eq(after_del.kind(), Undefined)
  after_del.dispose()

  // Non-configurable property delete returns false
  let g = ctx.global_object()
  let locked = ctx.eval_value(
    "Object.defineProperty({}, 'fixed', { value: 7, configurable: false })",
  )
  assert_eq(locked.delete_property(ctx, "fixed"), false)
  locked.dispose()
  g.dispose()
  obj.dispose()

  // Throwing setter raises RuntimeError with stack; frozen object stays unchanged
  let two = ctx.new_int32(2)
  let bad_setter = ctx.eval_value(
    "({ set a(_v) { throw new TypeError('setter-denied'); } })",
  )
  try bad_setter.set_property(ctx, "a", two) catch {
    @v8.V8Error::RuntimeError(message~, ..) =>
      assert_true(message.contains("setter-denied"))
    other => fail("expected RuntimeError on throwing setter, got \{other}")
  } noraise {
    _ => fail("expected RuntimeError on throwing setter")
  }
  bad_setter.dispose()

  let frozen = ctx.eval_value("Object.freeze({ a: 1 })")
  frozen.set_property(ctx, "a", two)
  let frozen_a = frozen.get_property(ctx, "a")
  assert_eq(frozen_a.to_int32(ctx), 1)
  frozen_a.dispose()
  two.dispose()
  frozen.dispose()

  // Getter that throws propagates RuntimeError with stack
  let throwing = ctx.eval_value(
    "({ get boom() { throw new Error('getter-exploded'); } })",
  )
  try throwing.get_property(ctx, "boom") catch {
    @v8.V8Error::RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("getter-exploded"))
      assert_true(stack.contains("boom"))
    }
    other => fail("expected RuntimeError from getter, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected RuntimeError from getter")
    }
  }
  throwing.dispose()

  // Non-object property access raises InvalidArgument
  let prim = ctx.new_int32(5)
  try prim.get_property(ctx, "x") catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on primitive get_property, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected InvalidArgument")
    }
  }
  prim.dispose()

  // new_array / set_index / get_index / array_length
  let arr = ctx.new_array(length=2)
  assert_eq(arr.kind(), Array)
  assert_eq(arr.array_length(ctx), 2)
  let s0 = ctx.new_string("first")
  let s1 = ctx.new_string("second")
  let s2 = ctx.new_string("third")
  arr.set_index(ctx, 0, s0)
  arr.set_index(ctx, 1, s1)
  arr.set_index(ctx, 2, s2)
  s0.dispose()
  s1.dispose()
  s2.dispose()
  assert_eq(arr.array_length(ctx), 3)

  let e1 = arr.get_index(ctx, 1)
  assert_eq(e1.to_string(ctx), "second")
  e1.dispose()
  let e2 = arr.get_index(ctx, 2)
  assert_eq(e2.to_string(ctx), "third")
  e2.dispose()

  // Negative array length / index & non-array array_length raise InvalidArgument
  try ctx.new_array(length=-1) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other => fail("expected InvalidArgument for negative length, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected InvalidArgument")
    }
  }
  try arr.get_index(ctx, -1) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other => fail("expected InvalidArgument for negative index, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected InvalidArgument")
    }
  }
  arr.dispose()

  let not_arr = ctx.new_object()
  try not_arr.array_length(ctx) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument for non-array array_length, got \{other}")
  } noraise {
    n => fail("expected InvalidArgument, got \{n}")
  }
  not_arr.dispose()
}

///|
test "V8-SSR-01: new_uint8_array, V8Buffer::to_value zero-copy, and new_value_fn" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // new_uint8_array empty and non-empty
  let empty_u8 = ctx.new_uint8_array(b"")
  assert_eq(empty_u8.kind(), Uint8Array)
  assert_eq(empty_u8.to_bytes(ctx), b"")
  empty_u8.dispose()

  let payload = b"\x01\x02\xAB\xFFhello"
  let u8 = ctx.new_uint8_array(payload)
  assert_eq(u8.kind(), Uint8Array)
  assert_eq(u8.to_bytes(ctx), payload)
  u8.dispose()

  // V8Buffer::to_value shares BackingStore with zero copy
  let buf = iso.buffer_from_bytes(b"ABCD")
  let buf_val = buf.to_value(ctx)
  assert_eq(buf_val.kind(), Uint8Array)

  // Standalone new_value_fn (not exposed on globalThis)
  let host_obj = ctx.new_object()
  let mut_fn = ctx.new_value_fn(name="makeBuf", (inner_ctx, args) => {
    let prefix = args[0].to_bytes(inner_ctx)
    inner_ctx.new_uint8_array(prefix + b"!")
  })
  assert_eq(mut_fn.kind(), Function)
  let fn_name = mut_fn.get_property(ctx, "name")
  assert_eq(fn_name.to_string(ctx), "makeBuf")
  fn_name.dispose()

  host_obj.set_property(ctx, "makeBuf", mut_fn)
  host_obj.set_property(ctx, "shared", buf_val)
  mut_fn.dispose()
  buf_val.dispose()

  // Verify not leaked onto globalThis
  assert_eq(ctx.eval_js("typeof globalThis.makeBuf"), "undefined")

  // Pass private host_obj into an init function via V8Value::call
  let init_fn = ctx.eval_value(
    "(function init(h) { h.shared[0] = 90; return h.makeBuf(h.shared); })",
  )
  let undef = ctx.undefined()
  let out_u8 = init_fn.call(ctx, undef, [host_obj])
  assert_eq(out_u8.kind(), Uint8Array)
  // JS mutated h.shared[0] = 'Z' (90) directly in V8Buffer backing store!
  assert_eq(buf.read_bytes(), b"ZBCD")
  assert_eq(out_u8.to_bytes(ctx), b"ZBCD!")

  out_u8.dispose()
  undef.dispose()
  init_fn.dispose()
  host_obj.dispose()
  buf.dispose()

  // OOM protection on new_uint8_array with max_heap_mb
  let tight_iso = @v8.Isolate::new(max_heap_mb=1)
  let tight_ctx = @v8.Context::new(tight_iso)
  defer {
    tight_ctx.dispose()
    tight_iso.dispose()
  }
  let big = Bytes::make(2 * 1024 * 1024, b'\x01')
  try tight_ctx.new_uint8_array(big) catch {
    @v8.V8Error::OutOfMemory(_) => ()
    other =>
      fail(
        "expected OutOfMemory for 2MB Uint8Array in 1MB isolate, got \{other}",
      )
  } noraise {
    v => {
      v.dispose()
      fail("expected OutOfMemory")
    }
  }
}

///|
test "V8-SSR-01: V8Value::call binding, exceptions, timeout_ms, and cross-isolate guard" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // `this` binding + multi-arg call
  let receiver = ctx.eval_value(
    "({ base: 100, add(a, b) { return this.base + a + b; } })",
  )
  let add_fn = receiver.get_property(ctx, "add")
  let a = ctx.new_int32(20)
  let b = ctx.new_int32(3)
  let sum = add_fn.call(ctx, receiver, [a, b])
  assert_eq(sum.to_int32(ctx), 123)
  sum.dispose()
  a.dispose()
  b.dispose()
  add_fn.dispose()
  receiver.dispose()

  // JS exception propagates with stack
  let undef = ctx.undefined()
  let boom_fn = ctx.eval_value(
    "(function explode() { throw new TypeError('bad-arg'); })",
  )
  try boom_fn.call(ctx, undef, []) catch {
    @v8.V8Error::RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("bad-arg"))
      assert_true(stack.contains("explode"))
    }
    other => fail("expected RuntimeError, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected RuntimeError")
    }
  }
  boom_fn.dispose()

  // Infinite loop terminated by timeout_ms, and Isolate stays reusable afterwards
  let spin_fn = ctx.eval_value("(function spin() { while (true) {} })")
  try spin_fn.call(ctx, undef, [], timeout_ms=40) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected ExecutionTerminated")
    }
  }
  spin_fn.dispose()
  assert_eq(ctx.eval_js("1 + 1"), "2")

  // Calling a non-function raises InvalidArgument
  let not_fn = ctx.new_int32(9)
  try not_fn.call(ctx, undef, []) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other => fail("expected InvalidArgument on non-function call, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected InvalidArgument")
    }
  }
  not_fn.dispose()

  // Cross-isolate argument & set_property guard
  let iso2 = @v8.Isolate::new()
  let ctx2 = @v8.Context::new(iso2)
  defer {
    ctx2.dispose()
    iso2.dispose()
  }
  let foreign_val = ctx2.new_int32(7)
  let id_fn = ctx.eval_value("(x => x)")
  try id_fn.call(ctx, undef, [foreign_val]) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on cross-isolate call arg, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected InvalidArgument")
    }
  }
  let local_obj = ctx.new_object()
  try local_obj.set_property(ctx, "bad", foreign_val) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail(
        "expected InvalidArgument on cross-isolate set_property, got \{other}",
      )
  } noraise {
    _ => fail("expected InvalidArgument")
  }
  local_obj.dispose()
  id_fn.dispose()
  foreign_val.dispose()
  undef.dispose()
}

///|
test "V8-SSR-02: PromiseState, promise_result, promise_reason, and custom microtask pump" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // NotPromise
  let num = ctx.new_int32(1)
  assert_eq(num.promise_state(ctx), NotPromise)
  try num.promise_result(ctx) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on non-promise result, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected InvalidArgument")
    }
  }
  num.dispose()

  // Pending -> resolve via microtask pump -> Fulfilled(Object/Uint8Array)
  let pending = ctx.eval_value(
    "new Promise(r => { globalThis.__resolve = r; }).then(v => ({ ok: true, bytes: new Uint8Array([v, v + 1]) }))",
  )
  assert_eq(pending.promise_state(ctx), Pending)
  try pending.promise_result(ctx) catch {
    @v8.V8Error::RuntimeError(_) => ()
    other =>
      fail("expected RuntimeError on pending promise_result, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected RuntimeError")
    }
  }

  ignore(ctx.eval_js("globalThis.__resolve(10)"))
  ctx.perform_microtask_checkpoint(timeout_ms=100)
  assert_eq(pending.promise_state(ctx), Fulfilled)

  let res_obj = pending.promise_result(ctx)
  assert_eq(res_obj.kind(), Object)
  let ok_prop = res_obj.get_property(ctx, "ok")
  assert_eq(ok_prop.to_bool(ctx), true)
  ok_prop.dispose()
  let bytes_prop = res_obj.get_property(ctx, "bytes")
  assert_eq(bytes_prop.kind(), Uint8Array)
  assert_eq(bytes_prop.to_bytes(ctx), b"\x0a\x0b")
  bytes_prop.dispose()
  res_obj.dispose()
  pending.dispose()

  // Rejected with native Error -> promise_result raises RuntimeError with stack
  let rej_err = ctx.eval_value("Promise.reject(new Error('async-boom'))")
  assert_eq(rej_err.promise_state(ctx), Rejected)
  try rej_err.promise_result(ctx) catch {
    @v8.V8Error::RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("async-boom"))
      assert_true(stack.contains("async-boom"))
    }
    other =>
      fail("expected RuntimeError on rejected promise_result, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected RuntimeError")
    }
  }
  rej_err.dispose()

  // Rejected with adversarial stack getter must NOT hang
  let evil_rej = ctx.eval_value(
    "Promise.reject({ get stack() { while (true) {} } })",
  )
  assert_eq(evil_rej.promise_state(ctx), Rejected)
  try evil_rej.promise_result(ctx) catch {
    @v8.V8Error::RuntimeError(_) => ()
    other =>
      fail("expected RuntimeError on adversarial rejection, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected RuntimeError")
    }
  }
  evil_rej.dispose()

  // promise_reason extracts raw rejection object
  let custom_rej = ctx.eval_value("Promise.reject({ code: 404, msg: 'gone' })")
  let reason = custom_rej.promise_reason(ctx)
  assert_eq(reason.kind(), Object)
  let code_v = reason.get_property(ctx, "code")
  assert_eq(code_v.to_int32(ctx), 404)
  code_v.dispose()
  let msg_v = reason.get_property(ctx, "msg")
  assert_eq(msg_v.to_string(ctx), "gone")
  msg_v.dispose()
  reason.dispose()
  custom_rej.dispose()
}

///|
test "V8-SSR-03: load_esm namespace, this-preserving call, static+dynamic singleton, and .ts line numbers" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  let modules : Map[String, Bytes] = {
    "./shared.mjs": b"export const state = { count: 1 };\nexport function bump() { state.count += 1; return state.count; }\n",
    "./lazy.mjs": b"import { state, bump } from './shared.mjs';\nexport function check() { return bump() * 10 + state.count; }\n",
  }
  let resolve = (_referrer : String, specifier : String) => {
    match modules.get(specifier) {
      Some(src) => (specifier, src)
      None =>
        raise @v8.V8Error::ModuleError(
          message="Module not found: \{specifier}",
          stack="",
          line=-1,
          column=-1,
        )
    }
  }

  ctx.set_module_resolver(resolve)

  // 1. Entry module exports default object with method using `this`, static import of ./shared.mjs,
  //    and triggers dynamic import('./lazy.mjs') at request time.
  let entry_src =
    #|import { state } from './shared.mjs';
    #|export default {
    #|  tag: 'ssr',
    #|  async fetch(path) {
    #|    state.count += 1; // 1 -> 2
    #|    const lazy = await import('./lazy.mjs');
    #|    // lazy.check() bumps shared state 2 -> 3, returns 3*10 + 3 = 33
    #|    return `${this.tag}:${path}:${state.count}:${lazy.check()}`;
    #|  },
    #|};
    #|
  let (eval_p, ns) = ctx.load_esm(
    "entry.mjs",
    @utf8.encode(entry_src),
    resolve,
    timeout_ms=500,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(eval_p.promise_state(ctx), Fulfilled)
  let eval_res = eval_p.promise_result(ctx)
  eval_res.dispose()
  eval_p.dispose()

  let def_obj = ns.get_property(ctx, "default")
  let fetch_fn = def_obj.get_property(ctx, "fetch")
  let req_arg = ctx.new_string("/home")
  let fetch_p = fetch_fn.call(ctx, def_obj, [req_arg], timeout_ms=500)
  req_arg.dispose()
  ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(fetch_p.promise_state(ctx), Fulfilled)
  let resp = fetch_p.promise_result(ctx)
  // Note: template evaluates state.count (2) before calling lazy.check() (which bumps 2->3 and returns 33)
  assert_eq(resp.to_string(ctx), "ssr:/home:2:33")
  resp.dispose()
  fetch_p.dispose()
  fetch_fn.dispose()
  def_obj.dispose()
  ns.dispose()

  // 2. Second load_esm with persist_modules=true reuses the already-cached ./shared.mjs singleton (count == 3)
  let (e2, ns2) = ctx.load_esm(
    "reader.mjs",
    b"import { state } from './shared.mjs'; export const cur = state.count;",
    resolve,
    persist_modules=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(e2.promise_state(ctx), Fulfilled)
  let cur_v = ns2.get_property(ctx, "cur")
  assert_eq(cur_v.to_int32(ctx), 3)
  cur_v.dispose()
  e2.dispose()
  ns2.dispose()

  // 3. load_esm with persist_modules=false runs isolated without reusing cached ./shared.mjs (count == 1)
  let (e3, ns3) = ctx.load_esm(
    "isolated.mjs",
    b"import { state } from './shared.mjs'; export const cur = state.count;",
    resolve,
    persist_modules=false,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(e3.promise_state(ctx), Fulfilled)
  let iso_v = ns3.get_property(ctx, "cur")
  assert_eq(iso_v.to_int32(ctx), 1)
  iso_v.dispose()
  e3.dispose()
  ns3.dispose()

  // 4. .ts entry + .ts dependency with 1:1 line numbers on thrown Error
  let ts_mods : Map[String, Bytes] = {
    "./dep.ts": b"export interface Cfg { n: number }\nexport function failOnLine3(c: Cfg): number {\n  throw new Error('ts-line-check');\n}\n",
  }
  let ts_resolve = (_r : String, s : String) => {
    match ts_mods.get(s) {
      Some(src) => (s, src)
      None =>
        raise @v8.V8Error::ModuleError(
          message="missing \{s}",
          stack="",
          line=-1,
          column=-1,
        )
    }
  }
  let ts_entry =
    #|import { failOnLine3, type Cfg } from './dep.ts';
    #|export function run(x: number): number {
    #|  const cfg: Cfg = { n: x };
    #|  return failOnLine3(cfg);
    #|}
    #|
  let (ts_e, ts_ns) = ctx.load_esm(
    "app.ts",
    @utf8.encode(ts_entry),
    ts_resolve,
    persist_modules=false,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(ts_e.promise_state(ctx), Fulfilled)
  ts_e.dispose()
  let run_fn = ts_ns.get_property(ctx, "run")
  let undef = ctx.undefined()
  let arg = ctx.new_int32(7)
  try run_fn.call(ctx, undef, [arg]) catch {
    @v8.V8Error::RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("ts-line-check"))
      assert_true(stack.contains("./dep.ts:3:"))
    }
    other => fail("expected RuntimeError with ts stack, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected RuntimeError")
    }
  }
  arg.dispose()
  undef.dispose()
  run_fn.dispose()
  ts_ns.dispose()
}

///|
test "V8-SSR-04: Isolate::low_memory_notification reclaims garbage and is safe after dispose" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // Allocate ~8 MB of temporary strings/arrays, then release reference
  ignore(
    ctx.eval_js(
      "let arr = []; for (let i = 0; i < 4000; i++) { arr.push('x'.repeat(2048) + i); } arr.length;",
    ),
  )
  let before = iso.heap_statistics().used_heap_size
  ignore(ctx.eval_js("arr = null;"))
  iso.low_memory_notification()
  let after = iso.heap_statistics().used_heap_size
  assert_true(after < before)

  ctx.dispose()
  iso.dispose()
  // No-op on disposed Isolate
  iso.low_memory_notification()
}
