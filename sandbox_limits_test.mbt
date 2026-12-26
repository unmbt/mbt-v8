///|
test "sandbox: OOM combined with timeout_ms unwinds cleanly and Isolate remains reusable" {
  @v8.init_v8()
  @v8.Isolate::with_new(max_heap_mb=24, iso => {
    @v8.Context::with_new(iso, ctx => {
      try
        ctx.eval_js(
          "const a = []; while (true) { a.push('x'.repeat(1024 * 1024)); }",
          timeout_ms=5000,
        )
      catch {
        OutOfMemory(..) | ExecutionTerminated(..) => ()
        err => fail("expected OutOfMemory or ExecutionTerminated, got: \{err}")
      } noraise {
        _ => fail("expected OOM script to fail")
      }
      // Isolate must remain cleanly reusable after OOM/timeout unwind
      assert_eq(ctx.eval_js("20 + 22", timeout_ms=500), "42")
    })
  })
}

///|
test "sandbox: max_host_args_bytes enforces configurable ceiling on string host callbacks" {
  @v8.init_v8()
  // Invalid value <= 0 must raise InvalidArgument
  try @v8.Isolate::new(max_host_args_bytes=0) catch {
    InvalidArgument(..) => ()
    err => fail("expected InvalidArgument, got: \{err}")
  } noraise {
    iso => {
      iso.dispose()
      fail("expected max_host_args_bytes=0 to fail")
    }
  }

  @v8.Isolate::with_new(max_host_args_bytes=256, iso => {
    @v8.Context::with_new(iso, ctx => {
      ctx.register_fn("echo", args => {
        if args.length() > 0 {
          args[0]
        } else {
          ""
        }
      })
      assert_eq(ctx.eval_js("echo('hello')"), "hello")
      let caught = ctx.eval_js(
        (
          #|(() => {
          #|  try {
          #|    echo('a'.repeat(1024));
          #|    return 'NO_ERROR';
          #|  } catch (e) {
          #|    return (e instanceof RangeError) + ':' + e.message;
          #|  }
          #|})()
        ),
      )
      assert_true(caught.has_prefix("true:Host callback arguments exceed"))

      // Giant ConsString rope & oversized argc must be rejected in O(1)
      let rope_caught = ctx.eval_js(
        (
          #|(() => {
          #|  let s = 'a';
          #|  for (let i = 0; i < 22; i++) s = s + s;
          #|  try {
          #|    echo(s);
          #|    return 'NO_ERROR';
          #|  } catch (e) {
          #|    return (e instanceof RangeError) + ':' + e.message;
          #|  }
          #|})()
        ),
      )
      assert_true(rope_caught.has_prefix("true:Host callback arguments exceed"))

      let argc_caught = ctx.eval_js(
        (
          #|(() => {
          #|  try {
          #|    echo.apply(null, new Array(500));
          #|    return 'NO_ERROR';
          #|  } catch (e) {
          #|    return (e instanceof RangeError) + ':' + e.message;
          #|  }
          #|})()
        ),
      )
      assert_true(argc_caught.has_prefix("true:Host callback arguments exceed"))
    })
  })
}

///|
test "snapshot: create_snapshot enforces timeout_ms and max_heap_mb" {
  @v8.init_v8()
  // Invalid arguments rejected
  try @v8.create_snapshot(b"", timeout_ms=0) catch {
    InvalidArgument(..) => ()
    err => fail("expected InvalidArgument, got: \{err}")
  } noraise {
    _ => fail("expected timeout_ms=0 to fail")
  }
  try @v8.create_snapshot(b"", max_heap_mb=0) catch {
    InvalidArgument(..) => ()
    err => fail("expected InvalidArgument, got: \{err}")
  } noraise {
    _ => fail("expected max_heap_mb=0 to fail")
  }

  // Infinite loop during snapshot bootstrap times out cleanly
  try @v8.create_snapshot(b"while (true) {}", timeout_ms=50) catch {
    ExecutionTerminated(..) => ()
    err => fail("expected ExecutionTerminated, got: \{err}")
  } noraise {
    _ => fail("expected infinite loop snapshot bootstrap to time out")
  }

  // Malicious Error.stack getter infinite loop during error extraction times out cleanly
  try
    @v8.create_snapshot(
      b"const e = new Error('boom'); Object.defineProperty(e, 'stack', { get() { while (true) {} } }); throw e;",
      timeout_ms=50,
    )
  catch {
    ExecutionTerminated(..) => ()
    err =>
      fail(
        "expected ExecutionTerminated for hostile Error.stack getter, got: \{err}",
      )
  } noraise {
    _ => fail("expected hostile Error.stack getter snapshot bootstrap to fail")
  }

  // Unbounded allocation during snapshot bootstrap triggers OutOfMemory cleanly
  try
    @v8.create_snapshot(
      b"const a = []; while (true) { a.push('x'.repeat(1024 * 1024)); }",
      max_heap_mb=24,
    )
  catch {
    OutOfMemory(..) => ()
    err => fail("expected OutOfMemory, got: \{err}")
  } noraise {
    _ => fail("expected OOM snapshot bootstrap to fail")
  }

  // Valid snapshot with both guards enabled succeeds and loads cleanly
  let snap = @v8.create_snapshot(
    b"globalThis.__SNAP_GUARD_OK__ = 777;",
    timeout_ms=2000,
    max_heap_mb=64,
  )
  @v8.Isolate::with_new(snapshot=snap, iso => {
    @v8.Context::with_new(iso, ctx => {
      assert_eq(ctx.eval_js("globalThis.__SNAP_GUARD_OK__"), "777")
    })
  })
}

///|
test "watchdog: shared scheduler handles rapid timed evals and nested deadlines" {
  @v8.init_v8()
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      // Rapid timed short evals exercise fast O(log N) schedule/cancel path
      let mut sum = 0
      for i in 0..<100 {
        let out = ctx.eval_js("\{i} + 1", timeout_ms=500)
        if out == "\{i + 1}" {
          sum += 1
        }
      }
      assert_eq(sum, 100)

      // Nested EvalGuard: inner tighter timeout fires and unwinds without killing outer
      ctx.register_ctx_fn("runInnerLoop", (c, _args) => {
        try c.eval_js("while (true) {}", timeout_ms=40) catch {
          ExecutionTerminated(..) => "INNER_TIMED_OUT"
          err => "UNEXPECTED:\{err}"
        } noraise {
          _ => "DID_NOT_TIMEOUT"
        }
      })
      let outer_res = ctx.eval_js(
        "runInnerLoop() + ':OUTER_OK'",
        timeout_ms=3000,
      )
      assert_eq(outer_res, "INNER_TIMED_OUT:OUTER_OK")
    })
  })
}

///|
test "host_fn: register_fn and register_ctx_fn propagate JS error subclasses safely" {
  @v8.init_v8()
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      ctx.register_fn("throwType", _args => {
        raise @v8.InvalidArgument(message="TypeError: bad input")
      })
      ctx.register_ctx_fn("throwRange", (_c, _args) => {
        raise @v8.RuntimeError(
          message="RangeError: out of bounds",
          stack="",
          line=-1,
          column=-1,
        )
      })
      ctx.register_fn("throwSpoof", _args => {
        raise @v8.InternalError(message="spoof): TypeError: fake")
      })

      assert_eq(
        ctx.eval_js(
          "(() => { try { throwType(); } catch (e) { return (e instanceof TypeError) + '|' + e.message; } })()",
        ),
        "true|bad input",
      )
      assert_eq(
        ctx.eval_js(
          "(() => { try { throwRange(); } catch (e) { return (e instanceof RangeError) + '|' + e.message; } })()",
        ),
        "true|out of bounds",
      )
      assert_eq(
        ctx.eval_js(
          "(() => { try { throwSpoof(); } catch (e) { return (e instanceof TypeError) + '|' + (e instanceof Error); } })()",
        ),
        "false|true",
      )
    })
  })
}

///|
test "buffer: V8Buffer::read_bytes rejects negative offset without masking IsolateDisposed" {
  @v8.init_v8()
  @v8.Isolate::with_new(iso => {
    let buf = iso.buffer_from_bytes(b"abcd")
    try buf.read_bytes(offset=-1) catch {
      InvalidArgument(..) => ()
      err => fail("expected InvalidArgument for negative offset, got: \{err}")
    } noraise {
      _ => fail("expected negative offset to fail")
    }
    buf.dispose()
    try buf.read_bytes(offset=0) catch {
      IsolateDisposed(..) => ()
      err => fail("expected IsolateDisposed on disposed buffer, got: \{err}")
    } noraise {
      _ => fail("expected disposed buffer read to fail")
    }
    try buf.read_bytes(offset=-1) catch {
      IsolateDisposed(..) => ()
      err =>
        fail(
          "expected IsolateDisposed on disposed buffer even with negative offset, got: \{err}",
        )
    } noraise {
      _ => fail("expected disposed buffer read(offset=-1) to fail")
    }
  })
}

///|
test "sandbox: max_stack_kb tightens JS recursion depth cleanly" {
  @v8.init_v8()
  try @v8.Isolate::new(max_stack_kb=32) catch {
    InvalidArgument(..) => ()
    err => fail("expected InvalidArgument for max_stack_kb=32, got: \{err}")
  } noraise {
    iso => {
      iso.dispose()
      fail("expected max_stack_kb=32 to fail")
    }
  }

  let depth_script =
    #|(() => {
    #|  let d = 0;
    #|  function f() { d++; return f(); }
    #|  try { f(); } catch (e) {
    #|    if (!(e instanceof RangeError)) return -1;
    #|    return d;
    #|  }
    #|  return -2;
    #|})()
  let mut tight_depth = 0.0
  let mut default_depth = 0.0
  @v8.Isolate::with_new(max_stack_kb=128, iso => {
    @v8.Context::with_new(iso, ctx => {
      let v = ctx.eval_value(depth_script)
      defer v.dispose()
      tight_depth = v.to_double(ctx)
      // Isolate remains healthy after stack overflow RangeError, including re-entrant host eval
      ctx.register_ctx_fn("reenter", (c, _args) => c.eval_js("40 + 2"))
      assert_eq(ctx.eval_js("reenter()"), "42")
    })
  })
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      let v = ctx.eval_value(depth_script)
      defer v.dispose()
      default_depth = v.to_double(ctx)
    })
  })
  assert_true(tight_depth > 0.0)
  assert_true(default_depth > tight_depth)
}
