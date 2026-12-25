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
