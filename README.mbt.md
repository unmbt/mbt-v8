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
```
