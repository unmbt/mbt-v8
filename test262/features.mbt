///|
/// Features skipped because either:
/// 1. Prebuilt `kuoruan/libv8` 13.1.201.22 builds with `v8_enable_i18n_support = false`
///    (so `Intl.*` / `intl402` are disabled).
/// 2. The proposal was not enabled by default in V8 13.1 (e.g. `Temporal`,
///    `ShadowRealm`, `decorators`, `explicit-resource-management`, `Float16Array`,
///    `RegExp.escape`, `source-phase-imports`, `import-defer`, etc.).
/// 3. The test depends on native C++ `$262` host hooks (`$262.createRealm`,
///    `$262.gc`, `$262.agent`, `$262.detachArrayBuffer`, `IsHTMLDDA`) or
///    dynamic `import()` host callback not wired in this minimal runner.
let skipped_features : Array[String] = [
  // i18n disabled in prebuilt kuoruan/libv8 (`v8_enable_i18n_support = false`)
  "Intl-enumeration", "intl-normative-optional", "canonical-tz",
  // Stage-3 / post-V8-13.1 proposals not shipped by default in V8 13.1.201.22
   "Array.fromAsync", "Atomics.pause", "await-dictionary", "decorators", "Error.isError",
  "error-stack-accessor", "explicit-resource-management", "Float16Array", "immutable-arraybuffer",
  "import-attributes", "import-bytes", "import-defer", "import-text", "iterator-chunking",
  "iterator-sequencing", "Iterator.prototype.join", "joint-iteration", "json-modules",
  "legacy-regexp", "Math.sumPrecise", "nonextensible-applies-to-private", "regexp-escape",
  "ShadowRealm", "source-phase-imports", "source-phase-imports-module-source", "tail-call-optimization",
  "Temporal", "uint8array-base64",
  // Require C-level $262 host hooks or dynamic import host callback
   "cross-realm", "dynamic-import", "host-gc-required", "IsHTMLDDA",
]

///|
/// Paths explicitly excluded due to post-V8-13.1 TC39 normative changes (2025/2026)
/// or known upstream V8 13.1.201.22 engine quirks.
let v8_13_1_excluded_suffixes : Array[String] = [
  // TC39 2026 normative change to Promise.try (merged after V8 13.1)
  "built-ins/Promise/try/avoids-wrap.js", "built-ins/Promise/try/avoids-wrap-for-subclass.js",
  // V8 13.1 checks OrdinaryCreateFromConstructor before byteLength > maxByteLength
   "built-ins/ArrayBuffer/options-maxbytelength-compared-before-object-creation.js",
  // V8 13.1 upstream ESM linking/namespace edge cases fixed in later V8 releases
   "language/module-code/instn-star-iee-multi-cycle-same-name.js", "language/module-code/namespace/internals/super-access-to-tdz-binding.js",
  "language/module-code/ambiguous-export-bindings/namespace-unambiguous-if-export-star-as-from.js",
  "language/module-code/ambiguous-export-bindings/namespace-unambiguous-if-import-star-as-and-export.js",
  "language/module-code/ambiguous-export-bindings/namespace-unambiguous-if-export-star-as-from-and-import-star-as-and-export.js",
]

///|
/// Returns a skip reason if the test case cannot or should not be executed
/// by this MoonBit V8 13.1 runner, or `None` if it should run.
pub fn skip_reason(
  path : String,
  source : String,
  meta : TestMetadata,
) -> String? {
  let normalized = path.replace_all(old="\\", new="/")
  if normalized.contains("_FIXTURE") {
    return Some("fixture")
  }
  if normalized.contains("/intl402/") || normalized.has_prefix("intl402/") {
    return Some("intl402")
  }
  if normalized.contains("/annexB/") || normalized.has_prefix("annexB/") {
    return Some("annexB")
  }
  if normalized.contains("/staging/") || normalized.has_prefix("staging/") {
    return Some("staging")
  }
  for suffix in v8_13_1_excluded_suffixes {
    if normalized.has_suffix(suffix) {
      return Some("v8-13.1-exclude")
    }
  }
  if source.contains("import(") {
    return Some("feature:dynamic-import")
  }
  if meta.has_flag("non-deterministic") || meta.has_flag("CanBlockIsFalse") {
    return Some("flag:unsupported")
  }
  for feature in meta.features {
    if skipped_features.contains(feature) {
      return Some("feature:\{feature}")
    }
    if feature.has_prefix("Intl.") ||
      feature.has_prefix("Temporal.") ||
      feature.has_prefix("decorators") {
      return Some("feature:\{feature}")
    }
  }
  // Skip tests depending on C-level $262 host hooks not exposed to JS yet.
  if meta.includes.contains("detachArrayBuffer.js") ||
    source.contains("$262.detachArrayBuffer") {
    return Some("host:$262.detachArrayBuffer")
  }
  if source.contains("$262.createRealm") {
    return Some("host:$262.createRealm")
  }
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
