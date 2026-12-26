///|
test "basic arithmetic, objects, closures, and persistent context state" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  inspect(ctx.eval_js("1 + 2 * 3"), content="7")
  inspect(
    ctx.eval_js("JSON.stringify({ a: 1, b: [2, 3] })"),
    content="{\"a\":1,\"b\":[2,3]}",
  )
  ignore(
    ctx.eval_js(
      "function makeCounter(start) { let n = start; return () => ++n; } const inc = makeCounter(10);",
    ),
  )
  inspect(ctx.eval_js("inc()"), content="11")
  inspect(ctx.eval_js("inc()"), content="12")
  ctx.dispose()
  iso.dispose()
}

///|
test "unicode strings, emoji, and eval_js_utf8 round-trip" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  inspect(
    ctx.eval_js("'你好，V8！🚀🎉'"),
    content="你好，V8！🚀🎉",
  )
  inspect(ctx.eval_js("Array.from('🚀🎉').length"), content="2")
  let raw = ctx.eval_js_utf8(b"'utf8-' + (20 + 22)", filename="bytes.js")
  inspect(@utf8.decode_lossy(raw), content="utf8-42")
  ctx.dispose()
  iso.dispose()
}

///|
test "large string (> 64 KB) round-trip" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  // Build a 100,000-byte JS payload and verify full length round-trip across FFI
  let payload = String::make(70000, 'a')
  let code = "const s = '\{payload}'; s.length + ':' + s.slice(0, 4) + ':' + s.slice(-4)"
  inspect(ctx.eval_js(code), content="70000:aaaa:aaaa")
  let big_out = ctx.eval_js("'x'.repeat(80000)")
  assert_eq(big_out.length(), 80000)
  ctx.dispose()
  iso.dispose()
}

///|
test "multiline syntax error reports exact line and column" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  // Line 5, column 7 has an unexpected '=' token: "const = 1;"
  let bad_code =
    #|const a = 1;
    #|const b = 2;
    #|const c = 3;
    #|const d = 4;
    #|const = 1;
  try ctx.eval_js(bad_code, filename="syntax_case.js") catch {
    SyntaxError(message~, line~, column~, ..) => {
      assert_true(message.contains("Unexpected token"))
      assert_eq(line, 5)
      assert_eq(column, 7)
    }
    other => fail("expected SyntaxError, got: \{other}")
  } noraise {
    res => fail("expected SyntaxError, got result: \{res}")
  }
  ctx.dispose()
  iso.dispose()
}

///|
test "multiline runtime error reports exact line, column, filename, and stack" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  let script =
    #|function inner() {
    #|  const x = 1;
    #|  const y = 2;
    #|  throw new Error("boom");
    #|}
    #|inner();
  try ctx.eval_js(script, filename="boom.js") catch {
    RuntimeError(message~, stack~, line~, column~) => {
      assert_true(message.contains("boom"))
      assert_eq(line, 4)
      assert_true(column >= 1)
      assert_true(stack.contains("boom.js:4"))
      assert_true(stack.contains("inner"))
    }
    other => fail("expected RuntimeError, got: \{other}")
  } noraise {
    res => fail("expected RuntimeError, got result: \{res}")
  }
  ctx.dispose()
  iso.dispose()
}

///|
test "serial creation and disposal of 20 isolates" {
  for i in 0..<20 {
    let iso = @v8.Isolate::new()
    let ctx = @v8.Context::new(iso)
    let res = ctx.eval_js("\{i} * 2 + 1")
    assert_eq(res, "\{i * 2 + 1}")
    ctx.dispose()
    iso.dispose()
  }
}

///|
test "interleaved multiple isolates and contexts are strictly isolated" {
  let iso1 = @v8.Isolate::new()
  let iso2 = @v8.Isolate::new()
  let ctx1a = @v8.Context::new(iso1)
  let ctx1b = @v8.Context::new(iso1)
  let ctx2 = @v8.Context::new(iso2)

  ignore(ctx1a.eval_js("globalThis.tag = 'iso1-a'"))
  ignore(ctx1b.eval_js("globalThis.tag = 'iso1-b'"))
  ignore(ctx2.eval_js("globalThis.tag = 'iso2'"))

  inspect(ctx1a.eval_js("globalThis.tag"), content="iso1-a")
  inspect(ctx1b.eval_js("globalThis.tag"), content="iso1-b")
  inspect(ctx2.eval_js("globalThis.tag"), content="iso2")

  // Interleaved disposal order
  ctx1b.dispose()
  iso2.dispose()
  ctx2.dispose()
  inspect(ctx1a.eval_js("globalThis.tag"), content="iso1-a")
  ctx1a.dispose()
  iso1.dispose()
}

///|
test "dispose is idempotent and post-dispose calls return IsolateDisposed" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  inspect(ctx.eval_js("40 + 2"), content="42")

  // Dispose isolate twice (idempotent) while context handle still exists
  iso.dispose()
  iso.dispose()

  try ctx.eval_js("1 + 1") catch {
    IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed on ctx.eval_js, got: \{other}")
  } noraise {
    res => fail("expected IsolateDisposed, got: \{res}")
  }

  try @v8.Context::new(iso) catch {
    IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed on Context::new, got: \{other}")
  } noraise {
    _ => fail("expected IsolateDisposed on Context::new")
  }

  // Disposing context after isolate is safe & idempotent (ref_count drops to 0 here)
  ctx.dispose()
  ctx.dispose()
}

///|
test "context dispose blocks subsequent eval while isolate remains usable" {
  let iso = @v8.Isolate::new()
  let ctx1 = @v8.Context::new(iso)
  ctx1.dispose()

  try ctx1.eval_js("1 + 1") catch {
    IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed on disposed ctx, got: \{other}")
  } noraise {
    res => fail("expected IsolateDisposed, got: \{res}")
  }

  let ctx2 = @v8.Context::new(iso)
  inspect(ctx2.eval_js("'still-alive'"), content="still-alive")
  ctx2.dispose()
  iso.dispose()
}

///|
test "runtime SyntaxError and non-Error throws are cleanly mapped" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  try ctx.eval_js("eval('const = 1')", filename="dyn_syntax.js") catch {
    SyntaxError(message~, ..) => assert_true(message.contains("Unexpected"))
    other => fail("expected SyntaxError from eval(), got: \{other}")
  } noraise {
    res => fail("expected SyntaxError, got: \{res}")
  }

  try ctx.eval_js("throw 'plain-boom'", filename="plain_throw.js") catch {
    RuntimeError(message~, ..) => assert_true(message.contains("plain-boom"))
    other => fail("expected RuntimeError for string throw, got: \{other}")
  } noraise {
    res => fail("expected RuntimeError, got: \{res}")
  }

  ctx.dispose()
  iso.dispose()
}

///|
test "finalizers safely clean up undisposed context after isolate dispose" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  inspect(ctx.eval_js("'ok'"), content="ok")
  // Intentionally dispose isolate first and let ctx be finalized by MoonBit RC/GC
  iso.dispose()
}

///|
test "V8 15.9 embedded ICU Intl works without external icudtl.dat" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  inspect(
    ctx.eval_js(
      "new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(1234.5)",
    ),
    content="$1,234.50",
  )
  inspect(
    ctx.eval_js(
      "new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date(Date.UTC(2026, 11, 26)))",
    ),
    content="12/26/2026",
  )
  inspect(
    ctx.eval_js("new Intl.Collator('en-US').compare('apple', 'banana') < 0"),
    content="true",
  )
  ctx.dispose()
  iso.dispose()
}

///|
test "V8 15.9 Temporal, WebAssembly, and modern ES2025/2026 built-ins work" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  inspect(
    ctx.eval_js(
      "Temporal.PlainDate.from('2026-12-26').add({ days: 5 }).toString()",
    ),
    content="2026-12-31",
  )
  inspect(
    ctx.eval_js(
      "Temporal.Instant.from('2026-12-26T00:00:00Z').toZonedDateTimeISO('UTC').year",
    ),
    content="2026",
  )
  inspect(
    ctx.eval_js(
      "const wasmBytes = new Uint8Array([0x00,0x61,0x73,0x6d,0x01,0x00,0x00,0x00,0x01,0x07,0x01,0x60,0x02,0x7f,0x7f,0x01,0x7f,0x03,0x02,0x01,0x00,0x07,0x07,0x01,0x03,0x61,0x64,0x64,0x00,0x00,0x0a,0x09,0x01,0x07,0x00,0x20,0x00,0x20,0x01,0x6a,0x0b]); new WebAssembly.Instance(new WebAssembly.Module(wasmBytes)).exports.add(19, 23)",
    ),
    content="42",
  )
  inspect(
    ctx.eval_js(
      "JSON.stringify([Error.isError(new TypeError()), RegExp.escape('a.b'), new Float16Array([1.5])[0], Math.sumPrecise([1e20, 1, -1e20]), Uint8Array.fromBase64('SGk=').length])",
    ),
    content="[true,\"\\\\x61\\\\.b\",1.5,1,2]",
  )
  ctx.dispose()
  iso.dispose()
}
