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

///|
test "V8-SSR-05: ESM module code cache compiles and loads across cold Isolates (JS and .ts)" {
  let dep_src =
    #|export interface Pair { a: number; b: number }
    #|export function compute(p: Pair): number {
    #|  let acc = 0;
    #|  for (let i = 0; i < 100; i++) {
    #|    acc += (p.a * i + p.b) % 97;
    #|  }
    #|  return acc;
    #|}
    #|
  let entry_src =
    #|import { compute } from './dep.ts';
    #|export default {
    #|  run(a: number, b: number): number {
    #|    return compute({ a, b });
    #|  },
    #|};
    #|
  let dep_bytes = @utf8.encode(dep_src)
  let entry_bytes = @utf8.encode(entry_src)

  // 1. Compile module code caches in a warm-up Isolate
  let warm_iso = @v8.Isolate::new()
  let dep_cache = warm_iso.compile_module_code_cache("./dep.ts", dep_bytes)
  let entry_cache = warm_iso.compile_module_code_cache("entry.ts", entry_bytes)
  assert_true(dep_cache.length() > 0)
  assert_true(entry_cache.length() > 0)
  warm_iso.dispose()

  // 2. Load in a fresh cold Isolate with strict_cache=true (proves V8 accepted BOTH caches)
  let cold_iso = @v8.Isolate::new()
  let cold_ctx = @v8.Context::new(cold_iso)
  defer {
    cold_ctx.dispose()
    cold_iso.dispose()
  }
  let (ev, ns) = cold_ctx.load_esm_with_cache(
    "entry.ts",
    entry_bytes,
    entry_code_cache=entry_cache,
    (_ref, spec) => {
      if spec == "./dep.ts" {
        ("./dep.ts", dep_bytes, Some(dep_cache))
      } else {
        raise @v8.V8Error::ModuleError(
          message="missing \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    },
    strict_cache=true,
  )
  cold_ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(ev.promise_state(cold_ctx), Fulfilled)
  ev.dispose()

  let def_obj = ns.get_property(cold_ctx, "default")
  let run_fn = def_obj.get_property(cold_ctx, "run")
  let a = cold_ctx.new_int32(7)
  let b = cold_ctx.new_int32(13)
  let res = run_fn.call(cold_ctx, def_obj, [a, b])
  let expected = res.to_int32(cold_ctx)
  assert_true(expected > 0)
  res.dispose()
  a.dispose()
  b.dispose()
  run_fn.dispose()
  def_obj.dispose()
  ns.dispose()

  // 3. Corrupted cache with strict_cache=true raises CodeCacheRejected
  let bad_cache = b"not-a-valid-v8-module-cache-blob-0123456789"
  try
    cold_ctx.load_esm_with_cache(
      "bad.ts",
      entry_bytes,
      entry_code_cache=bad_cache,
      (_r, s) => {
        if s == "./dep.ts" {
          ("./dep.ts", dep_bytes, None)
        } else {
          raise @v8.V8Error::ModuleError(
            message="missing \{s}",
            stack="",
            line=-1,
            column=-1,
          )
        }
      },
      persist_modules=false,
      strict_cache=true,
    )
  catch {
    @v8.V8Error::CodeCacheRejected(_) => ()
    other => fail("expected CodeCacheRejected, got \{other}")
  } noraise {
    (e, n) => {
      e.dispose()
      n.dispose()
      fail("expected CodeCacheRejected")
    }
  }

  // 4. Corrupted cache with strict_cache=false safely falls back to source compilation
  let (fb_ev, fb_ns) = cold_ctx.load_esm_with_cache(
    "fallback.ts",
    entry_bytes,
    entry_code_cache=bad_cache,
    (_r, s) => {
      if s == "./dep.ts" {
        ("./dep.ts", dep_bytes, Some(bad_cache))
      } else {
        raise @v8.V8Error::ModuleError(
          message="missing \{s}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    },
    persist_modules=false,
    strict_cache=false,
  )
  cold_ctx.perform_microtask_checkpoint(timeout_ms=500)
  assert_eq(fb_ev.promise_state(cold_ctx), Fulfilled)
  fb_ev.dispose()
  let fb_def = fb_ns.get_property(cold_ctx, "default")
  let fb_run = fb_def.get_property(cold_ctx, "run")
  let fa = cold_ctx.new_int32(7)
  let fb = cold_ctx.new_int32(13)
  let fres = fb_run.call(cold_ctx, fb_def, [fa, fb])
  assert_eq(fres.to_int32(cold_ctx), expected)
  fres.dispose()
  fa.dispose()
  fb.dispose()
  fb_run.dispose()
  fb_def.dispose()
  fb_ns.dispose()
}

///|
test "adversarial hardening: promise_result side-effect-free .stack & timeout_ms guards" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // 1. Native Error with a poisoned `.stack` getter MUST NOT invoke the getter
  //    or hang the host when inspected via `promise_result`.
  let evil_err_p = ctx.eval_value(
    (
      #|(() => {
      #|  const e = new Error("native-err");
      #|  Object.defineProperty(e, "stack", {
      #|    get() {
      #|      globalThis.__stackGetterRan = true;
      #|      while (true) {}
      #|    },
      #|  });
      #|  return Promise.reject(e);
      #|})()
    ),
  )
  defer evil_err_p.dispose()
  try evil_err_p.promise_result(ctx, timeout_ms=100) catch {
    @v8.V8Error::RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("native-err"))
      assert_true(stack.length() > 0)
    }
    other =>
      fail("expected RuntimeError on native Error rejection, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected rejected promise_result to raise")
    }
  }
  assert_eq(ctx.eval_js("typeof globalThis.__stackGetterRan"), "undefined")

  // 2. Rejected native Error with infinite-loop `.message` getter or arbitrary
  //    object with infinite-loop `toString()` must NEVER hang the host (either
  //    V8 skips the side-effecting getter and raises RuntimeError immediately,
  //    or `timeout_ms` terminates it cleanly with ExecutionTerminated).
  let evil_msg_p = ctx.eval_value(
    (
      #|(() => {
      #|  const e = new Error("x");
      #|  Object.defineProperty(e, "message", {
      #|    get() { while (true) {} },
      #|  });
      #|  return Promise.reject(e);
      #|})()
    ),
  )
  defer evil_msg_p.dispose()
  try evil_msg_p.promise_result(ctx, timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) | @v8.V8Error::RuntimeError(_) => ()
    other =>
      fail(
        "expected ExecutionTerminated or RuntimeError on evil message getter, got \{other}",
      )
  } noraise {
    v => {
      v.dispose()
      fail("expected rejection error or timeout")
    }
  }

  let evil_to_str_p = ctx.eval_value(
    "Promise.reject({ toString() { while (true) {} } })",
  )
  defer evil_to_str_p.dispose()
  try evil_to_str_p.promise_result(ctx, timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) | @v8.V8Error::RuntimeError(_) => ()
    other =>
      fail(
        "expected ExecutionTerminated or RuntimeError on evil toString, got \{other}",
      )
  } noraise {
    v => {
      v.dispose()
      fail("expected rejection error or timeout")
    }
  }

  // 3. Context remains healthy after timeout.
  assert_eq(ctx.eval_js("1 + 1"), "2")
}

///|
test "adversarial hardening: V8Value property/index/to_int32 timeout_ms guards" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  let trap_obj = ctx.eval_value(
    (
      #|new Proxy({}, {
      #|  get() { while (true) {} },
      #|  set() { while (true) {} },
      #|  deleteProperty() { while (true) {} },
      #|})
    ),
  )
  defer trap_obj.dispose()
  let one = ctx.new_int32(1)
  defer one.dispose()

  try trap_obj.get_property(ctx, "k", timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on get_property, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected timeout")
    }
  }

  try trap_obj.set_property(ctx, "k", one, timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on set_property, got \{other}")
  } noraise {
    _ => fail("expected timeout")
  }

  try trap_obj.delete_property(ctx, "k", timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other =>
      fail("expected ExecutionTerminated on delete_property, got \{other}")
  } noraise {
    _ => fail("expected timeout")
  }

  try trap_obj.get_index(ctx, 0, timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on get_index, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected timeout")
    }
  }

  try trap_obj.set_index(ctx, 0, one, timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on set_index, got \{other}")
  } noraise {
    _ => fail("expected timeout")
  }

  let evil_num = ctx.eval_value("({ valueOf() { while (true) {} } })")
  defer evil_num.dispose()
  try evil_num.to_int32(ctx, timeout_ms=50) catch {
    @v8.V8Error::ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on to_int32, got \{other}")
  } noraise {
    _ => fail("expected timeout")
  }
}

///|
test "adversarial hardening: resizable & immutable ArrayBuffer guards and OOM safety" {
  let iso = @v8.Isolate::new(max_heap_mb=8)
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // 1. Non-shared resizable ArrayBuffer must not be re-wrapped into a second JS view
  let rab_val = ctx.eval_value(
    (
      #|(() => {
      #|  const ab = new ArrayBuffer(16, { maxByteLength: 64 });
      #|  new Uint8Array(ab).fill(7);
      #|  globalThis.__rab = ab;
      #|  return ab;
      #|})()
    ),
  )
  defer rab_val.dispose()
  let rab_buf = rab_val.to_buffer(ctx)
  defer rab_buf.dispose()
  assert_eq(rab_buf.length(), 16)
  try rab_buf.to_value(ctx) catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on resizable to_value, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected resizable to_value to reject")
    }
  }
  try rab_buf.attach_global(ctx, "__rabAlias") catch {
    @v8.V8Error::InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on resizable attach_global, got \{other}")
  } noraise {
    _ => fail("expected resizable attach_global to reject")
  }

  // 2. Immutable ArrayBuffer (ES2026 transferToImmutable) rejects writes from MoonBit
  if ctx.eval_js("typeof ArrayBuffer.prototype.transferToImmutable") ==
    "function" {
    let imm_val = ctx.eval_value(
      (
        #|(() => {
        #|  const ab = new ArrayBuffer(4);
        #|  new Uint8Array(ab).set([1, 2, 3, 4]);
        #|  return ab.transferToImmutable();
        #|})()
      ),
    )
    defer imm_val.dispose()
    let imm_buf = imm_val.to_buffer(ctx)
    defer imm_buf.dispose()
    assert_eq(imm_buf.read_bytes(), b"\x01\x02\x03\x04")
    try imm_buf.write_bytes(b"\x09", offset=0) catch {
      @v8.V8Error::InvalidArgument(_) => ()
      other =>
        fail("expected InvalidArgument on immutable write_bytes, got \{other}")
    } noraise {
      _ => fail("expected immutable write_bytes to reject")
    }
    try imm_buf.set(0, b'\x09') catch {
      @v8.V8Error::InvalidArgument(_) => ()
      other => fail("expected InvalidArgument on immutable set, got \{other}")
    } noraise {
      _ => fail("expected immutable set to reject")
    }
  }

  // 3. Oversized buffer / Uint8Array exceeding max_heap_mb fails with OutOfMemory (no process abort)
  try iso.new_buffer(32 * 1024 * 1024) catch {
    @v8.V8Error::OutOfMemory(_) => ()
    other => fail("expected OutOfMemory on oversized new_buffer, got \{other}")
  } noraise {
    b => {
      b.dispose()
      fail("expected OOM")
    }
  }
}

///|
test "adversarial hardening: ESM cache poisoning, entry reuse, isolation, re-entrant dispose & strict dep cache" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // 1. Throwing module must NOT poison persistent cache on load_esm(persist_modules=true)
  let (bad_ev, bad_ns) = ctx.load_esm(
    "poison.mjs",
    b"throw new Error('init-boom');",
    (_r, _s) => {
      raise @v8.V8Error::ModuleError(
        message="none",
        stack="",
        line=-1,
        column=-1,
      )
    },
    persist_modules=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(bad_ev.promise_state(ctx), Rejected)
  ignore(bad_ev.promise_reason(ctx))
  bad_ev.dispose()
  bad_ns.dispose()

  let (ok_ev, ok_ns) = ctx.load_esm(
    "poison.mjs",
    b"globalThis.__poisonLoads = (globalThis.__poisonLoads || 0) + 1; export const ok = 42; export function getUrl() { return import.meta.url; }",
    (_r, _s) => {
      raise @v8.V8Error::ModuleError(
        message="none",
        stack="",
        line=-1,
        column=-1,
      )
    },
    persist_modules=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(ok_ev.promise_state(ctx), Fulfilled)
  let ok_v = ok_ns.get_property(ctx, "ok")
  assert_eq(ok_v.to_int32(ctx), 42)
  ok_v.dispose()
  ok_ev.dispose()
  ok_ns.dispose()

  // 2. Second load_esm(persist_modules=true) with same entry_specifier reuses cached singleton
  //    (does not re-run top-level side effects, preserves import.meta.url).
  let (re_ev, re_ns) = ctx.load_esm(
    "poison.mjs",
    b"globalThis.__poisonLoads = 999; export const ok = 0;",
    (_r, _s) => {
      raise @v8.V8Error::ModuleError(
        message="none",
        stack="",
        line=-1,
        column=-1,
      )
    },
    persist_modules=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(re_ev.promise_state(ctx), Fulfilled)
  assert_eq(ctx.eval_js("String(globalThis.__poisonLoads)"), "1")
  let re_ok = re_ns.get_property(ctx, "ok")
  assert_eq(re_ok.to_int32(ctx), 42)
  let get_url_fn = re_ns.get_property(ctx, "getUrl")
  let url_val = get_url_fn.call(ctx, re_ns, [])
  assert_eq(url_val.to_string(ctx), "poison.mjs")
  url_val.dispose()
  get_url_fn.dispose()
  re_ok.dispose()
  re_ev.dispose()
  re_ns.dispose()

  // 3. Isolated load_esm(persist_modules=false):
  //    - lazy import.meta.url still returns module specifier (via GetResourceName fallback)
  //    - dynamic import() launched during evaluation does NOT leak into persistent cache.
  let (iso_ev, iso_ns) = ctx.load_esm(
    "isolated.mjs",
    (
      #|globalThis.__isoDynP = import('./iso_dyn.mjs');
      #|export function lazyUrl() { return import.meta.url; }
    )
    |> @utf8.encode,
    (_r, spec) => {
      if spec == "./iso_dyn.mjs" {
        (
          "./iso_dyn.mjs", b"globalThis.__isoDynCount = (globalThis.__isoDynCount || 0) + 1; export const tag = 'iso';",
        )
      } else {
        raise @v8.V8Error::ModuleError(
          message="missing \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    },
    persist_modules=false,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(iso_ev.promise_state(ctx), Fulfilled)
  let lazy_fn = iso_ns.get_property(ctx, "lazyUrl")
  let lazy_url = lazy_fn.call(ctx, iso_ns, [])
  assert_eq(lazy_url.to_string(ctx), "isolated.mjs")
  lazy_url.dispose()
  lazy_fn.dispose()
  iso_ev.dispose()
  iso_ns.dispose()
  assert_eq(ctx.eval_js("String(globalThis.__isoDynCount)"), "1")

  // Subsequent persistent load of './iso_dyn.mjs' must NOT see the isolated module
  let (fresh_ev, fresh_ns) = ctx.load_esm(
    "./iso_dyn.mjs",
    b"globalThis.__isoDynCount = (globalThis.__isoDynCount || 0) + 10; export const tag = 'fresh';",
    (_r, _s) => {
      raise @v8.V8Error::ModuleError(
        message="none",
        stack="",
        line=-1,
        column=-1,
      )
    },
    persist_modules=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(fresh_ev.promise_state(ctx), Fulfilled)
  assert_eq(ctx.eval_js("String(globalThis.__isoDynCount)"), "11")
  fresh_ev.dispose()
  fresh_ns.dispose()

  // 4. load_esm_with_cache: empty Some(b"") and bad dependency cache both raise CodeCacheRejected under strict_cache=true
  let bad_cache = b"corrupt-cache-blob-1234567890"
  try
    ctx.load_esm_with_cache(
      "empty_entry.mjs",
      b"export const x = 1;",
      entry_code_cache=b"",
      (_r, _s) => {
        raise @v8.V8Error::ModuleError(
          message="none",
          stack="",
          line=-1,
          column=-1,
        )
      },
      persist_modules=false,
      strict_cache=true,
    )
  catch {
    @v8.V8Error::CodeCacheRejected(_) => ()
    other =>
      fail("expected CodeCacheRejected on empty entry cache, got \{other}")
  } noraise {
    (e, n) => {
      e.dispose()
      n.dispose()
      fail("expected CodeCacheRejected")
    }
  }

  try
    ctx.load_esm_with_cache(
      "bad_dep_entry.mjs",
      b"import { y } from './bad_dep.mjs'; export const x = y;",
      (_r, spec) => {
        if spec == "./bad_dep.mjs" {
          ("./bad_dep.mjs", b"export const y = 2;", Some(bad_cache))
        } else {
          raise @v8.V8Error::ModuleError(
            message="missing \{spec}",
            stack="",
            line=-1,
            column=-1,
          )
        }
      },
      persist_modules=false,
      strict_cache=true,
    )
  catch {
    @v8.V8Error::CodeCacheRejected(_) => ()
    other => fail("expected CodeCacheRejected on bad dep cache, got \{other}")
  } noraise {
    (e, n) => {
      e.dispose()
      n.dispose()
      fail("expected CodeCacheRejected")
    }
  }

  try
    ctx.load_esm_with_cache(
      "empty_dep_entry.mjs",
      b"import { y } from './empty_dep.mjs'; export const x = y;",
      (_r, spec) => {
        if spec == "./empty_dep.mjs" {
          ("./empty_dep.mjs", b"export const y = 2;", Some(b""))
        } else {
          raise @v8.V8Error::ModuleError(
            message="missing \{spec}",
            stack="",
            line=-1,
            column=-1,
          )
        }
      },
      persist_modules=false,
      strict_cache=true,
    )
  catch {
    @v8.V8Error::CodeCacheRejected(_) => ()
    other => fail("expected CodeCacheRejected on empty dep cache, got \{other}")
  } noraise {
    (e, n) => {
      e.dispose()
      n.dispose()
      fail("expected CodeCacheRejected")
    }
  }

  // 5. Dynamic import() inside load_esm_with_cache consumes tag 0x02 cache and respects strict_cache
  let dyn_src = b"export const dynVal = 314;"
  let dyn_cache = iso.compile_module_code_cache("./dyn_cached.mjs", dyn_src)
  let (dc_ev, dc_ns) = ctx.load_esm_with_cache(
    "dyn_consumer.mjs",
    (
      #|globalThis.__dynOk = import('./dyn_cached.mjs');
      #|globalThis.__dynBad = import('./dyn_bad.mjs');
      #|export const started = 1;
    )
    |> @utf8.encode,
    (_r, spec) => {
      if spec == "./dyn_cached.mjs" {
        ("./dyn_cached.mjs", dyn_src, Some(dyn_cache))
      } else if spec == "./dyn_bad.mjs" {
        ("./dyn_bad.mjs", b"export const v = 1;", Some(bad_cache))
      } else {
        raise @v8.V8Error::ModuleError(
          message="missing \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    },
    persist_modules=false,
    strict_cache=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(dc_ev.promise_state(ctx), Fulfilled)
  dc_ev.dispose()
  dc_ns.dispose()

  let dyn_ok_p = ctx.eval_value("globalThis.__dynOk")
  assert_eq(dyn_ok_p.promise_state(ctx), Fulfilled)
  let dyn_ok_ns = dyn_ok_p.promise_result(ctx)
  let dyn_val = dyn_ok_ns.get_property(ctx, "dynVal")
  assert_eq(dyn_val.to_int32(ctx), 314)
  dyn_val.dispose()
  dyn_ok_ns.dispose()
  dyn_ok_p.dispose()

  let dyn_bad_p = ctx.eval_value("globalThis.__dynBad")
  assert_eq(dyn_bad_p.promise_state(ctx), Rejected)
  let dyn_bad_reason = dyn_bad_p.promise_reason(ctx)
  assert_true(dyn_bad_reason.to_string(ctx).contains("code cache rejected"))
  dyn_bad_reason.dispose()
  dyn_bad_p.dispose()

  // 6. Re-entrant clear_module_resolver() inside static resolve while reusing a pinned cached dep
  let (pin_ev, pin_ns) = ctx.load_esm(
    "pin_user.mjs",
    b"import { ok } from 'poison.mjs'; import { extra } from './extra.mjs'; export const sum = ok + extra;",
    (_r, spec) => {
      if spec == "poison.mjs" {
        ("poison.mjs", b"export const ok = -1;")
      } else if spec == "./extra.mjs" {
        // Clear persistent module cache mid-resolution; pinned `poison.mjs` must survive InstantiateModule!
        ctx.clear_module_resolver()
        ("./extra.mjs", b"export const extra = 8;")
      } else {
        raise @v8.V8Error::ModuleError(
          message="missing \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    },
    persist_modules=true,
  )
  ctx.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(pin_ev.promise_state(ctx), Fulfilled)
  let sum_v = pin_ns.get_property(ctx, "sum")
  assert_eq(sum_v.to_int32(ctx), 50)
  sum_v.dispose()
  pin_ev.dispose()
  pin_ns.dispose()

  // 7. Re-entrant ctx.dispose() inside static resolve returns IsolateDisposed cleanly
  let ctx2 = @v8.Context::new(iso)
  try
    ctx2.load_esm("re_dispose.mjs", b"import './boom.mjs';", (_r, _s) => {
      ctx2.dispose()
      ("./boom.mjs", b"export const x = 1;")
    })
  catch {
    @v8.V8Error::IsolateDisposed(_) => ()
    other =>
      fail(
        "expected IsolateDisposed on re-entrant dispose in resolve, got \{other}",
      )
  } noraise {
    (e, n) => {
      e.dispose()
      n.dispose()
      fail("expected IsolateDisposed")
    }
  }

  // 8. Concurrent `Promise.all([import('./shared.mjs'), import('./consumer.mjs')])`
  //    must deduplicate `kInstantiated` modules so singletons are NOT split.
  let ctx3 = @v8.Context::new(iso)
  defer ctx3.dispose()
  ctx3.set_module_resolver((_ref, spec) => {
    if spec == "./conc_shared.mjs" {
      (
        "./conc_shared.mjs", b"globalThis.__concLoads = (globalThis.__concLoads || 0) + 1; export const state = { id: globalThis.__concLoads };",
      )
    } else if spec == "./conc_consumer.mjs" {
      (
        "./conc_consumer.mjs", b"import { state } from './conc_shared.mjs'; export const ref = state;",
      )
    } else {
      raise @v8.V8Error::ModuleError(
        message="missing \{spec}",
        stack="",
        line=-1,
        column=-1,
      )
    }
  })
  let conc_p = ctx3.eval_value(
    (
      #|Promise.all([
      #|  import('./conc_shared.mjs'),
      #|  import('./conc_consumer.mjs'),
      #|]).then(([m1, m2]) => `${m1.state === m2.ref}:${globalThis.__concLoads}`)
    ),
  )
  defer conc_p.dispose()
  ctx3.perform_microtask_checkpoint(timeout_ms=200)
  assert_eq(conc_p.promise_state(ctx3), Fulfilled)
  let conc_res = conc_p.promise_result(ctx3)
  assert_eq(conc_res.to_string(ctx3), "true:1")
  conc_res.dispose()
}

///|
test "adversarial hardening: re-entrant host_fn rollback & value host argc ceiling" {
  let iso = @v8.Isolate::new(max_host_args_bytes=64)
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // 1. Re-entrant registration inside a failing globalThis setter must NOT corrupt nested slot
  ctx.register_ctx_fn("innerTrigger", (inner_ctx, _args) => {
    inner_ctx.register_value_fn("survivor", (c, _a) => c.new_int32(777))
    "registered"
  })
  ignore(
    ctx.eval_js(
      (
        #|Object.defineProperty(globalThis, "trappedName", {
        #|  set() {
        #|    innerTrigger();
        #|    throw new Error("setter-reject");
        #|  },
        #|  configurable: true,
        #|});
      ),
    ),
  )
  try ctx.register_value_fn("trappedName", (c, _a) => c.new_int32(0)) catch {
    @v8.V8Error::RuntimeError(_) => ()
    other => fail("expected RuntimeError from throwing setter, got \{other}")
  } noraise {
    _ => fail("expected throwing setter error")
  }
  assert_eq(ctx.eval_js("String(survivor())"), "777")

  // 2. Excess argc on register_value_fn under small max_host_args_bytes throws RangeError
  let res = ctx.eval_js(
    (
      #|(() => {
      #|  const args = new Array(100).fill(1);
      #|  try {
      #|    survivor(...args);
      #|    return "unexpected";
      #|  } catch (e) {
      #|    return e.name;
      #|  }
      #|})()
    ),
  )
  assert_eq(res, "RangeError")
}
