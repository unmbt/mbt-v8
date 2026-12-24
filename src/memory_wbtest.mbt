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
