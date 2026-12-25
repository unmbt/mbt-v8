///|
test "P0 U1: eval_js timeout_ms terminates infinite loop and Isolate remains reusable" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // Invalid timeout_ms values rejected cleanly
  try ctx.eval_js("1 + 1", timeout_ms=0) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument for timeout_ms=0, got \{other}")
  } noraise {
    v => fail("expected InvalidArgument, got \{v}")
  }
  try ctx.eval_js("1 + 1", timeout_ms=-10) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument for timeout_ms=-10, got \{other}")
  } noraise {
    v => fail("expected InvalidArgument, got \{v}")
  }

  // Infinite loop terminated by timeout_ms
  try ctx.eval_js("while (true) {}", timeout_ms=50) catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated, got \{other}")
  } noraise {
    v => fail("expected ExecutionTerminated, got \{v}")
  }

  // Isolate and Context must be immediately reusable after termination!
  assert_eq(ctx.eval_js("20 + 22"), "42")

  // UTF-8, eval_value, eval_ts, and Code Cache paths all enforce timeout_ms
  try ctx.eval_js_utf8(b"for (;;) {}", timeout_ms=50) catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on eval_js_utf8, got \{other}")
  } noraise {
    _ => fail("expected ExecutionTerminated on eval_js_utf8")
  }
  assert_eq(ctx.eval_js("1 + 2"), "3")

  try ctx.eval_value("while (true) {}", timeout_ms=50) catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on eval_value, got \{other}")
  } noraise {
    v => {
      v.dispose()
      fail("expected ExecutionTerminated on eval_value")
    }
  }
  assert_eq(ctx.eval_js("3 + 4"), "7")

  let loop_src = b"function spin() { while (true) {} } spin();"
  let cache = iso.compile_code_cache(loop_src, eager=true)
  let placeholder = Bytes::make(loop_src.length(), b' ')
  try ctx.eval_with_code_cache(placeholder, cache, timeout_ms=50) catch {
    @v8.ExecutionTerminated(_) => ()
    other =>
      fail("expected ExecutionTerminated on eval_with_code_cache, got \{other}")
  } noraise {
    _ => fail("expected ExecutionTerminated on eval_with_code_cache")
  }
  assert_eq(ctx.eval_js("5 + 6"), "11")

  try
    ctx.eval_ts("const x: number = 1; while (x > 0) {}", timeout_ms=50)
  catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on eval_ts, got \{other}")
  } noraise {
    _ => fail("expected ExecutionTerminated on eval_ts")
  }
  assert_eq(ctx.eval_js("7 + 8"), "15")

  try
    ctx.eval_esm(
      "loop.js",
      b"while (true) {}",
      (_ref, _req) => {
        raise @v8.ModuleError(
          message="unexpected",
          stack="",
          line=-1,
          column=-1,
        )
      },
      timeout_ms=50,
    )
  catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on eval_esm, got \{other}")
  } noraise {
    _ => fail("expected ExecutionTerminated on eval_esm")
  }
  assert_eq(ctx.eval_js("9 + 10"), "19")

  ctx.dispose()
  iso.dispose()
}

///|
test "P0 U1: explicit terminate_execution inside host callback and nested eval" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // Explicit terminate_execution inside host callback aborts outer JS even inside try/catch
  ctx.register_fn("haltNow", _args => {
    iso.terminate_execution()
    "ignored"
  })
  try
    ctx.eval_js("try { haltNow(); 'not-reached' } catch (e) { 'caught' }")
  catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated, got \{other}")
  } noraise {
    v => fail("expected ExecutionTerminated, got \{v}")
  }
  assert_eq(ctx.eval_js("'recovered'"), "recovered")

  // Re-entrant nested eval when outer timeout_ms triggers propagates cleanly
  ctx.register_ctx_fn("nestedSpin", (c, _args) => c.eval_js("while (true) {}"))
  try ctx.eval_js("nestedSpin()", timeout_ms=50) catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on nested spin, got \{other}")
  } noraise {
    v => fail("expected ExecutionTerminated on nested spin, got \{v}")
  }
  assert_eq(ctx.eval_js("'nested-recovered'"), "nested-recovered")

  ctx.dispose()
  iso.dispose()
}

///|
test "P0 U2: max_heap_mb prevents fatal OOM on V8 heap and ArrayBuffer exhaustion" {
  // Invalid max_heap_mb rejected cleanly
  try @v8.Isolate::new(max_heap_mb=0) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument for max_heap_mb=0, got \{other}")
  } noraise {
    iso => {
      iso.dispose()
      fail("expected InvalidArgument for max_heap_mb=0")
    }
  }

  let iso = @v8.Isolate::new(max_heap_mb=24)
  let ctx = @v8.Context::new(iso)

  // 1. V8 JS heap exhaustion triggers OutOfMemory instead of FatalProcessOutOfMemory abort
  try
    ctx.eval_js(
      (
        #|(() => {
        #|  const chunks = [];
        #|  while (true) {
        #|    chunks.push(new Array(10000).fill('x'.repeat(16)));
        #|  }
        #|})()
      ),
    )
  catch {
    @v8.OutOfMemory(_) => ()
    other => fail("expected OutOfMemory on JS heap exhaustion, got \{other}")
  } noraise {
    v => fail("expected OutOfMemory, got \{v}")
  }

  // Isolate must remain alive and usable after OOM recovery
  assert_eq(ctx.eval_js("100 + 23"), "123")

  // 2. Huge TypedArray allocation exceeding max_heap_mb is blocked by BoundedArrayBufferAllocator
  try ctx.eval_js("new Uint8Array(64 * 1024 * 1024).length") catch {
    @v8.RuntimeError(message~, ..) =>
      assert_true(
        message.contains("RangeError") || message.contains("allocation failed"),
      )
    @v8.OutOfMemory(_) => ()
    other =>
      fail(
        "expected RangeError or OutOfMemory for oversized Uint8Array, got \{other}",
      )
  } noraise {
    v => fail("expected oversized Uint8Array to fail, got \{v}")
  }

  // 3. Direct V8Buffer allocation exceeding max_heap_mb raises OutOfMemory
  try iso.new_buffer(64 * 1024 * 1024) catch {
    @v8.OutOfMemory(_) => ()
    other => fail("expected OutOfMemory on oversized new_buffer, got \{other}")
  } noraise {
    buf => {
      buf.dispose()
      fail("expected oversized new_buffer to fail")
    }
  }

  ctx.dispose()
  iso.dispose()
}

///|
test "P3 §4.7: Isolate::heap_statistics returns live V8 heap telemetry" {
  let iso = @v8.Isolate::new(max_heap_mb=32)
  let ctx = @v8.Context::new(iso)
  ignore(ctx.eval_js("globalThis.arr = new Array(1000).fill(42);"))

  let stats = iso.heap_statistics()
  assert_true(stats.total_heap_size > 0UL)
  assert_true(stats.used_heap_size > 0UL)
  assert_true(stats.total_heap_size >= stats.used_heap_size)
  assert_true(stats.heap_size_limit > 0UL)
  assert_true(stats.number_of_native_contexts >= 1UL)

  ctx.dispose()
  iso.dispose()

  try iso.heap_statistics() catch {
    @v8.IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed, got \{other}")
  } noraise {
    _ => fail("expected IsolateDisposed on disposed Isolate")
  }
}

///|
test "P1 U3: Isolate::with_new, Context::with_new, and register_ctx_fn" {
  let out = @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      ctx.register_ctx_fn("evalUpper", (c, args) => {
        let expr = if args.length() > 0 { args[0] } else { "''" }
        let res = c.eval_js(expr)
        res.to_upper()
      })
      ctx.eval_js("evalUpper(\"'hello ' + 'world'\")")
    })
  })
  assert_eq(out, "HELLO WORLD")
}

///|
test "P3 U8: register_value_fn passes strongly-typed V8Values and zero-copy V8Buffers" {
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      // Strongly typed sum of numbers + object JSON inspection
      ctx.register_value_fn("sumAndTag", (c, args) => {
        if args.length() != 3 ||
          args[0].kind() != @v8.Number ||
          args[1].kind() != @v8.Number ||
          args[2].kind() != @v8.Object {
          raise @v8.InvalidArgument(message="unexpected argument kinds")
        }
        let total = args[0].to_double(c) + args[1].to_double(c)
        let obj_json = args[2].to_json(c)
        c.new_string("\{total.to_int()}:\{obj_json}")
      })
      assert_eq(
        ctx.eval_js("sumAndTag(19, 23, { ok: true })"),
        "42:{\"ok\":true}",
      )

      // Zero-copy Uint8Array in-place mutation inside register_value_fn
      ctx.register_value_fn("xorBytes", (c, args) => {
        if args.length() != 2 || args[0].kind() != @v8.Uint8Array {
          raise @v8.InvalidArgument(message="expected (Uint8Array, Number)")
        }
        let buf = args[0].to_buffer(c)
        defer buf.dispose()
        let mask = args[1].to_double(c).to_int()
        let n = buf.length()
        for i in 0..<n {
          let b = buf.get(i).to_int()
          buf.set(i, (b ^ mask).to_byte())
        }
        c.new_number(n.to_double())
      })
      assert_eq(
        ctx.eval_js(
          (
            #|(() => {
            #|  const u = new Uint8Array([0x10, 0x20, 0x30]);
            #|  const n = xorBytes(u, 0xFF);
            #|  return n + ':' + Array.from(u).join(',');
            #|})()
          ),
        ),
        "3:239,223,207",
      )

      // Primitive constructors: undefined, null, bool, number, string
      ctx.register_value_fn("makePrim", (c, args) => {
        let tag = args[0].to_string(c)
        match tag {
          "u" => c.undefined()
          "n" => c.null()
          "b" => c.new_bool(true)
          "d" => c.new_number(3.5)
          _ => c.new_string("str")
        }
      })
      assert_eq(
        ctx.eval_js(
          "[typeof makePrim('u'), makePrim('n') === null, makePrim('b') === true, makePrim('d') * 2, makePrim('s')].join('|')",
        ),
        "undefined|true|true|7|str",
      )

      // Error propagation from register_value_fn into JS catch
      ctx.register_value_fn("failTyped", (_c, _args) => {
        raise @v8.InvalidArgument(message="bad typed arg")
      })
      assert_eq(
        ctx.eval_js("try { failTyped(); 'no' } catch (e) { e.message }"),
        "InvalidArgument: bad typed arg",
      )
    })
  })
}

///|
async test "P1 U4+U5: setInterval/clearInterval, zero global hooks, and concurrent eval_js_async queueing" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // 1. setInterval ticks 3 times, clears itself, and resolves cleanly.
  //    Also verify ZERO `__mbt_v8_*` internal properties exist on globalThis!
  let interval_js =
    #|async function runInterval() {
    #|  const leaked = Object.getOwnPropertyNames(globalThis).filter(k => k.startsWith('__mbt_v8_'));
    #|  if (leaked.length > 0) return 'LEAKED:' + leaked.join(',');
    #|  return await new Promise((resolve) => {
    #|    let count = 0;
    #|    const id = setInterval((step) => {
    #|      count += step;
    #|      if (count >= 3) {
    #|        clearInterval(id);
    #|        resolve('ticks:' + count);
    #|      }
    #|    }, 5, 1);
    #|  });
    #|}
    #|runInterval()
  assert_eq(ctx.eval_js_async(interval_js), "ticks:3")

  // 2. Background setInterval does not hang once the evaluated Promise settles
  assert_eq(
    ctx.eval_js_async(
      (
        #|setInterval(() => {}, 10);
        #|Promise.resolve('settled-fast')
      ),
    ),
    "settled-fast",
  )

  // 3. Concurrent eval_js_async calls on the same Context serialize cleanly instead of erroring
  let results : Array[String] = []
  @async.with_task_group(group => {
    let t1 = group.spawn(() => {
      ctx.eval_js_async("new Promise(r => setTimeout(() => r('first'), 20))")
    })
    let t2 = group.spawn(() => {
      ctx.eval_js_async("new Promise(r => setTimeout(() => r('second'), 5))")
    })
    results.push(t1.wait())
    results.push(t2.wait())
  })
  assert_eq(results.length(), 2)
  assert_true(results.contains("first"))
  assert_true(results.contains("second"))
}

///|
async test "P1 §4.3: eval_esm_async supports top-level await in JS and .ts ES modules" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  let delay_ts =
    #|export function delayValue<T>(val: T, ms: number): Promise<T> {
    #|  return new Promise((resolve) => setTimeout(() => resolve(val), ms));
    #|}
  let main_ts =
    #|import { delayValue } from './delay.ts';
    #|const a: number = await delayValue(20, 10);
    #|const b: number = await delayValue(22, 10);
    #|export default `tla=${a + b}`;

  let res = ctx.eval_esm_async("main.ts", @utf8.encode(main_ts), (_ref, req) => {
    if req == "./delay.ts" {
      ("delay.ts", @utf8.encode(delay_ts))
    } else {
      raise @v8.ModuleError(
        message="not found: \{req}",
        stack="",
        line=-1,
        column=-1,
      )
    }
  })
  assert_eq(res, "tla=42")

  // Top-level await rejection surfaces as RuntimeError with exact .ts line number
  let failing_ts =
    #|import { delayValue } from './delay.ts';
    #|const tag: string = await delayValue('boom-tla', 5);
    #|throw new Error(tag);
  try
    ctx.eval_esm_async("fail_tla.ts", @utf8.encode(failing_ts), (_ref, req) => {
      if req == "./delay.ts" {
        ("delay.ts", @utf8.encode(delay_ts))
      } else {
        raise @v8.ModuleError(
          message="not found: \{req}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    })
  catch {
    @v8.RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("boom-tla"))
      assert_true(stack.contains("fail_tla.ts:3"))
    }
    other => fail("expected RuntimeError on TLA rejection, got \{other}")
  } noraise {
    v => fail("expected TLA rejection, got \{v}")
  }
}

///|
test "Audit Round 2: H1 malicious exception getters & M2 inner timeout isolation & M3 ESM toJSON error" {
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      // H1: Malicious `get name()` on thrown non-Error object must NOT hang or bypass timeout_ms
      try
        ctx.eval_js("throw { get name() { while (true) {} } };", timeout_ms=50)
      catch {
        @v8.RuntimeError(_) | @v8.ExecutionTerminated(_) => ()
        other =>
          fail("expected RuntimeError or ExecutionTerminated, got \{other}")
      } noraise {
        v => fail("expected error, got \{v}")
      }

      // H1: Malicious `toString()` on thrown object must NOT hang
      try
        ctx.eval_js("throw { toString() { while (true) {} } };", timeout_ms=50)
      catch {
        @v8.RuntimeError(_) | @v8.ExecutionTerminated(_) => ()
        other =>
          fail("expected RuntimeError or ExecutionTerminated, got \{other}")
      } noraise {
        v => fail("expected error, got \{v}")
      }

      // H1: Malicious `Error.prepareStackTrace` spinning during StackTrace extraction MUST be terminated by active watchdog!
      try
        ctx.eval_js(
          "Error.prepareStackTrace = () => { while (true) {} }; throw new Error('spin-stack');",
          timeout_ms=50,
        )
      catch {
        @v8.ExecutionTerminated(_) => ()
        other =>
          fail(
            "expected ExecutionTerminated on spinning prepareStackTrace, got \{other}",
          )
      } noraise {
        v => fail("expected ExecutionTerminated, got \{v}")
      }
      ignore(ctx.eval_js("delete Error.prepareStackTrace;"))
      assert_eq(ctx.eval_js("1 + 1"), "2")

      // M2: Caught inner eval timeout inside host callback must NOT poison outer eval!
      ctx.register_ctx_fn("tryInnerTimeout", (c, _args) => {
        try c.eval_js("while (true) {}", timeout_ms=30) catch {
          @v8.ExecutionTerminated(_) => "inner-caught"
          other => "unexpected:\{other}"
        } noraise {
          v => v
        }
      })
      assert_eq(
        ctx.eval_js("'outer:' + tryInnerTimeout()"),
        "outer:inner-caught",
      )

      // M3: Named-export ESM with throwing/spinning toJSON() must NOT silently return "undefined"
      try
        ctx.eval_esm(
          "bad_tojson.js",
          b"export const x = { toJSON() { throw new Error('tojson-boom'); } };",
          (_r, _q) => {
            raise @v8.ModuleError(message="none", stack="", line=-1, column=-1)
          },
          timeout_ms=100,
        )
      catch {
        @v8.RuntimeError(message~, ..) =>
          assert_true(message.contains("tojson-boom"))
        other => fail("expected RuntimeError from ESM toJSON(), got \{other}")
      } noraise {
        v => fail("expected ESM toJSON error, got \{v}")
      }
    })
  })
}

///|
test "Audit Round 2: H3 borrowed Context dispose, H4 failed register_fn, H5 SharedArrayBuffer & shrunk attach_global" {
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      // H4: Failed first register_fn must NOT corrupt live Context state
      try ctx.register_fn("", _args => "nope") catch {
        @v8.InvalidArgument(_) => ()
        other => fail("expected InvalidArgument on empty fn name, got \{other}")
      } noraise {
        _ => fail("expected empty fn name to fail")
      }

      // H3: Calling c.dispose() on borrowed Context view inside register_ctx_fn must NOT kill owning ctx!
      ctx.register_ctx_fn("dropBorrowed", (c, _args) => {
        c.dispose()
        "dropped-view"
      })
      assert_eq(ctx.eval_js("dropBorrowed()"), "dropped-view")
      // Owning ctx and its host callback remain completely alive!
      assert_eq(ctx.eval_js("dropBorrowed()"), "dropped-view")

      // H5a: SharedArrayBuffer V8Buffer::attach_global must NOT abort V8
      let sab_val = ctx.eval_value("new Uint8Array(new SharedArrayBuffer(8))")
      let sab_buf = sab_val.to_buffer(ctx)
      sab_buf.set(0, b'\x5A')
      sab_buf.attach_global(ctx, "sharedView")
      assert_eq(ctx.eval_js("sharedView[0]"), "90")
      sab_buf.dispose()
      sab_val.dispose()

      // H5b: Resizable ArrayBuffer shrunk past subarray offset must raise InvalidArgument on attach_global, not abort
      let rab_val = ctx.eval_value(
        (
          #|globalThis.rab2 = new ArrayBuffer(32, { maxByteLength: 64 });
          #|new Uint8Array(globalThis.rab2, 16, 8)
        ),
      )
      let rab_buf = rab_val.to_buffer(ctx)
      ignore(ctx.eval_js("globalThis.rab2.resize(8)"))
      try rab_buf.attach_global(ctx, "shrunkView") catch {
        @v8.InvalidArgument(_) => ()
        other =>
          fail("expected InvalidArgument on shrunk attach_global, got \{other}")
      } noraise {
        _ => fail("expected shrunk attach_global to fail cleanly")
      }
      rab_buf.dispose()
      rab_val.dispose()
    })
  })
}

///|
async test "Audit Round 2: H2 Function.prototype.call pollution, H6 same-turn interval cancel, M1/M5 async timeout & microtask OOM" {
  let iso = @v8.Isolate::new(max_heap_mb=24)
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  // H2: Pollute Function.prototype.call, Map.prototype, TypeError BEFORE installing timer bridge!
  ignore(
    ctx.eval_js(
      (
        #|globalThis.__origCall = Function.prototype.call;
        #|Function.prototype.call = function() { throw new Error('CALL_POLLUTED'); };
        #|Map.prototype.set = () => { throw new Error('MAP_POLLUTED'); };
        #|globalThis.TypeError = function() { return new Error('FAKE_TYPEERROR'); };
      ),
    ),
  )
  // Native C++ timer bridge must work completely unaffected AND clear cleanly without running polluted JS!
  let res = ctx.eval_js_async(
    (
      #|new Promise((resolve) => {
      #|  setTimeout((a, b) => resolve(a + b), 10, 'native-', 'timers-ok');
      #|})
    ),
    timeout_ms=500,
  )
  assert_eq(res, "native-timers-ok")
  ignore(ctx.eval_js("Function.prototype.call = globalThis.__origCall;"))

  // H6: Same-turn setInterval + clearInterval inside a setTimeout callback must NOT livelock
  try
    ctx.eval_js_async(
      (
        #|new Promise(() => {
        #|  setTimeout(() => {
        #|    const id = setInterval(() => {}, 5);
        #|    clearInterval(id);
        #|  }, 5);
        #|})
      ),
      timeout_ms=500,
    )
  catch {
    @v8.RuntimeError(message~, ..) =>
      assert_true(message.contains("no active timers"))
    other => fail("expected fast fail with no active timers, got \{other}")
  } noraise {
    v => fail("expected unsettled promise error, got \{v}")
  }

  // M5: eval_js_async timeout_ms preempts synchronous infinite loop in microtask & timer callback!
  try
    ctx.eval_js_async(
      "Promise.resolve().then(() => { while (true) {} })",
      timeout_ms=50,
    )
  catch {
    @v8.ExecutionTerminated(_) => ()
    other =>
      fail("expected ExecutionTerminated on microtask loop, got \{other}")
  } noraise {
    v => fail("expected ExecutionTerminated, got \{v}")
  }

  try
    ctx.eval_js_async(
      "new Promise(() => { setTimeout(() => { while (true) {} }, 5); })",
      timeout_ms=60,
    )
  catch {
    @v8.ExecutionTerminated(_) => ()
    other => fail("expected ExecutionTerminated on timer loop, got \{other}")
  } noraise {
    v => fail("expected ExecutionTerminated, got \{v}")
  }

  // M1: Microtask OOM surfaces cleanly as OutOfMemory instead of being swallowed
  try
    ctx.eval_js_async(
      (
        #|new Promise(() => {
        #|  Promise.resolve().then(() => {
        #|    const a = [];
        #|    while (true) a.push(new Array(10000).fill('oom-microtask'));
        #|  });
        #|})
      ),
    )
  catch {
    @v8.OutOfMemory(_) => ()
    other => fail("expected OutOfMemory on microtask OOM, got \{other}")
  } noraise {
    v => fail("expected OutOfMemory, got \{v}")
  }

  // Context remains completely reusable after microtask OOM and async timeouts!
  assert_eq(
    ctx.eval_js_async("Promise.resolve('all-hardened')"),
    "all-hardened",
  )

  // Timer flood cap (kMaxActiveTimers = 4096) prevents untrusted JS from spawning unbounded timers
  let flood_res = ctx.eval_js_async(
    (
      #|new Promise((resolve) => {
      #|  let hit = '';
      #|  try {
      #|    for (let i = 0; i < 4200; i++) {
      #|      setTimeout(() => {}, 60000);
      #|    }
      #|  } catch (e) {
      #|    hit = e.name + ':' + e.message;
      #|  }
      #|  resolve(hit);
      #|})
    ),
    timeout_ms=1000,
  )
  assert_true(flood_res.contains("RangeError"))
  assert_true(flood_res.contains("Too many active timers"))
}
