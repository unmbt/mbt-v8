///|
fn strip_ts_utf8_or_raise(code : Bytes) -> Bytes raise V8Error {
  @ts_strip.strip_utf8(code) catch {
    UnsupportedSyntax(message~, line~, col~, ..) =>
      raise TypeScriptError(message~, line~, column=col)
    UnexpectedToken(message~, line~, col~, ..) =>
      raise TypeScriptError(message~, line~, column=col)
  }
}

///|
/// Strip TypeScript type annotations via `unmbt/ts-strip` (preserving 1:1 line
/// numbers) and evaluate the resulting UTF-8 JavaScript bytes directly in V8.
pub fn Context::eval_ts_utf8(
  self : Context,
  code : Bytes,
  filename~ : String = "<eval>.ts",
  timeout_ms? : Int32,
) -> Bytes raise V8Error {
  let js_utf8 = strip_ts_utf8_or_raise(code)
  self.eval_js_utf8(js_utf8, filename~, timeout_ms?)
}

///|
/// Strip TypeScript type annotations via `unmbt/ts-strip` (preserving 1:1 line
/// numbers) and evaluate in V8. Runtime stack traces report the exact original
/// `.ts` line numbers without source maps.
pub fn Context::eval_ts(
  self : Context,
  code : String,
  filename~ : String = "<eval>.ts",
  timeout_ms? : Int32,
) -> String raise V8Error {
  let result_utf8 = self.eval_ts_utf8(
    @utf8.encode(code),
    filename~,
    timeout_ms?,
  )
  @utf8.decode_lossy(result_utf8)
}
