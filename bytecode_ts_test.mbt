///|
test "Code Cache compiles eagerly and executes sourceless with whitespace placeholder" {
  let source = b"function fib(n) { return n <= 1 ? n : fib(n - 1) + fib(n - 2); } fib(20)"
  let iso1 = @v8.Isolate::new()
  let cache = iso1.compile_code_cache(source, eager=true)
  assert_true(cache.length() > 0)

  // Normal execution with source + cache
  let ctx1 = @v8.Context::new(iso1)
  inspect(
    ctx1.eval_with_code_cache(source, cache, filename="fib.js"),
    content="6765",
  )
  ctx1.dispose()
  iso1.dispose()

  // Sourceless execution in a fresh Isolate using an equal-length space placeholder
  let placeholder = Bytes::make(source.length(), b' ')
  let iso2 = @v8.Isolate::new()
  let ctx2 = @v8.Context::new(iso2)
  inspect(
    ctx2.eval_with_code_cache(placeholder, cache, filename="fib_sourceless.js"),
    content="6765",
  )
  ctx2.dispose()
  iso2.dispose()
}

///|
test "corrupted or empty Code Cache raises CodeCacheRejected instead of silently running placeholder" {
  let source = b"function answer() { return 42; } answer()"
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  let cache = iso.compile_code_cache(source, eager=true)
  let placeholder = Bytes::make(source.length(), b' ')

  // Case 1: Tampered header bytes in cache
  let tampered_arr = FixedArray::make(cache.length(), b'\x00')
  for i in 0..<cache.length() {
    tampered_arr[i] = cache[i]
  }
  tampered_arr[0] = (tampered_arr[0].to_int() ^ 0xFF).to_byte()
  tampered_arr[4] = (tampered_arr[4].to_int() ^ 0xAA).to_byte()
  let tampered = Bytes::from_array(tampered_arr)

  try ctx.eval_with_code_cache(placeholder, tampered, filename="bad.js") catch {
    CodeCacheRejected(_) => ()
    other =>
      fail("expected CodeCacheRejected for tampered cache, got: \{other}")
  } noraise {
    res => fail("expected CodeCacheRejected, got result: \{res}")
  }

  // Case 2: Wrong placeholder length (must reject, never silently return undefined)
  let wrong_len = Bytes::make(source.length() + 5, b' ')
  try
    ctx.eval_with_code_cache(wrong_len, cache, filename="wrong_len.js")
  catch {
    CodeCacheRejected(_) => ()
    other =>
      fail(
        "expected CodeCacheRejected for wrong placeholder length, got: \{other}",
      )
  } noraise {
    res => fail("expected CodeCacheRejected, got result: \{res}")
  }

  // Case 3: Empty cache bytes
  try ctx.eval_with_code_cache(placeholder, b"", filename="empty.js") catch {
    CodeCacheRejected(_) => ()
    other => fail("expected CodeCacheRejected for empty cache, got: \{other}")
  } noraise {
    res => fail("expected CodeCacheRejected, got result: \{res}")
  }

  ctx.dispose()
  iso.dispose()
}

///|
test "Heap Snapshot initializes Isolates with pre-baked globals and functions" {
  let bootstrap = b"globalThis.APP_VERSION = '1.0.0'; globalThis.calc = (a, b) => a * 10 + b;"
  let snapshot = @v8.create_snapshot(bootstrap)
  assert_true(snapshot.length() > 0)

  // Spawn multiple Isolates from the same snapshot and verify clean disposal
  for i in 0..<3 {
    let iso = @v8.Isolate::new(snapshot~)
    let ctx = @v8.Context::new(iso)
    inspect(ctx.eval_js("APP_VERSION"), content="1.0.0")
    assert_eq(ctx.eval_js("calc(4, \{i})"), "\{40 + i}")
    ctx.dispose()
    iso.dispose()
  }

  // Invalid bootstrap JS raises SyntaxError cleanly
  try @v8.create_snapshot(b"const = broken;") catch {
    SyntaxError(_) => ()
    other =>
      fail(
        "expected SyntaxError from invalid snapshot bootstrap, got: \{other}",
      )
  } noraise {
    _ => fail("expected SyntaxError from invalid snapshot bootstrap")
  }
}

///|
test "eval_ts and eval_ts_utf8 execute TypeScript with exact line preservation" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  let ts_code =
    #|interface User {
    #|  name: string;
    #|  score: number;
    #|}
    #|const add = (a: number, b: number): number => a + b;
    #|const u: User = { name: "MoonBit", score: add(20, 22) };
    #|`${u.name}:${u.score}`
  inspect(ctx.eval_ts(ts_code, filename="user.ts"), content="MoonBit:42")

  let utf8_out = ctx.eval_ts_utf8(
    b"const double = (n: number): number => n * 2; double(21)",
    filename="utf8.ts",
  )
  inspect(@utf8.decode_lossy(utf8_out), content="42")

  // Verify 1:1 line-number alignment in V8 stack trace after multiline interface
  let ts_throw =
    #|interface Config {
    #|  host: string;
    #|  port: number;
    #|  debug: boolean;
    #|}
    #|function run(cfg: Config): void {
    #|  const tag: string = cfg.host;
    #|  throw new Error("ts-boom:" + tag);
    #|}
    #|run({ host: "local", port: 8080, debug: true });
  try ctx.eval_ts(ts_throw, filename="app.ts") catch {
    RuntimeError(message~, stack~, line~, ..) => {
      assert_true(message.contains("ts-boom:local"))
      assert_eq(line, 8)
      assert_true(stack.contains("app.ts:8"))
    }
    other => fail("expected RuntimeError at app.ts:8, got: \{other}")
  } noraise {
    res => fail("expected RuntimeError, got: \{res}")
  }

  // Non-erasable TypeScript syntax (enum) maps cleanly to TypeScriptError
  try ctx.eval_ts("enum Color { Red, Green }", filename="bad_enum.ts") catch {
    TypeScriptError(message~, line~, ..) => {
      assert_true(message.length() > 0)
      assert_eq(line, 1)
    }
    other => fail("expected TypeScriptError for TS enum, got: \{other}")
  } noraise {
    res => fail("expected TypeScriptError, got: \{res}")
  }

  ctx.dispose()
  iso.dispose()
}

///|
test "eval_esm runs multi-file .ts ESM modules and preserves exact .ts stack line numbers" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  let math_ts =
    #|export interface Pair {
    #|  left: number;
    #|  right: number;
    #|}
    #|export function add(p: Pair): number {
    #|  return p.left + p.right;
    #|}
  let main_ts =
    #|import { add, type Pair } from "./math.ts";
    #|const p: Pair = { left: 20, right: 22 };
    #|export default add(p);

  let out = ctx.eval_esm("main.ts", @utf8.encode(main_ts), (referrer, spec) => {
    ignore(referrer)
    if spec == "./math.ts" {
      ("math.ts", @utf8.encode(math_ts))
    } else {
      raise @v8.V8Error::ModuleError(
        message="Unknown module: \{spec}",
        stack="",
        line=-1,
        column=-1,
      )
    }
  })
  inspect(out, content="42")

  // Verify line 8 in imported math.ts (preceded by multiline interface) reports math.ts:8
  let throwing_math_ts =
    #|export interface Payload {
    #|  a: number;
    #|  b: number;
    #|  c: number;
    #|}
    #|export function failAtLine8(p: Payload): number {
    #|  const sum: number = p.a + p.b + p.c;
    #|  throw new Error("esm-boom:" + sum);
    #|}
  let entry_throw_ts =
    #|import { failAtLine8 } from "./math.ts";
    #|export default failAtLine8({ a: 1, b: 2, c: 3 });

  try
    ctx.eval_esm("entry.ts", @utf8.encode(entry_throw_ts), (_ref, spec) => {
      if spec == "./math.ts" {
        ("math.ts", @utf8.encode(throwing_math_ts))
      } else {
        raise @v8.V8Error::ModuleError(
          message="Missing: \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    })
  catch {
    RuntimeError(message~, stack~, line~, ..) => {
      assert_true(message.contains("esm-boom:6"))
      assert_eq(line, 8)
      assert_true(stack.contains("math.ts:8"))
    }
    other => fail("expected RuntimeError at math.ts:8, got: \{other}")
  } noraise {
    res => fail("expected RuntimeError, got: \{res}")
  }

  ctx.dispose()
  iso.dispose()
}

///|
test "eval_esm handles cyclic module graphs and propagates resolver/TS errors" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)

  let a_js =
    #|import { bVal } from "./b.js";
    #|export function aVal() { return 10; }
    #|export default bVal() + 2;
  let b_js =
    #|import { aVal } from "./a.js";
    #|export function bVal() { return aVal() * 4; }

  let cyclic_out = ctx.eval_esm("./a.js", @utf8.encode(a_js), (_ref, spec) => {
    match spec {
      "./a.js" => ("./a.js", @utf8.encode(a_js))
      "./b.js" => ("./b.js", @utf8.encode(b_js))
      _ =>
        raise @v8.V8Error::ModuleError(
          message="Not found: \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
    }
  })
  inspect(cyclic_out, content="42")

  // Unsupported TS syntax inside an imported module propagates as TypeScriptError
  let bad_dep = "export enum Mode { Fast, Safe }"
  let entry_bad = "import { Mode } from './bad.ts'; export default Mode;"
  try
    ctx.eval_esm("main.ts", @utf8.encode(entry_bad), (_ref, spec) => {
      if spec == "./bad.ts" {
        ("bad.ts", @utf8.encode(bad_dep))
      } else {
        raise @v8.V8Error::ModuleError(
          message="Not found: \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
      }
    })
  catch {
    TypeScriptError(line~, ..) => assert_eq(line, 1)
    other =>
      fail("expected TypeScriptError from imported .ts module, got: \{other}")
  } noraise {
    res => fail("expected TypeScriptError, got: \{res}")
  }

  ctx.dispose()
  iso.dispose()
}

///|
async test "dynamic import() loads JS and .ts modules, caches identity, and sets import.meta.url" {
  let iso = @v8.Isolate::new()
  let ctx = @v8.Context::new(iso)
  defer {
    ctx.dispose()
    iso.dispose()
  }

  let dep_ts =
    #|export const base: number = 40;
    #|export const metaUrl: string = import.meta.url;
  let mid_js =
    #|import { base, metaUrl } from "./dep.ts";
    #|export const answer = await Promise.resolve(base + 2);
    #|export const urls = `${metaUrl}|${import.meta.url}`;

  ctx.set_module_resolver((_ref, spec) => {
    match spec {
      "./mid.js" => ("./mid.js", @utf8.encode(mid_js))
      "./dep.ts" => ("./dep.ts", @utf8.encode(dep_ts))
      "./bad.js" => ("./bad.js", b"const = broken;")
      _ =>
        raise @v8.V8Error::ModuleError(
          message="Module not found: \{spec}",
          stack="",
          line=-1,
          column=-1,
        )
    }
  })

  let out = ctx.eval_js_async(
    (
      #|(async () => {
      #|  const m1 = await import("./mid.js");
      #|  const m2 = await import("./mid.js");
      #|  let missingErr = "";
      #|  try { await import("./missing.js"); } catch (e) { missingErr = e.name; }
      #|  let syntaxErr = "";
      #|  try { await import("./bad.js"); } catch (e) { syntaxErr = e.name; }
      #|  return JSON.stringify([m1.answer, m1 === m2, m1.urls, missingErr, syntaxErr]);
      #|})()
    ),
    filename="./entry.js",
  )
  inspect(
    out,
    content="[42,true,\"./dep.ts|./mid.js\",\"Error\",\"SyntaxError\"]",
  )

  ctx.clear_module_resolver()
  let after_clear = ctx.eval_js_async(
    "(async () => { try { await import('./mid.js'); return 'unexpected'; } catch (e) { return 'rejected:' + e.message; } })()",
  )
  assert_true(after_clear.contains("No module resolver registered"))
}

///|
test "Context::global_object supports cross-realm access and detach_array_buffer detaches safely" {
  let iso = @v8.Isolate::new()
  let ctx1 = @v8.Context::new(iso)
  let ctx2 = ctx1.new_realm()
  defer {
    ctx2.dispose()
    ctx1.dispose()
    iso.dispose()
  }

  ignore(ctx2.eval_js("globalThis.secret = 99; globalThis.OtherArray = Array;"))
  let child_global = ctx2.global_object()
  defer child_global.dispose()

  ctx1.register_value_fn("getOtherGlobal", (_c, _args) => child_global)
  ctx1.register_value_fn("detachAB", (c, args) => {
    c.detach_array_buffer(args[0])
    c.undefined()
  })

  inspect(
    ctx1.eval_js(
      "const og = getOtherGlobal(); JSON.stringify([og.secret, og.OtherArray !== Array, new og.OtherArray(1, 2) instanceof Array])",
    ),
    content="[99,true,false]",
  )

  inspect(
    ctx1.eval_js(
      "const ab = new ArrayBuffer(16); const before = ab.byteLength; detachAB(ab); JSON.stringify([before, ab.byteLength, ab.detached])",
    ),
    content="[16,0,true]",
  )

  // Reject SharedArrayBuffer cleanly without V8 abort
  let sab = ctx1.eval_value("new SharedArrayBuffer(8)")
  defer sab.dispose()
  try ctx1.detach_array_buffer(sab) catch {
    InvalidArgument(_) => ()
    other =>
      fail("expected InvalidArgument on SharedArrayBuffer, got: \{other}")
  } noraise {
    _ => fail("expected InvalidArgument on SharedArrayBuffer")
  }
}

///|
test "eval_ts preserves U+2028/U+2029 line numbers in V8 stacks and handles deep paren nesting" {
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      // 1. Multi-line TypeScript type containing U+2028 (LS) and U+2029 (PS):
      //    Line 1: type Box = {
      //    Line 2:   a: number;
      //    Line 3:   b: string;
      //    Line 4: };
      //    Line 5: throw new Error("ls-ps-boom");
      let ls = "\u{2028}"
      let ps = "\u{2029}"
      let ts_ls_ps = "type Box = {\{ls}  a: number;\{ps}  b: string;\{ls}};\nthrow new Error(\"ls-ps-boom\");"
      try ctx.eval_ts(ts_ls_ps, filename="ls_ps.ts") catch {
        RuntimeError(message~, stack~, line~, ..) => {
          assert_true(message.contains("ls-ps-boom"))
          assert_eq(line, 5)
          assert_true(stack.contains("ls_ps.ts:5"))
        }
        other => fail("expected RuntimeError at ls_ps.ts:5, got: \{other}")
      } noraise {
        res => fail("expected RuntimeError, got: \{res}")
      }

      // 2. Deeply nested parenthesized assignments `(x0 = (x1 = ... = 42))` evaluate linearly
      let sb = StringBuilder()
      sb.write_string("let x: number = 0;\n")
      for _ in 0..<45 {
        sb.write_string("(x = ")
      }
      sb.write_string("42")
      for _ in 0..<45 {
        sb.write_char(')')
      }
      assert_eq(ctx.eval_ts(sb.to_string(), filename="deep_parens.ts"), "42")
    })
  })
}
