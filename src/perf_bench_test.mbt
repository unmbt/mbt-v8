///|
fn make_benchmark_script() -> String {
  let sb = StringBuilder(capacity=4096)
  for i in 0..<25 {
    sb.write_string(
      "function compute_\{i}(n) { let s = 0; for (let k = 0; k < n; k++) { s += (k * \{i + 1}) % 97; } return s; }\n",
    )
  }
  sb.write_string("compute_24(200)\n")
  sb.to_string()
}

///|
test "bench: bare Isolate vs Heap Snapshot cold start" (b : @bench.T) {
  let bootstrap =
    #|globalThis.APP_DATA = Array.from({ length: 500 }, (_, i) => ({ id: i, label: 'item-' + i }));
    #|globalThis.lookupItem = function(i) { return globalThis.APP_DATA[i].label; };
  let snap = try! @v8.create_snapshot(@utf8.encode(bootstrap))

  b.bench(name="isolate_cold_start_bare", count=20U, () => {
    let iso = try! @v8.Isolate::new()
    let ctx = try! @v8.Context::new(iso)
    let _ = try! ctx.eval_js(bootstrap)
    let res = try! ctx.eval_js("lookupItem(42)")
    b.keep(res)
    ctx.dispose()
    iso.dispose()
  })

  b.bench(name="isolate_cold_start_snapshot", count=20U, () => {
    let iso = try! @v8.Isolate::new(snapshot=snap)
    let ctx = try! @v8.Context::new(iso)
    let res = try! ctx.eval_js("lookupItem(42)")
    b.keep(res)
    ctx.dispose()
    iso.dispose()
  })
}

///|
test "bench: source compile vs Code Cache execution" (b : @bench.T) {
  let iso = try! @v8.Isolate::new()
  let ctx = try! @v8.Context::new(iso)
  let script_str = make_benchmark_script()
  let script_utf8 = @utf8.encode(script_str)
  let cache = try! iso.compile_code_cache(script_utf8, eager=true)
  let placeholder = Bytes::make(script_utf8.length(), b' ')

  b.bench(name="eval_source_compile", count=200U, () => {
    let res = try! ctx.eval_js_utf8(script_utf8)
    b.keep(res)
  })

  b.bench(name="eval_with_code_cache", count=200U, () => {
    let res = try! ctx.eval_with_code_cache(placeholder, cache)
    b.keep(res)
  })

  ctx.dispose()
  iso.dispose()
}

///|
test "bench: UTF-8 transcode path vs UTF-16 direct FFI throughput" (
  b : @bench.T,
) {
  let iso = try! @v8.Isolate::new()
  let ctx = try! @v8.Context::new(iso)
  // Heavy CJK + Emoji payload (~4 KB) to stress string marshaling across FFI
  let unit = "性能测试🚀MoonBit引擎绑定 café "
  let sb = StringBuilder(capacity=4096)
  sb.write_string("'")
  for _ in 0..<120 {
    sb.write_string(unit)
  }
  sb.write_string("'")
  let payload = sb.to_string()

  b.bench(name="eval_utf8_transcode_path", count=500U, () => {
    let res_bytes = try! ctx.eval_js_utf8(@utf8.encode(payload))
    let res = @utf8.decode_lossy(res_bytes)
    b.keep(res)
  })

  b.bench(name="eval_utf16_direct_path", count=500U, () => {
    let res = try! ctx.eval_js(payload)
    b.keep(res)
  })

  ctx.dispose()
  iso.dispose()
}
