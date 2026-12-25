///|
test "Phase 4 UTF-16 direct fast-path: ASCII, CJK, Emoji surrogate pairs, embedded NUL, and empty" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // Empty string
  assert_eq(ctx.eval_js(""), "undefined")
  assert_eq(ctx.eval_js("''"), "")

  // ASCII + CJK + BMP symbols + supplementary plane Emoji surrogate pairs (U+1F680, U+1F9E0, U+10348)
  let sample = "Hello 世界 🚀🧠 𐍈 café αβγ 日本語 한국어"
  let js = "const s = '\{sample}'; s + ' | len=' + s.length"
  let expected_len = sample.length()
  assert_eq(
    ctx.eval_js(js, filename="utf16_测试_🚀.js"),
    "\{sample} | len=\{expected_len}",
  )

  // Verify V8Value::to_string also preserves UTF-16 surrogate pairs accurately
  let val = ctx.eval_value("'🚀'.repeat(100) + '中文'")
  let s = val.to_string(ctx)
  assert_eq(s.length(), 202)
  assert_true(s.has_prefix("🚀🚀"))
  assert_true(s.has_suffix("中文"))
  val.dispose()

  // Verify embedded NUL code unit survives UTF-16 round-trip without truncation
  let with_nul = ctx.eval_js("'ab\\u0000cd'")
  assert_eq(with_nul.length(), 5)
  assert_eq(with_nul[2], '\u0000')
  assert_eq(with_nul[4], 'd')

  ctx.dispose()
  iso.dispose()
}

///|
test "Phase 4 BackingStore V8Buffer: 10MB zero-copy sharing, slices, bounds & out-of-order disposal" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // 10 MB zero-copy BackingStore shared between MoonBit and V8 Uint8Array
  let ten_mb = 10 * 1024 * 1024
  let buf = iso.new_buffer(ten_mb)
  assert_eq(buf.length(), ten_mb)
  buf.set(0, b'\x11')
  buf.set(ten_mb - 1, b'\xEE')
  buf.write_bytes(b"MOONBIT_V8", offset=1024)

  // Attach to globalThis.sharedBuf with ZERO memory copy
  buf.attach_global(ctx, "sharedBuf")
  let check_js =
    #|(() => {
    #|  const ok = sharedBuf.byteLength === 10485760 &&
    #|             sharedBuf[0] === 0x11 &&
    #|             sharedBuf[10485759] === 0xEE &&
    #|             sharedBuf[1024] === 0x4D;
    #|  // Mutate in JS — MoonBit must observe mutations immediately with zero copy!
    #|  sharedBuf[0] = 0xAA;
    #|  sharedBuf[5000000] = 0x5A;
    #|  sharedBuf[10485759] = 0x77;
    #|  return String(ok);
    #|})()
  assert_eq(ctx.eval_js(check_js), "true")
  assert_eq(buf.get(0), b'\xAA')
  assert_eq(buf.get(5000000), b'\x5A')
  assert_eq(buf.get(ten_mb - 1), b'\x77')
  assert_eq(buf.read_bytes(offset=1024, length=10), b"MOONBIT_V8")

  // JS-side subarray slice -> MoonBit zero-copy V8Buffer preserves byteOffset & byteLength
  let sub_val = ctx.eval_value("sharedBuf.subarray(1024, 1034)")
  let sub_buf = sub_val.to_buffer(ctx)
  assert_eq(sub_buf.length(), 10)
  assert_eq(sub_buf.read_bytes(), b"MOONBIT_V8")
  sub_buf.set(0, b'X')
  assert_eq(ctx.eval_js("String.fromCharCode(sharedBuf[1024])"), "X")
  sub_val.dispose()
  sub_buf.dispose()

  // buffer_from_bytes round-trip
  let from_b = iso.buffer_from_bytes(b"\x01\x02\x03\x04")
  assert_eq(from_b.length(), 4)
  assert_eq(from_b.read_bytes(), b"\x01\x02\x03\x04")
  from_b.dispose()

  // Bounds checking rejects out-of-range reads/writes
  try buf.read_bytes(offset=ten_mb, length=1) catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument, got \{other}")
  } noraise {
    _ => fail("expected out-of-bounds read to fail")
  }

  // Cross-isolate guard on attach_global
  let iso2 = @v8.Isolate::new()
  let ctx2 = @v8.Context::new(iso2)
  try buf.attach_global(ctx2, "wrong") catch {
    @v8.InvalidArgument(_) => ()
    other => fail("expected InvalidArgument, got \{other}")
  } noraise {
    _ => fail("expected cross-isolate attach_global to fail")
  }
  ctx2.dispose()
  iso2.dispose()

  // Out-of-order disposal: dispose iso & ctx BEFORE disposing buf (must stay ASan-clean!)
  ctx.dispose()
  iso.dispose()
  assert_eq(buf.get(0), b'\xAA')
  buf.dispose()
  buf.dispose() // idempotent
  assert_eq(buf.length(), 0)
}

///|
test "Phase 4 Isolate::perform_microtask_checkpoint drains Promise.then and queueMicrotask" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  ignore(
    ctx.eval_js(
      (
        #|globalThis.log = [];
        #|Promise.resolve('a').then(v => {
        #|  log.push(v);
        #|  return Promise.resolve('b');
        #|}).then(v => {
        #|  log.push(v);
        #|});
        #|'scheduled'
      ),
    ),
  )
  iso.perform_microtask_checkpoint()
  assert_eq(ctx.eval_js("log.join(',')"), "a,b")

  ctx.dispose()
  iso.dispose()
}

///|
async test "Phase 4 eval_js_async drives async/await, Promise chains, setTimeout, clearTimeout, queueMicrotask" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  // 1. Synchronous non-promise value still works seamlessly
  assert_eq(ctx.eval_js_async("1 + 41"), "42")

  // 2. Async/await + setTimeout + clearTimeout + queueMicrotask ordering
  let async_script =
    #|async function run() {
    #|  const events = [];
    #|  queueMicrotask(() => events.push('micro1'));
    #|  const cancelledId = setTimeout(() => events.push('SHOULD_NOT_RUN'), 10);
    #|  clearTimeout(cancelledId);
    #|  await new Promise((resolve) => {
    #|    setTimeout((tag, n) => {
    #|      events.push(tag + ':' + n);
    #|      queueMicrotask(() => events.push('micro2'));
    #|      resolve();
    #|    }, 15, 'timer', 1);
    #|  });
    #|  await new Promise((resolve) => {
    #|    setTimeout(() => {
    #|      events.push('timer:2');
    #|      resolve();
    #|    }, 10);
    #|  });
    #|  return events.join(',');
    #|}
    #|run()
  let res = ctx.eval_js_async(async_script, filename="async_flow.js")
  assert_eq(res, "micro1,timer:1,micro2,timer:2")

  // 3. Fast-settling Promise with a long background timer exits immediately (timer cancelled on exit)
  let fast = ctx.eval_js_async(
    (
      #|setTimeout(() => {}, 60000);
      #|Promise.resolve('instant')
    ),
  )
  assert_eq(fast, "instant")

  // 4. Async rejection maps to V8Error::RuntimeError with filename & line number
  let rejecting_script =
    #|async function boom() {
    #|  await new Promise((r) => setTimeout(r, 5));
    #|  throw new Error('async kaboom');
    #|}
    #|boom()
  try ctx.eval_js_async(rejecting_script, filename="boom_async.js") catch {
    @v8.RuntimeError(message~, stack~, ..) => {
      assert_true(message.contains("async kaboom"))
      assert_true(stack.contains("boom_async.js:3"))
    }
    other => fail("expected RuntimeError, got \{other}")
  } noraise {
    v => fail("expected async rejection, got \{v}")
  }

  // 5. Unsettled Promise with no active timers fails fast instead of deadlocking
  try ctx.eval_js_async("new Promise(() => {})") catch {
    @v8.RuntimeError(message~, ..) =>
      assert_true(message.contains("no active timers"))
    other => fail("expected RuntimeError for unsettled promise, got \{other}")
  } noraise {
    v => fail("expected unsettled promise error, got \{v}")
  }

  ctx.dispose()
  iso.dispose()
}
