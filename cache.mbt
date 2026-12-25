///|
/// Compile JavaScript source bytes into a V8 Code Cache bytecode blob.
///
/// - When `eager = true` (default), enables `v8::ScriptCompiler::kEagerCompile`
///   so nested functions are eagerly compiled and can execute without shipping
///   original source (supplying an equal-length whitespace placeholder).
/// - Note: V8 Code Cache is strictly bound to the exact V8 version, CPU
///   architecture, and build flags.
pub fn Isolate::compile_code_cache(
  self : Isolate,
  js_source : Bytes,
  eager~ : Bool = true,
) -> Bytes raise V8Error {
  let out_cache = Ref(b"")
  let out_err = Ref(b"")
  let eager_flag = if eager { 1 } else { 0 }
  let status = mbt_v8_compile_code_cache(
    self.raw,
    js_source,
    eager_flag,
    out_cache,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_cache.val
}

///|
/// Execute a script using a precompiled V8 Code Cache blob.
///
/// Always checks `CachedData::rejected` before running and raises
/// `V8Error::CodeCacheRejected` if V8 rejects the cache (never silently
/// executes a whitespace placeholder).
pub fn Context::eval_with_code_cache(
  self : Context,
  source_or_placeholder : Bytes,
  cache : Bytes,
  filename~ : String = "<cached>",
  timeout_ms? : Int32,
) -> String raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_result = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_context_eval_with_code_cache(
    self.raw,
    source_or_placeholder,
    cache,
    @utf8.encode(filename),
    t_ms,
    out_result,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  @utf8.decode_lossy(out_result.val)
}

///|
/// Execute `bootstrap_js` inside a temporary V8 `SnapshotCreator` and serialize
/// a custom V8 Heap Snapshot blob for fast `Isolate::new(snapshot=...)` cold starts.
///
/// - Compatibility note: V8 Heap Snapshots are strictly bound to the exact V8
///   version, CPU architecture, and build flags.
/// - Security note: the snapshot envelope uses an FNV-1a checksum to detect
///   accidental corruption and version mismatches, NOT cryptographic integrity.
///   Per V8's official contract, snapshots must only be loaded from trusted
///   sources (or verified with host-layer HMAC / digital signatures).
pub fn create_snapshot(bootstrap_js : Bytes) -> Bytes raise V8Error {
  init_v8()
  let out_snapshot = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_create_snapshot(bootstrap_js, out_snapshot, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_snapshot.val
}
