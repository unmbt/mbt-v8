# `unmbt/v8` Tested Examples

This file contains executable MoonBit documentation tests verified by `moon test --target native`.

```mbt check
///|
test "quickstart: evaluate JavaScript, TypeScript, and host callbacks" {
  @v8.init_v8()
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      assert_eq(ctx.eval_js("1 + 2 * 3"), "7")
      let ts =
        #|const add = (a: number, b: number): number => a + b;
        #|add(20, 22)
      assert_eq(ctx.eval_ts(ts, filename="math.ts"), "42")
      ctx.register_ctx_fn("greet", (_c, args) => {
        let name = if args.length() > 0 { args[0] } else { "world" }
        "Hello, \{name}!"
      })
      assert_eq(ctx.eval_js("greet('V8')"), "Hello, V8!")
    })
  })
}

///|
test "embedded runtime: load_esm, V8Value::call, Promise inspection, and low_memory_notification" {
  @v8.Isolate::with_new(iso => {
    @v8.Context::with_new(iso, ctx => {
      let host = ctx.new_object()
      let fmt_fn = ctx.new_value_fn(name="format", (c, args) => {
        c.new_string("Hello, " + args[0].to_string(c) + "!")
      })
      host.set_property(ctx, "format", fmt_fn)
      let (eval_p, ns) = ctx.load_esm(
        "entry.mjs",
        b"export default { async render(h, name) { return h.format(name); } };",
        (_r, s) => {
          raise @v8.V8Error::ModuleError(
            message="missing \{s}",
            stack="",
            line=-1,
            column=-1,
          )
        },
      )
      ctx.perform_microtask_checkpoint(timeout_ms=200)
      assert_eq(eval_p.promise_state(ctx), Fulfilled)
      let def_obj = ns.get_property(ctx, "default")
      let render_fn = def_obj.get_property(ctx, "render")
      let name_arg = ctx.new_string("SSR")
      let res_p = render_fn.call(ctx, def_obj, [host, name_arg], timeout_ms=200)
      ctx.perform_microtask_checkpoint(timeout_ms=200)
      assert_eq(res_p.promise_state(ctx), Fulfilled)
      let out = res_p.promise_result(ctx)
      assert_eq(out.to_string(ctx), "Hello, SSR!")
      out.dispose()
      res_p.dispose()
      name_arg.dispose()
      render_fn.dispose()
      def_obj.dispose()
      eval_p.dispose()
      ns.dispose()
      fmt_fn.dispose()
      host.dispose()
      iso.low_memory_notification()
    })
  })
}
```
