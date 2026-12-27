///|
/// Build a large (~220 KB) JS payload so cold-Isolate compilation time is
/// meaningfully separated from V8's in-Isolate compilation cache.
fn make_heavy_script() -> String {
  let sb = StringBuilder(capacity=262144)
  for i in 0..<400 {
    sb.write_string(
      "function compute_\{i}(n) { let s = \{i}; for (let k = 0; k < n; k++) { s = (s * 31 + (k ^ \{i})) | 0; } return s; }\n",
    )
    sb.write_string(
      "const table_\{i} = { id: \{i}, tag: 'module_entry_\{i}_payload_padding_abcdefghij', fn: compute_\{i} };\n",
    )
  }
  sb.write_string("table_399.fn(50) + table_0.id\n")
  sb.to_string()
}

///|
/// Build a heavy (~240 KB) bootstrap script pre-populating global libraries and
/// data structures so Heap Snapshot cold-start savings are accurately measured.
fn make_heavy_snapshot_bootstrap() -> String {
  let sb = StringBuilder(capacity=262144)
  sb.write_string("globalThis.REGISTRY = Object.create(null);\n")
  for i in 0..<300 {
    sb.write_string(
      "globalThis.REGISTRY['k_\{i}'] = { id: \{i}, vals: [\{i}, \{i + 1}, \{i + 2}, \{i + 3}], calc(x) { return (x + \{i}) * 3; } };\n",
    )
  }
  sb.write_string(
    "globalThis.APP_DATA = Array.from({ length: 4000 }, (_, i) => ({ id: i, label: 'item-' + i, bucket: i % 32 }));\n",
  )
  sb.write_string(
    "globalThis.lookupItem = function(i) { return globalThis.APP_DATA[i].label + ':' + globalThis.REGISTRY['k_42'].calc(i); };\n",
  )
  sb.to_string()
}

///|
test "bench: bare Isolate vs Heap Snapshot cold start (heavy bootstrap)" (
  b : @bench.T,
) {
  let bootstrap = make_heavy_snapshot_bootstrap()
  let snap = try! @v8.create_snapshot(@utf8.encode(bootstrap))

  b.bench(name="isolate_cold_start_bare_heavy", count=10U, () => {
    let iso = try! @v8.Isolate::new()
    let ctx = try! @v8.Context::new(iso)
    let _ = try! ctx.eval_js(bootstrap)
    let res = try! ctx.eval_js("lookupItem(42)")
    b.keep(res)
    ctx.dispose()
    iso.dispose()
  })

  b.bench(name="isolate_cold_start_snapshot_heavy", count=10U, () => {
    let iso = try! @v8.Isolate::new(snapshot=snap)
    let ctx = try! @v8.Context::new(iso)
    let res = try! ctx.eval_js("lookupItem(42)")
    b.keep(res)
    ctx.dispose()
    iso.dispose()
  })
}

///|
test "bench: cold Isolate source compile vs Code Cache execution" (b : @bench.T) {
  let script_str = make_heavy_script()
  let script_utf8 = @utf8.encode(script_str)
  let cache = try! @v8.Isolate::with_new(iso => {
    iso.compile_code_cache(script_utf8, eager=true)
  })
  let placeholder = Bytes::make(script_utf8.length(), b' ')

  // Fresh Isolate per iteration eliminates V8's in-Isolate compilation cache bias.
  b.bench(name="cold_isolate_source_compile", count=15U, () => {
    let iso = try! @v8.Isolate::new()
    let ctx = try! @v8.Context::new(iso)
    let res = try! ctx.eval_js_utf8(script_utf8)
    b.keep(res)
    ctx.dispose()
    iso.dispose()
  })

  b.bench(name="cold_isolate_code_cache", count=15U, () => {
    let iso = try! @v8.Isolate::new()
    let ctx = try! @v8.Context::new(iso)
    let res = try! ctx.eval_with_code_cache(placeholder, cache)
    b.keep(res)
    ctx.dispose()
    iso.dispose()
  })
}

///|
/// Build a ~1 MB ESM module bundle simulating a production SSR framework chunk
/// to benchmark cold-Isolate `load_esm` (source) vs `load_esm_with_cache`.
fn make_heavy_esm_bundle() -> Bytes {
  let sb = StringBuilder(capacity=1_100_000)
  sb.write_string("const COMPONENTS = Object.create(null);\n")
  for i in 0..<4500 {
    sb.write_string(
      "function render_section_\{i}(props) { const h = ((props.id * 31 + \{i}) ^ (props.depth << 2)) | 0; return `<section data-k=\"sec_\{i}\" data-h=\"${h}\">${props.title}</section>`; }\n",
    )
    sb.write_string("COMPONENTS['sec_\{i}'] = render_section_\{i};\n")
  }
  sb.write_string(
    "export default { render(id, title) { return COMPONENTS['sec_4499']({ id, depth: 2, title }); } };\n",
  )
  @utf8.encode(sb.to_string())
}

///|
test "bench: cold Isolate ESM load from source vs Module Code Cache (~1 MB bundle)" (
  b : @bench.T,
) {
  let esm_src = make_heavy_esm_bundle()
  let esm_cache = try! @v8.Isolate::with_new(iso => {
    iso.compile_module_code_cache("ssr-entry.mjs", esm_src, eager=true)
  })
  let no_dep = (_ref : String, spec : String) => {
    raise @v8.V8Error::ModuleError(
      message="unexpected dep: \{spec}",
      stack="",
      line=-1,
      column=-1,
    )
  }
  let no_dep_cached = (_ref : String, spec : String) => {
    raise @v8.V8Error::ModuleError(
      message="unexpected dep: \{spec}",
      stack="",
      line=-1,
      column=-1,
    )
  }

  b.bench(name="cold_isolate_esm_source_1mb", count=5U, () => {
    let iso = try! @v8.Isolate::new()
    let ctx = try! @v8.Context::new(iso)
    let (ev, ns) = try! ctx.load_esm(
      "ssr-entry.mjs",
      esm_src,
      no_dep,
      persist_modules=false,
    )
    try! ctx.perform_microtask_checkpoint()
    let def_obj = try! ns.get_property(ctx, "default")
    let render_fn = try! def_obj.get_property(ctx, "render")
    let id_v = try! ctx.new_int32(7)
    let title_v = try! ctx.new_string("ciallo")
    let out_v = try! render_fn.call(ctx, def_obj, [id_v, title_v])
    let html = try! out_v.to_string(ctx)
    b.keep(html)
    out_v.dispose()
    title_v.dispose()
    id_v.dispose()
    render_fn.dispose()
    def_obj.dispose()
    ev.dispose()
    ns.dispose()
    ctx.dispose()
    iso.dispose()
  })

  b.bench(name="cold_isolate_esm_code_cache_1mb", count=5U, () => {
    let iso = try! @v8.Isolate::new()
    let ctx = try! @v8.Context::new(iso)
    let (ev, ns) = try! ctx.load_esm_with_cache(
      "ssr-entry.mjs",
      esm_src,
      entry_code_cache=esm_cache,
      no_dep_cached,
      persist_modules=false,
      strict_cache=true,
    )
    try! ctx.perform_microtask_checkpoint()
    let def_obj = try! ns.get_property(ctx, "default")
    let render_fn = try! def_obj.get_property(ctx, "render")
    let id_v = try! ctx.new_int32(7)
    let title_v = try! ctx.new_string("ciallo")
    let out_v = try! render_fn.call(ctx, def_obj, [id_v, title_v])
    let html = try! out_v.to_string(ctx)
    b.keep(html)
    out_v.dispose()
    title_v.dispose()
    id_v.dispose()
    render_fn.dispose()
    def_obj.dispose()
    ev.dispose()
    ns.dispose()
    ctx.dispose()
    iso.dispose()
  })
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
