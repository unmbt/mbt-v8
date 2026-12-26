///|
/// Features skipped because either:
/// 1. The proposal is not shipped by default in V8 15.9.128.73 (e.g.
///    `ShadowRealm`, `decorators`, `immutable-arraybuffer`, `import-defer`,
///    `source-phase-imports`, `tail-call-optimization`, etc.).
/// 2. The test depends on remaining unimplemented native C++ `$262` host hooks
///    (`$262.gc`, `$262.agent`, `IsHTMLDDA`) or import attributes / JSON / text
///    / bytes module loaders not wired in this runner.
let skipped_features : Array[String] = [
  // Stage-3 / unshipped proposals not enabled by default in V8 15.9.128.73
  "await-dictionary", "decorators", "error-stack-accessor", "immutable-arraybuffer",
  "import-attributes", "import-bytes", "import-defer", "import-text", "iterator-chunking",
  "joint-iteration", "json-modules", "legacy-regexp", "nonextensible-applies-to-private",
  "ShadowRealm", "source-phase-imports", "source-phase-imports-module-source", "tail-call-optimization",
  // Require remaining C-level $262 host hooks not yet wired
   "host-gc-required", "IsHTMLDDA",
]

///|
/// Returns a skip reason if the test case cannot or should not be executed
/// by this MoonBit V8 15.9 runner, or `None` if it should run.
pub fn skip_reason(
  path : String,
  source : String,
  meta : TestMetadata,
) -> String? {
  let normalized = path.replace_all(old="\\", new="/")
  if normalized.contains("_FIXTURE") {
    return Some("fixture")
  }
  if meta.has_flag("non-deterministic") || meta.has_flag("CanBlockIsFalse") {
    return Some("flag:unsupported")
  }
  for feature in meta.features {
    if skipped_features.contains(feature) {
      return Some("feature:\{feature}")
    }
    if feature.has_prefix("decorators") {
      return Some("feature:\{feature}")
    }
  }
  // Skip tests depending on remaining C-level $262 host hooks not wired yet.
  if source.contains("$262.agent") {
    return Some("host:$262.agent")
  }
  if source.contains("$262.gc") {
    return Some("host:$262.gc")
  }
  if source.contains("$262.IsHTMLDDA") {
    return Some("host:$262.IsHTMLDDA")
  }
  None
}
