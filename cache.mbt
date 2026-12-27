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
/// Compile a single ECMAScript module into a V8 module Code Cache blob
/// (`v8::ScriptCompiler::CreateCodeCache(mod->GetUnboundModuleScript())`).
///
/// - Specifiers ending in `.ts` / `.mts` / `.cts` are automatically stripped
///   via `unmbt/ts-strip` before compiling the cache.
/// - Intended to accelerate repeated cold starts of large SSR ES module
///   bundles across worker Isolates in the same process.
/// - Cache invalidation note: V8 validates source byte length rather than a
///   full content hash (equal-length edits will silently execute stale bytecode
///   unless callers key caches by source content hash / build revision).
pub fn Isolate::compile_module_code_cache(
  self : Isolate,
  specifier : String,
  source : Bytes,
  eager~ : Bool = true,
) -> Bytes raise V8Error {
  let js_source = if is_ts_specifier(specifier) {
    strip_ts_utf8_or_raise(source)
  } else {
    source
  }
  let out_cache = Ref(b"")
  let out_err = Ref(b"")
  let eager_flag = if eager { 1 } else { 0 }
  let status = mbt_v8_compile_module_code_cache(
    self.raw,
    @utf8.encode(specifier),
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
///
/// - Security note: per V8's official contract, `CachedData` is treated as
///   trusted input. `CodeCacheRejected` protects against version/length
///   mismatches and accidental corruption, NOT adversarial bytecode tampering.
///   Only pass code caches produced by a trusted host or verified with
///   host-layer HMAC / digital signatures.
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
/// - `timeout_ms`: optional execution timeout for `bootstrap_js` (`> 0`);
///   raises `V8Error::ExecutionTerminated` if exceeded.
/// - `max_heap_mb`: optional heap + `ArrayBuffer` ceiling in MiB (`> 0`) during
///   bootstrap; raises `V8Error::OutOfMemory` if exceeded.
/// - Compatibility note: V8 Heap Snapshots are strictly bound to the exact V8
///   version, CPU architecture, and build flags.
/// - Security note: the snapshot envelope uses an FNV-1a checksum to detect
///   accidental corruption and version mismatches, NOT cryptographic integrity.
///   Per V8's official contract, snapshots must only be loaded from trusted
///   sources (or verified with host-layer HMAC / digital signatures).
pub fn create_snapshot(
  bootstrap_js : Bytes,
  timeout_ms? : Int32,
  max_heap_mb? : Int32,
) -> Bytes raise V8Error {
  init_v8()
  let t_ms = validate_timeout_ms(timeout_ms)
  let heap_limit_mb = match max_heap_mb {
    None => 0
    Some(mb) =>
      if mb <= 0 {
        raise InvalidArgument(message="max_heap_mb must be > 0")
      } else {
        mb
      }
  }
  let out_snapshot = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_create_snapshot(
    bootstrap_js, t_ms, heap_limit_mb, out_snapshot, out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_snapshot.val
}
