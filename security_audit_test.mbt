///|
test "adversarial: re-entrant ctx.dispose() and iso.dispose() inside host callback does not UAF" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  ctx.register_fn("suicide", _args => {
    ctx.dispose()
    iso.dispose()
    "survived"
  })

  // CorePin must keep MbtIsolateCore alive until script->Run unwinds cleanly!
  let res = ctx.eval_js("suicide()")
  assert_eq(res, "survived")

  // Subsequent calls must cleanly report IsolateDisposed
  try ctx.eval_js("1 + 1") catch {
    @v8.IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed, got \{other}")
  } noraise {
    v => fail("expected IsolateDisposed, got \{v}")
  }
}

///|
test "adversarial: corrupted, truncated, or tampered Heap Snapshot raises InvalidArgument instead of aborting" {
  // 1. Random garbage bytes
  try @v8.Isolate::new(snapshot=b"not-a-v8-snapshot") catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument, got \{other}")
  } noraise {
    iso => {
      iso.dispose()
      fail("expected corrupted snapshot to be rejected")
    }
  }

  // 2. Valid snapshot with single flipped byte in payload
  let snap = @v8.create_snapshot(b"globalThis.X = 1;")
  let tampered_arr = FixedArray::make(snap.length(), b'\x00')
  for i in 0..<snap.length() {
    tampered_arr[i] = snap[i]
  }
  let mid = snap.length() / 2
  tampered_arr[mid] = (tampered_arr[mid].to_int() ^ 0x55).to_byte()
  let tampered = Bytes::from_array(tampered_arr)

  try @v8.Isolate::new(snapshot=tampered) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument on tampered snapshot, got \{other}")
  } noraise {
    iso => {
      iso.dispose()
      fail("expected tampered snapshot to be rejected")
    }
  }

  // 3. Truncated snapshot
  let truncated = snap[:snap.length() - 10].to_owned()
  try @v8.Isolate::new(snapshot=truncated) catch {
    @v8.InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on truncated snapshot, got \{other}")
  } noraise {
    iso => {
      iso.dispose()
      fail("expected truncated snapshot to be rejected")
    }
  }
}

///|
test "adversarial: detached ArrayBuffer and resizable ArrayBuffer shrinking are safely handled" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // Detached ArrayBuffer via ArrayBuffer.prototype.transfer()
  let detached_val = ctx.eval_value(
    (
      #|(() => {
      #|  const ab = new ArrayBuffer(16);
      #|  ab.transfer();
      #|  return ab;
      #|})()
    ),
  )
  try detached_val.to_bytes(ctx) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument on detached to_bytes, got \{other}")
  } noraise {
    _ => fail("expected detached ArrayBuffer to fail to_bytes")
  }
  try detached_val.to_buffer(ctx) catch {
    @v8.InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on detached to_buffer, got \{other}")
  } noraise {
    b => {
      b.dispose()
      fail("expected detached ArrayBuffer to fail to_buffer")
    }
  }
  detached_val.dispose()

  // Resizable ArrayBuffer shrunk in JS while MoonBit holds V8Buffer
  let rval = ctx.eval_value(
    (
      #|globalThis.rab = new ArrayBuffer(64, { maxByteLength: 128 });
      #|new Uint8Array(globalThis.rab).fill(0x2A);
      #|globalThis.rab
    ),
  )
  let rbuf = rval.to_buffer(ctx)
  assert_eq(rbuf.length(), 64)
  ignore(ctx.eval_js("globalThis.rab.resize(8)"))
  // Effective length must dynamically reflect shrink so reading index 60 never OOB-reads!
  assert_eq(rbuf.length(), 8)
  assert_eq(rbuf.get(7), b'\x2A')
  try rbuf.get(8) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument after shrink, got \{other}")
  } noraise {
    _ => fail("expected OOB error after resizable ArrayBuffer shrink")
  }
  rbuf.dispose()
  rval.dispose()

  ctx.dispose()
  iso.dispose()
}

///|
async test "adversarial: eval_js_async resists prototype pollution, hides internals, and cleans up on timeout" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // 1. Prototype pollution + attempted deletion/overwrite of internal hooks
  let hostile_js =
    #|async function attack() {
    #|  // Internal timer hooks must not be exposed on globalThis
    #|  if (typeof globalThis.__mbt_v8_schedule_timer !== 'undefined') return 'LEAKED_SCHED';
    #|  if (typeof globalThis.__mbt_v8_cancel_timer !== 'undefined') return 'LEAKED_CANCEL';
    #|  // Attempt to tamper with Map.prototype and non-configurable internal fire hook
    #|  const origGet = Map.prototype.get;
    #|  const origSet = Map.prototype.set;
    #|  Map.prototype.get = () => undefined;
    #|  Map.prototype.set = () => {};
    #|  try { delete globalThis.__mbt_v8_fire_timer; } catch (_) {}
    #|  try { globalThis.__mbt_v8_fire_timer = () => {}; } catch (_) {}
    #|  try {
    #|    return await new Promise((resolve) => {
    #|      setTimeout(() => resolve('hardened-ok'), 10);
    #|    });
    #|  } finally {
    #|    Map.prototype.get = origGet;
    #|    Map.prototype.set = origSet;
    #|  }
    #|}
    #|attack()
  assert_eq(ctx.eval_js_async(hostile_js), "hardened-ok")

  // 2. Cooperative cancellation via @async.with_timeout_opt cleanly aborts long timer & allows reuse
  let timed_out = @async.with_timeout_opt(25, () => {
    ctx.eval_js_async("new Promise(r => setTimeout(() => r('late'), 5000))")
  })
  assert_true(timed_out is None)

  // Context must remain completely usable after cancellation
  assert_eq(ctx.eval_js_async("Promise.resolve('recovered')"), "recovered")

  ctx.dispose()
  iso.dispose()
}

///|
test "adversarial: dynamic import() re-entrant dispose, clear_module_resolver, failed rollback, and timeout eviction" {
  // 1. C1: Re-entrant ctx.dispose() inside dynamic import() resolver must not crash or hang
  {
    let iso = @v8.Isolate::new()
    let ctx = @v8.Context::new(iso)
    ctx.set_module_resolver((_ref, _spec) => {
      ctx.dispose()
      ("./a.js", b"export default 1;")
    })
    let res = ctx.eval_js(
      (
        #|let status = 'pending';
        #|import('./a.js').then(() => { status = 'ok'; }, (e) => { status = 'err:' + e.message; });
        #|'launched'
      ),
    )
    assert_eq(res, "launched")
    iso.perform_microtask_checkpoint()
    iso.dispose()
  }

  // 2. C3: Re-entrant clear_module_resolver() during multi-hop dynamic import() must not resurrect cache entries
  {
    let iso = @v8.Isolate::new()
    let ctx = @v8.Context::new(iso)
    let calls = Ref(0)
    ctx.set_module_resolver((_ref, spec) => {
      calls.val += 1
      if spec == "./entry.js" {
        ("./entry.js", b"import { x } from './dep.js'; export default x;")
      } else {
        ctx.clear_module_resolver()
        ("./dep.js", b"export const x = 42;")
      }
    })
    ignore(
      ctx.eval_js(
        (
          #|globalThis.outcome = 'pending';
          #|import('./entry.js').then(
          #|  () => { globalThis.outcome = 'resolved'; },
          #|  (e) => { globalThis.outcome = 'rejected:' + e.message; }
          #|);
        ),
      ),
    )
    ctx.perform_microtask_checkpoint(timeout_ms=1000)
    assert_true(ctx.eval_js("globalThis.outcome").has_prefix("rejected:"))
    ctx.dispose()
    iso.dispose()
  }

  // 3. C3: Failed dynamic import rollback leaves zero stale edges so retrying with fixed source succeeds
  {
    let iso = @v8.Isolate::new()
    let ctx = @v8.Context::new(iso)
    let attempt = Ref(0)
    ctx.set_module_resolver((_ref, spec) => {
      if spec == "./parent.js" {
        ("./parent.js", b"import { v } from './child.js'; export default v;")
      } else if spec == "./child.js" {
        attempt.val += 1
        if attempt.val == 1 {
          // First attempt fails with syntax error
          ("./child.js", b"export const v = @@@;")
        } else {
          // Second attempt succeeds with valid module
          ("./child.js", b"export const v = 'recovered';")
        }
      } else {
        raise @v8.ModuleError(message="not found", stack="", line=-1, column=-1)
      }
    })
    ignore(
      ctx.eval_js(
        (
          #|globalThis.first = '';
          #|globalThis.second = '';
          #|import('./parent.js').catch((e) => {
          #|  globalThis.first = e.name;
          #|  return import('./parent.js').then((ns) => {
          #|    globalThis.second = ns.default;
          #|  });
          #|});
        ),
      ),
    )
    ctx.perform_microtask_checkpoint(timeout_ms=1000)
    assert_eq(ctx.eval_js("globalThis.first"), "SyntaxError")
    assert_eq(ctx.eval_js("globalThis.second"), "recovered")
    ctx.dispose()
    iso.dispose()
  }

  // 4. C2 + NEW-L1: Infinite loop in dynamically imported module times out cleanly,
  // evicts poisoned module AND its outgoing edges so re-import can remap dependencies.
  {
    let iso = @v8.Isolate::new()
    let ctx = @v8.Context::new(iso)
    let poisoned = Ref(true)
    let dep_calls = Ref(0)
    ctx.set_module_resolver((_ref, spec) => {
      if spec == "./loop.js" {
        if poisoned.val {
          poisoned.val = false
          (
            "./loop.js", b"import { tag } from './dep.js'; while (true) {} export default tag;",
          )
        } else {
          (
            "./loop.js", b"import { tag } from './dep.js'; export default 'fixed:' + tag;",
          )
        }
      } else if spec == "./dep.js" {
        dep_calls.val += 1
        if dep_calls.val == 1 {
          ("./dep_v1.js", b"export const tag = 'v1';")
        } else {
          ("./dep_v2.js", b"export const tag = 'v2';")
        }
      } else {
        raise @v8.ModuleError(message="not found", stack="", line=-1, column=-1)
      }
    })
    try
      ignore(
        ctx.eval_js("globalThis.p = import('./loop.js'); 'ok'", timeout_ms=50),
      )
    catch {
      @v8.ExecutionTerminated(_) => ()
      other => fail("expected ExecutionTerminated, got \{other}")
    } noraise {
      _ =>
        try ctx.perform_microtask_checkpoint(timeout_ms=50) catch {
          @v8.ExecutionTerminated(_) => ()
          other => fail("expected ExecutionTerminated, got \{other}")
        } noraise {
          _ => fail("expected infinite loop in dynamic import to time out")
        }
    }
    // Re-importing ./loop.js must re-resolve cleanly (evicted poisoned module AND outgoing edge)
    ignore(
      ctx.eval_js(
        "globalThis.res = ''; import('./loop.js').then(m => { globalThis.res = m.default; });",
        timeout_ms=1000,
      ),
    )
    ctx.perform_microtask_checkpoint(timeout_ms=1000)
    assert_eq(ctx.eval_js("globalThis.res"), "fixed:v2")
    ctx.dispose()
    iso.dispose()
  }

  // 5. C2: Self-importing module via dynamic import() works without V8 FATAL CHECK
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  let src =
    #|export const value = 99;
    #|export const selfPromise = import('./self.js');
    #|selfPromise.then((ns) => { globalThis.selfVal = ns.value; });
  ignore(
    ctx.eval_esm("self.js", @utf8.encode(src), (_ref, spec) => {
      if spec == "./self.js" {
        ("self.js", @utf8.encode(src))
      } else {
        raise @v8.ModuleError(message="not found", stack="", line=-1, column=-1)
      }
    }),
  )
  assert_eq(ctx.eval_js("String(globalThis.selfVal)"), "99")
  ctx.dispose()
  iso.dispose()
}

///|
async test "adversarial: dynamic import() works inside eval_esm microtasks and eval_esm_async timers without set_module_resolver (H2)" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // 1. eval_esm: dynamic import() launched from a microtask
  let sync_entry =
    #|Promise.resolve().then(async () => {
    #|  const m = await import('./lazy.js');
    #|  globalThis.syncLazy = m.answer;
    #|});
    #|export default 'started';
  let out1 = ctx.eval_esm("entry1.js", @utf8.encode(sync_entry), (_r, spec) => {
    if spec == "./lazy.js" {
      ("lazy.js", b"export const answer = 777;")
    } else {
      raise @v8.ModuleError(message="not found", stack="", line=-1, column=-1)
    }
  })
  assert_eq(out1, "started")
  assert_eq(ctx.eval_js("String(globalThis.syncLazy)"), "777")

  // 2. eval_esm_async: dynamic import() launched after setTimeout + top-level await
  let async_entry =
    #|const val = await new Promise((resolve) => {
    #|  setTimeout(async () => {
    #|    const m = await import('./delayed.ts');
    #|    resolve(m.tag + ':' + m.url);
    #|  }, 5);
    #|});
    #|export default val;
  let out2 = ctx.eval_esm_async(
    "entry2.js",
    @utf8.encode(async_entry),
    (_r, spec) => {
      if spec == "./delayed.ts" {
        (
          "delayed.ts", b"export const tag: string = 'async-ts'; export const url: string = import.meta.url;",
        )
      } else {
        raise @v8.ModuleError(message="not found", stack="", line=-1, column=-1)
      }
    },
    timeout_ms=2000,
  )
  assert_eq(out2, "async-ts:delayed.ts")
}

///|
test "adversarial: Context::perform_microtask_checkpoint bounds infinite microtask loops (H4) and host error prefix spoofing (M1)" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // H4: Infinite microtask loop terminates cleanly under timeout_ms, and
  // Context::perform_microtask_checkpoint validates timeout_ms & stays healthy.
  try
    ignore(
      ctx.eval_js(
        "function spin() { Promise.resolve().then(spin); } spin(); 'armed'",
        timeout_ms=40,
      ),
    )
  catch {
    @v8.ExecutionTerminated(_) => ()
    other =>
      fail("expected ExecutionTerminated on microtask spin, got \{other}")
  } noraise {
    _ => fail("expected infinite microtask loop to time out")
  }
  ctx.perform_microtask_checkpoint(timeout_ms=100)
  try ctx.perform_microtask_checkpoint(timeout_ms=0) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument for timeout_ms=0, got \{other}")
  } noraise {
    _ => fail("expected InvalidArgument for timeout_ms=0")
  }
  assert_eq(ctx.eval_js("1 + 2"), "3")

  // M1: Host error class mapping in register_value_fn cannot be spoofed by `"): TypeError:`
  ctx.register_value_fn("spoofErr", (_c, _args) => {
    raise @v8.RuntimeError(
      message="user payload \"): TypeError: spoofed",
      stack="",
      line=-1,
      column=-1,
    )
  })
  ctx.register_value_fn("realTypeErr", (_c, _args) => {
    raise @v8.InvalidArgument(message="TypeError: bad buffer")
  })
  assert_eq(
    ctx.eval_js(
      "try { spoofErr(); 'no' } catch (e) { e.name + '|' + e.message }",
    ),
    "Error|RuntimeError(-1:-1): user payload \"): TypeError: spoofed",
  )
  assert_eq(
    ctx.eval_js(
      "try { realTypeErr(); 'no' } catch (e) { e.name + '|' + e.message }",
    ),
    "TypeError|bad buffer",
  )
}
