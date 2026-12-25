///|
test "V8Value kind classification covers all 11 kinds and conversions" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  let v_undef = ctx.eval_value("undefined")
  assert_eq(v_undef.kind(), Undefined)
  assert_eq(v_undef.to_bool(ctx), false)
  v_undef.dispose()

  let v_null = ctx.eval_value("null")
  assert_eq(v_null.kind(), Null)
  inspect(v_null.to_json(ctx), content="null")
  v_null.dispose()

  let v_bool = ctx.eval_value("true")
  assert_eq(v_bool.kind(), Boolean)
  assert_eq(v_bool.to_bool(ctx), true)
  v_bool.dispose()

  let v_num = ctx.eval_value("3.25")
  assert_eq(v_num.kind(), Number)
  assert_eq(v_num.to_double(ctx), 3.25)
  v_num.dispose()

  let v_bigint = ctx.eval_value("12345678901234567890n")
  assert_eq(v_bigint.kind(), BigInt)
  inspect(v_bigint.to_string(ctx), content="12345678901234567890")
  v_bigint.dispose()

  let v_str = ctx.eval_value("'hello-世界'")
  assert_eq(v_str.kind(), String)
  inspect(v_str.to_string(ctx), content="hello-世界")
  inspect(@utf8.decode_lossy(v_str.to_bytes(ctx)), content="hello-世界")
  v_str.dispose()

  let v_sym = ctx.eval_value("Symbol('k')")
  assert_eq(v_sym.kind(), Symbol)
  v_sym.dispose()

  let v_obj = ctx.eval_value("({ a: 1, b: 'x' })")
  assert_eq(v_obj.kind(), Object)
  inspect(v_obj.to_json(ctx), content="{\"a\":1,\"b\":\"x\"}")
  v_obj.dispose()

  let v_arr = ctx.eval_value("[10, 20, 30]")
  assert_eq(v_arr.kind(), Array)
  inspect(v_arr.to_json(ctx), content="[10,20,30]")
  v_arr.dispose()

  let v_fn = ctx.eval_value("(x) => x + 1")
  assert_eq(v_fn.kind(), Function)
  v_fn.dispose()

  let v_u8 = ctx.eval_value("new Uint8Array([0xde, 0xad, 0xbe, 0xef])")
  assert_eq(v_u8.kind(), Uint8Array)
  let raw = v_u8.to_bytes(ctx)
  assert_eq(raw, b"\xde\xad\xbe\xef")
  v_u8.dispose()

  ctx.dispose()
  iso.dispose()
}

///|
test "V8Value rejects cross-isolate use and disposed access" {
  let iso1 = @v8.Isolate::new()
  let iso2 = @v8.Isolate::new()
  let ctx1 = @v8.Context::new(iso1)
  let ctx2 = @v8.Context::new(iso2)

  let v1 = ctx1.eval_value("'from-iso1'")
  try v1.to_string(ctx2) catch {
    InvalidArgument(message~) =>
      assert_true(message.contains("different Isolate"))
    other =>
      fail("expected InvalidArgument for cross-isolate access, got: \{other}")
  } noraise {
    res => fail("expected InvalidArgument, got: \{res}")
  }

  v1.dispose()
  v1.dispose() // idempotent
  assert_eq(v1.kind(), Undefined)
  try v1.to_string(ctx1) catch {
    IsolateDisposed(_) => ()
    other => fail("expected IsolateDisposed for disposed value, got: \{other}")
  } noraise {
    res => fail("expected IsolateDisposed, got: \{res}")
  }

  ctx1.dispose()
  ctx2.dispose()
  iso1.dispose()
  iso2.dispose()
}

///|
test "register_fn handles zero args, multi args, unicode, and captured state" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  let counter = Ref(0)

  ctx.register_fn("next_id", _args => {
    counter.val = counter.val + 1
    "id-\{counter.val}"
  })

  ctx.register_fn("join_args", args => {
    let sb = StringBuilder(capacity=32)
    for i in 0..<args.length() {
      if i > 0 {
        sb.write_char('|')
      }
      sb.write_string(args[i])
    }
    sb.to_string()
  })

  inspect(ctx.eval_js("next_id() + ',' + next_id()"), content="id-1,id-2")
  inspect(ctx.eval_js("join_args()"), content="")
  inspect(
    ctx.eval_js("join_args('你好', 42, true, '🚀')"),
    content="你好|42|true|🚀",
  )

  ctx.dispose()
  iso.dispose()
}

///|
test "register_fn supports re-entrant JS -> MoonBit -> JS calls" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  ctx.register_fn("fnB", args => {
    let n = if args.length() > 0 { args[0] } else { "0" }
    "b(\{n})"
  })

  ctx.register_fn("fnA", args => {
    let x = if args.length() > 0 { args[0] } else { "0" }
    let inner = ctx.eval_js("fnB(\{x} + 1)")
    "a->\{inner}"
  })

  inspect(ctx.eval_js("fnA(41)"), content="a->b(42)")

  ctx.dispose()
  iso.dispose()
}

///|
test "register_fn propagates V8Error bidirectionally between MoonBit and JS" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  ctx.register_fn("boom_host", args => {
    let detail = if args.length() > 0 { args[0] } else { "default" }
    raise @v8.V8Error::InvalidArgument(message="host-failed:\{detail}")
  })

  // Case 1: Caught inside JS try/catch
  let caught = ctx.eval_js(
    "try { boom_host('alpha'); 'nope' } catch (e) { 'js-caught:' + e.message }",
  )
  assert_true(caught.contains("js-caught:"))
  assert_true(caught.contains("host-failed:alpha"))

  // Case 2: Uncaught in JS -> propagates back out to MoonBit catch
  try ctx.eval_js("boom_host('beta')", filename="host_err.js") catch {
    RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("host-failed:beta"))
      assert_true(stack.contains("host_err.js"))
    }
    other => fail("expected RuntimeError, got: \{other}")
  } noraise {
    res => fail("expected RuntimeError, got: \{res}")
  }

  ctx.dispose()
  iso.dispose()
}

///|
test "register_fn isolates callbacks across concurrent isolates" {
  let iso1 = @v8.Isolate::new()
  let iso2 = @v8.Isolate::new()
  let ctx1 = @v8.Context::new(iso1)
  let ctx2 = @v8.Context::new(iso2)

  ctx1.register_fn("who", _args => "from-iso-1")
  ctx2.register_fn("who", _args => "from-iso-2")

  inspect(ctx1.eval_js("who()"), content="from-iso-1")
  inspect(ctx2.eval_js("who()"), content="from-iso-2")

  iso1.dispose()
  // iso2's host registry remains completely intact after iso1 disposal
  inspect(ctx2.eval_js("who()"), content="from-iso-2")

  ctx1.dispose()
  ctx2.dispose()
  iso2.dispose()
}
