///|
/// Strictness mode for running tests without `onlyStrict`/`noStrict`/`raw`.
#derive(Eq, Debug)
pub(all) enum RunMode {
  Default
  Strict
  Both
}

///|
/// Result of executing a single Test262 file.
#derive(Eq, Debug)
pub(all) enum TestOutcome {
  Passed
  Skipped(String)
  Failed(String)
}

///|
/// Recorded failure for summary reporting.
#derive(Eq, Debug)
pub(all) struct TestFailure {
  path : String
  message : String
}

///|
/// Aggregated counts and failure records for a Test262 run.
#derive(Debug)
pub(all) struct RunSummary {
  mut total : Int32
  mut passed : Int32
  mut failed : Int32
  mut skipped : Int32
  skip_reasons : Map[String, Int32]
  failures : Array[TestFailure]
}

///|
/// Creates an empty run summary.
pub fn RunSummary::new() -> RunSummary {
  {
    total: 0,
    passed: 0,
    failed: 0,
    skipped: 0,
    skip_reasons: Map([]),
    failures: [],
  }
}

///|
/// In-memory cache of Test262 harness files (`assert.js`, `sta.js`, etc.).
pub struct HarnessCache {
  harness_dir : String
  files : Map[String, String]
}

///|
/// Creates a harness cache backed by `harness_dir` (e.g. `target/test262/harness`).
pub fn HarnessCache::new(harness_dir : String) -> HarnessCache {
  { harness_dir, files: Map([]), }
}

///|
/// Inserts a harness file directly in memory (useful for unit tests).
pub fn HarnessCache::insert(
  self : HarnessCache,
  name : String,
  content : String,
) -> Unit {
  self.files[name] = content
}

///|
/// Loads a harness file by name, caching its contents in memory.
pub async fn HarnessCache::load(self : HarnessCache, name : String) -> String {
  match self.files.get(name) {
    Some(cached) => cached
    None => {
      let full_path = join_path(self.harness_dir, name)
      let content = @fs.read_text(full_path)
      self.files[name] = content
      content
    }
  }
}

///|
/// Joins two path segments with `/`, avoiding duplicate separators.
pub fn join_path(base : String, child : String) -> String {
  if base.length() == 0 {
    return child
  }
  if base.has_suffix("/") || base.has_suffix("\\") {
    "\{base}\{child}"
  } else {
    "\{base}/\{child}"
  }
}

///|
fn normalize_slashes(path : String) -> String {
  path.replace_all(old="\\", new="/")
}

///|
fn dir_name(path : String) -> String {
  let norm = normalize_slashes(path)
  match norm.rev_find("/") {
    Some(idx) => if idx == 0 { "/" } else { norm[:idx].to_owned() }
    None => "."
  }
}

///|
fn normalize_path(path : String) -> String {
  let norm = normalize_slashes(path)
  let abs = norm.has_prefix("/")
  let parts : Array[String] = []
  for seg in norm.split("/") {
    let s = seg.to_owned()
    if s == "" || s == "." {
      continue
    }
    if s == ".." {
      if parts.length() > 0 && parts[parts.length() - 1] != ".." {
        ignore(parts.pop())
      } else if !abs {
        parts.push("..")
      }
    } else {
      parts.push(s)
    }
  }
  let joined = parts.join("/")
  if abs {
    "/" + joined
  } else if joined.length() == 0 {
    "."
  } else {
    joined
  }
}

///|
fn resolve_relative_specifier(referrer : String, requested : String) -> String {
  if requested.has_prefix("/") ||
    (requested.length() >= 2 && requested[1] == ':') {
    return normalize_path(requested)
  }
  let base = dir_name(referrer)
  if base == "." {
    normalize_path(requested)
  } else {
    normalize_path(base + "/" + requested)
  }
}

///|
/// Recursively collects all `.js` files under `path` (or returns `[path]` if it is a file).
pub async fn collect_test_files(path : String) -> Array[String] {
  let out : Array[String] = []
  collect_test_files_into(path, out)
  out.sort()
  out
}

///|
async fn collect_test_files_into(path : String, out : Array[String]) -> Unit {
  if !@fs.exists(path) {
    return
  }
  match @fs.kind(path) {
    Regular => if path.has_suffix(".js") { out.push(path) }
    Directory => {
      let entries = @fs.readdir(path)
      for entry in entries {
        collect_test_files_into(join_path(path, entry), out)
      }
    }
    _ => ()
  }
}

///|
/// Minimal JavaScript host shim injected before Test262 harness files.
/// Uses a null-prototype state object so tests that define setters on
/// `Object.prototype` or `Array.prototype` cannot break async `print()` capture.
let host_shim_js : String =
  #|globalThis.__test262_state = Object.create(null);
  #|globalThis.__test262_state.done = false;
  #|globalThis.__test262_state.failure = "";
  #|globalThis.__test262_state.log = "";
  #|globalThis.print = function(msg) {
  #|  const text = String(msg);
  #|  const st = globalThis.__test262_state;
  #|  if (text.startsWith("Test262:AsyncTestFailure:")) {
  #|    if (!st.failure) st.failure = text;
  #|  } else if (text === "Test262:AsyncTestComplete") {
  #|    st.done = true;
  #|  }
  #|  st.log = st.log ? st.log + " | " + text : text;
  #|};
  #|globalThis.$262 = {
  #|  global: globalThis,
  #|  evalScript: function(code) { return (0, eval)(code); },
  #|};
  #|

///|
/// Extracts the ECMAScript error type name (e.g. `TypeError`, `SyntaxError`)
/// and raw message from a `V8Error`.
fn extract_v8_error_type(err : @v8.V8Error) -> (String, String) {
  match err {
    SyntaxError(message~, ..) => ("SyntaxError", message)
    RuntimeError(message~, ..) | ModuleError(message~, ..) => {
      let stripped = match message.strip_prefix("Uncaught ") {
        Some(rest) => rest
        None => message[:]
      }
      if stripped.has_prefix("[object Test262Error]") {
        return ("Test262Error", message)
      }
      let inferred = match stripped.find(":") {
        Some(idx) => stripped[:idx].trim(chars=" \t").to_owned()
        None => stripped.trim(chars=" \t").to_owned()
      }
      (inferred, message)
    }
    ExecutionTerminated(message~) => ("ExecutionTerminated", message)
    OutOfMemory(message~) => ("OutOfMemory", message)
    other => ("V8Error", "\{other}")
  }
}

///|
/// Checks the captured `print()` output for async Test262 completion or failure.
fn check_async_output(ctx : @v8.Context, timeout_ms : Int32) -> String? {
  let check_js =
    #|(function() {
    #|  const st = globalThis.__test262_state;
    #|  if (!st) return "MISSING:no state";
    #|  if (st.failure) return "FAIL:" + st.failure;
    #|  if (st.done) return "OK";
    #|  return "MISSING:" + st.log;
    #|})()
  let text = ctx.eval_js(
    check_js,
    filename="<test262-async-check>",
    timeout_ms~,
  ) catch {
    err => return Some("async check failed: \{err}")
  }
  if text == "OK" {
    None
  } else if text.has_prefix("FAIL:") {
    Some(text[5:].to_owned())
  } else {
    Some("async test did not complete (\{text})")
  }
}

///|
/// Preloads relative ESM fixture dependencies from disk into an in-memory map
/// because V8's `ResolveModuleCallback` is synchronous.
async fn preload_module_graph(
  entry_path : String,
  entry_source : Bytes,
  cache : Map[String, Bytes],
) -> Unit {
  let visited : Map[String, Unit] = Map([])
  let queue : Array[(String, Bytes)] = [
    (normalize_path(entry_path), entry_source),
  ]
  while queue.length() > 0 {
    let (cur_path, cur_bytes) = queue.remove(0)
    if visited.contains(cur_path) {
      continue
    }
    visited[cur_path] = ()
    cache[cur_path] = cur_bytes
    let text = @utf8.decode_lossy(cur_bytes)
    for line in text.split("\n") {
      let trimmed = line.trim(chars=" \t\r")
      if !(trimmed.contains("import") || trimmed.contains("export")) {
        continue
      }
      let mut idx = 0
      while idx < trimmed.length() {
        let ch = trimmed[idx]
        if ch == '\'' || ch == '"' {
          let quote = ch
          let start = idx + 1
          let mut end = start
          while end < trimmed.length() && trimmed[end] != quote {
            end += 1
          }
          if end < trimmed.length() {
            let spec = trimmed[start:end].to_owned()
            if spec.has_prefix("./") || spec.has_prefix("../") {
              let resolved = resolve_relative_specifier(cur_path, spec)
              if !visited.contains(resolved) && @fs.exists(resolved) {
                let dep_bytes = @fs.read_binary(resolved) catch {
                  _ => continue
                }
                queue.push((resolved, dep_bytes))
              }
            }
            idx = end + 1
          } else {
            break
          }
        } else {
          idx += 1
        }
      }
    }
  }
}

///|
priv struct IsolatePool {
  mut iso : @v8.Isolate?
  mut uses : Int32
}

///|
fn IsolatePool::new() -> IsolatePool {
  { iso: None, uses: 0, }
}

///|
fn IsolatePool::acquire(self : IsolatePool) -> @v8.Isolate raise @v8.V8Error {
  if self.uses >= 200 {
    self.reset()
  }
  match self.iso {
    Some(existing) => {
      self.uses += 1
      existing
    }
    None => {
      let created = @v8.Isolate::new(max_heap_mb=256)
      self.iso = Some(created)
      self.uses = 1
      created
    }
  }
}

///|
fn IsolatePool::reset(self : IsolatePool) -> Unit {
  if self.iso is Some(existing) {
    existing.dispose()
    self.iso = None
  }
  self.uses = 0
}

///|
/// Executes one strictness variant of a Test262 source file on V8.
async fn run_variant(
  pool : IsolatePool,
  path : String,
  source : String,
  meta : TestMetadata,
  harness : HarnessCache,
  strict : Bool,
  timeout_ms : Int32,
) -> String? {
  let is_raw = meta.has_flag("raw")
  let is_async = meta.has_flag("async")
  let is_module = meta.has_flag("module")

  let iso = pool.acquire() catch {
    err => return Some("failed to create Isolate: \{err}")
  }
  let ctx = @v8.Context::new(iso) catch {
    err => {
      pool.reset()
      return Some("failed to create Context: \{err}")
    }
  }
  defer ctx.dispose()

  if !is_raw {
    ignore(ctx.eval_js(host_shim_js, filename="<test262-shim>", timeout_ms~)) catch {
      err => return Some("harness shim threw: \{err}")
    }
    let harness_files : Array[String] = ["assert.js", "sta.js"]
    if is_async {
      harness_files.push("doneprintHandle.js")
    }
    for inc in meta.includes {
      if !harness_files.contains(inc) {
        harness_files.push(inc)
      }
    }
    for name in harness_files {
      let content = harness.load(name) catch {
        err => return Some("failed to load harness \{name}: \{err}")
      }
      ignore(ctx.eval_js(content, filename=name, timeout_ms~)) catch {
        err => return Some("harness \{name} threw: \{err}")
      }
      if name == "sta.js" {
        ignore(
          ctx.eval_js(
            (
              #|if (typeof Test262Error === 'function') {
              #|  function _Test262Error(message) {
              #|    const err = new Error(message || "");
              #|    err.name = "Test262Error";
              #|    Object.setPrototypeOf(err, _Test262Error.prototype);
              #|    return err;
              #|  }
              #|  Object.setPrototypeOf(_Test262Error.prototype, Error.prototype);
              #|  _Test262Error.prototype.constructor = _Test262Error;
              #|  _Test262Error.prototype.toString = function() {
              #|    return "Test262Error: " + this.message;
              #|  };
              #|  _Test262Error.thrower = function(message) {
              #|    throw new _Test262Error(message);
              #|  };
              #|  globalThis.Test262Error = _Test262Error;
              #|}
            ),
            filename="<test262-tag>",
            timeout_ms~,
          ) catch {
            _ => ""
          },
        )
      }
    }
  }

  let code = if strict && !is_raw && !is_module {
    "\"use strict\";\n\{source}"
  } else {
    source
  }

  let norm_path = normalize_path(path)
  let mod_cache : Map[String, Bytes] = Map([])
  if is_module {
    preload_module_graph(norm_path, @utf8.encode(code), mod_cache)
  }
  let make_esm_resolver : () -> (String, String) -> (String, Bytes) raise @v8.V8Error = () => {
    (referrer, requested) => {
      let resolved = resolve_relative_specifier(referrer, requested)
      match mod_cache.get(resolved) {
        Some(bytes) => (resolved, bytes)
        None =>
          raise @v8.ModuleError(
            message="SyntaxError: Module not found: \{requested}",
            stack="",
            line=-1,
            column=-1,
          )
      }
    }
  }

  let handle_err_reset : (@v8.V8Error) -> Unit = err => {
    match err {
      OutOfMemory(_) | ExecutionTerminated(_) => pool.reset()
      _ => ()
    }
  }

  match meta.negative {
    Some(neg) =>
      if neg.phase == "parse" {
        if !is_module {
          // Pure syntax/early-error compilation check without executing code.
          try {
            ignore(iso.compile_code_cache(@utf8.encode(code), eager=false))
            Some("expected parse \{neg.error_type}, but compiled cleanly")
          } catch {
            err => {
              handle_err_reset(err)
              let (actual_type, msg) = extract_v8_error_type(err)
              if actual_type != neg.error_type {
                Some(
                  "expected parse \{neg.error_type}, got \{actual_type} (\{msg})",
                )
              } else {
                None
              }
            }
          }
        } else {
          try {
            ignore(
              ctx.eval_esm(
                norm_path,
                @utf8.encode(code),
                make_esm_resolver(),
                timeout_ms~,
              ),
            )
            Some(
              "expected parse \{neg.error_type}, but module compiled cleanly",
            )
          } catch {
            err => {
              handle_err_reset(err)
              let (actual_type, msg) = extract_v8_error_type(err)
              if actual_type != neg.error_type {
                Some(
                  "expected parse \{neg.error_type}, got \{actual_type} (\{msg})",
                )
              } else {
                None
              }
            }
          }
        }
      } else {
        // For script runtime negative tests, verify compilation succeeds first.
        if neg.phase == "runtime" && !is_module {
          ignore(iso.compile_code_cache(@utf8.encode(code), eager=false)) catch {
            err => {
              handle_err_reset(err)
              let (actual_type, msg) = extract_v8_error_type(err)
              return Some(
                "expected \{neg.phase} \{neg.error_type}, but failed during parse with \{actual_type} (\{msg})",
              )
            }
          }
        }

        let eval_err : @v8.V8Error? = if is_module {
          try {
            ignore(
              ctx.eval_esm(
                norm_path,
                @utf8.encode(code),
                make_esm_resolver(),
                timeout_ms~,
              ),
            )
            None
          } catch {
            err => Some(err)
          }
        } else {
          try {
            ignore(ctx.eval_js(code, filename=norm_path, timeout_ms~))
            iso.perform_microtask_checkpoint()
            None
          } catch {
            err => Some(err)
          }
        }

        match eval_err {
          Some(err) => {
            handle_err_reset(err)
            let (actual_type, msg) = extract_v8_error_type(err)
            if actual_type != neg.error_type {
              Some(
                "expected \{neg.phase} \{neg.error_type}, got \{actual_type} (\{msg})",
              )
            } else {
              None
            }
          }
          None =>
            if is_async {
              match check_async_output(ctx, timeout_ms) {
                Some(msg) =>
                  if msg.contains(neg.error_type) {
                    None
                  } else {
                    Some("expected \{neg.phase} \{neg.error_type}, got \{msg}")
                  }
                None =>
                  Some(
                    "expected \{neg.phase} \{neg.error_type}, but async test passed",
                  )
              }
            } else {
              Some("expected \{neg.phase} \{neg.error_type}, but succeeded")
            }
        }
      }
    None => {
      if is_module {
        ignore(
          ctx.eval_esm(
            norm_path,
            @utf8.encode(code),
            make_esm_resolver(),
            timeout_ms~,
          ),
        ) catch {
          err => {
            handle_err_reset(err)
            return Some("\{err}")
          }
        }
      } else {
        try {
          ignore(ctx.eval_js(code, filename=norm_path, timeout_ms~))
          iso.perform_microtask_checkpoint()
        } catch {
          err => {
            handle_err_reset(err)
            return Some("\{err}")
          }
        }
      }
      if is_async {
        return check_async_output(ctx, timeout_ms)
      }
      None
    }
  }
}

///|
async fn run_test_source_with_pool(
  pool : IsolatePool,
  path : String,
  source : String,
  harness : HarnessCache,
  mode~ : RunMode = Default,
  timeout_ms~ : Int32 = 5000,
) -> TestOutcome {
  let meta = parse_frontmatter(source)
  if skip_reason(path, source, meta) is Some(reason) {
    return Skipped(reason)
  }

  let variants : Array[Bool] = if meta.has_flag("raw") ||
    meta.has_flag("module") {
    [false]
  } else if meta.has_flag("onlyStrict") {
    [true]
  } else if meta.has_flag("noStrict") {
    [false]
  } else {
    match mode {
      Default => [false]
      Strict => [true]
      Both => [false, true]
    }
  }

  for strict in variants {
    if run_variant(pool, path, source, meta, harness, strict, timeout_ms)
      is Some(err) {
      let tag = if strict { "[strict] " } else { "" }
      return Failed("\{tag}\{err}")
    }
  }
  Passed
}

///|
/// Runs a single Test262 test given its path and source text.
pub async fn run_test_source(
  path : String,
  source : String,
  harness : HarnessCache,
  mode~ : RunMode = Default,
  timeout_ms~ : Int32 = 5000,
) -> TestOutcome {
  @v8.init_v8()
  let pool = IsolatePool::new()
  defer pool.reset()
  run_test_source_with_pool(pool, path, source, harness, mode~, timeout_ms~)
}

///|
/// Executes a list of Test262 `.js` file paths and returns aggregated results.
pub async fn run_test_files(
  files : Array[String],
  harness_dir : String,
  mode~ : RunMode = Default,
  limit~ : Int32 = 0,
  timeout_ms~ : Int32 = 5000,
  verbose~ : Bool = false,
) -> RunSummary {
  @v8.init_v8()
  let summary = RunSummary::new()
  let harness = HarnessCache::new(harness_dir)
  let pool = IsolatePool::new()
  defer pool.reset()

  for file in files {
    if limit > 0 && summary.total >= limit {
      break
    }
    summary.total += 1
    let source = @fs.read_text(file) catch {
      err => {
        summary.failed += 1
        summary.failures.push({ path: file, message: "read error: \{err}", })
        continue
      }
    }
    match
      run_test_source_with_pool(pool, file, source, harness, mode~, timeout_ms~) {
      Passed => {
        summary.passed += 1
        if verbose {
          println("PASS \{file}")
        }
      }
      Skipped(reason) => {
        summary.skipped += 1
        let prev = summary.skip_reasons.get(reason).unwrap_or(0)
        summary.skip_reasons[reason] = prev + 1
      }
      Failed(message) => {
        summary.failed += 1
        summary.failures.push({ path: file, message, })
        if verbose {
          println("FAIL \{file}: \{message}")
        }
      }
    }
  }
  summary
}
