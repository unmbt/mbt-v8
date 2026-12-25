///|
/// Initialize the global V8 Platform singleton (idempotent via `std::call_once`)
/// and register all host callback, ESM resolver, and native timer trampolines.
pub fn init_v8() -> Unit {
  mbt_v8_platform_init()
  ensure_host_dispatcher()
  ensure_esm_resolver()
  ensure_timer_callback()
}

///|
/// Return the linked `libv8_monolith` version string (e.g. `"13.1.201.22"`).
pub fn v8_version() -> String {
  @utf8.decode_lossy(mbt_v8_version())
}
