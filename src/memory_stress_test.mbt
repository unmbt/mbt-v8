///|
/// Phase 2 mandatory memory safety & dual-GC stress test suite.
/// Must pass with 0 UAF, 0 double-free, and 0 memory leaks under AddressSanitizer.
test "out-of-order disposal: isolate and context disposed before V8Values" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  let vals : Array[@v8.V8Value] = []
  for i in 0..<10 {
    vals.push(ctx.eval_value("({ idx: \{i}, label: 'item-\{i}' })"))
  }

  // Intentionally dispose Isolate FIRST, then Context, while all 10 V8Values still live!
  iso.dispose()
  ctx.dispose()

  // Attempting to read values must fail cleanly with IsolateDisposed (never UAF)
  for i in 0..<vals.length() {
    try vals[i].to_json(ctx) catch {
      IsolateDisposed(_) => ()
      other => fail("expected IsolateDisposed, got: \{other}")
    } noraise {
      res => fail("expected IsolateDisposed, got: \{res}")
    }
  }

  // Explicitly dispose half; leave the remaining half for MoonBit GC finalizers
  for i in 0..<5 {
    vals[i].dispose()
    vals[i].dispose() // idempotent
  }
}

///|
test "re-entrant host callbacks and bidirectional errors stress (200 rounds)" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  ctx.register_fn("leaf", args => {
    let n = if args.length() > 0 { args[0] } else { "0" }
    if n == "err" {
      raise @v8.V8Error::RuntimeError(
        message="leaf-fail",
        stack="",
        line=-1,
        column=-1,
      )
    }
    "leaf:\{n}"
  })

  ctx.register_fn("mid", args => {
    let n = if args.length() > 0 { args[0] } else { "0" }
    ctx.eval_js("leaf('\{n}')")
  })

  for i in 0..<200 {
    let res = ctx.eval_js("mid(\{i})")
    assert_eq(res, "leaf:\{i}")
    let caught = ctx.eval_js(
      "try { mid('err') } catch (e) { 'ok:' + e.message }",
    )
    assert_true(caught.contains("leaf-fail"))
  }

  // Leave ctx & iso to finalizers in reverse order (iso disposed first)
  iso.dispose()
}

///|
test "10,000 iterations eval + V8Value + host callback + out-of-order GC stress" {
  // 20 epochs x 500 iterations = 10,000 rounds
  let epochs = 20
  let per_epoch = 500
  let mut total_rounds = 0

  for epoch in 0..<epochs {
    let iso = @v8.Isolate::new()
    let ctx = @v8.Context::new(iso)
    let call_count = Ref(0)

    ctx.register_fn("host_add", args => {
      call_count.val = call_count.val + 1
      let a = if args.length() > 0 { args[0] } else { "" }
      let b = if args.length() > 1 { args[1] } else { "" }
      "\{a}+\{b}"
    })

    let retained : Array[@v8.V8Value] = []

    for i in 0..<per_epoch {
      let s = ctx.eval_js("host_add('e\{epoch}', \{i})")
      if i == 0 {
        assert_eq(s, "e\{epoch}+0")
      }
      let v = ctx.eval_value("({ e: \{epoch}, i: \{i} })")
      if i % 100 == 0 {
        // Keep a few values alive past iso.dispose() to exercise out-of-order finalizers
        retained.push(v)
      } else {
        ignore(v.to_json(ctx))
        if i % 2 == 0 {
          v.dispose()
        }
        // odd i left for MoonBit RC/GC finalizer
      }
      total_rounds += 1
    }

    assert_eq(call_count.val, per_epoch)

    // Alternate disposal patterns across epochs:
    // - epoch % 3 == 0: out-of-order explicit (iso first, then ctx, then half of retained)
    // - epoch % 3 == 1: normal explicit (retained, then ctx, then iso)
    // - epoch % 3 == 2: rely entirely on MoonBit GC finalizers (tests automatic host_cleanup_isolate)
    if epoch % 3 == 0 {
      iso.dispose()
      ctx.dispose()
      for j in 0..<retained.length() {
        if j % 2 == 0 {
          retained[j].dispose()
        }
      }
    } else if epoch % 3 == 1 {
      for v in retained {
        v.dispose()
      }
      ctx.dispose()
      iso.dispose()
    } else {
      // Drop iso, ctx, retained without explicit dispose() -> all cleaned by finalizers
      ignore(retained.length())
    }
  }

  assert_eq(total_rounds, 10000)
}
