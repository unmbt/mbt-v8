///|
priv enum CliAction {
  ShowHelp(String)
  ShowVersion(String)
  CliError(String)
  Run(
    eval_code~ : String?,
    file_path~ : String?,
    ts_mode~ : Bool,
    esm_mode~ : Bool,
    async_mode~ : Bool,
    timeout_ms~ : Int32?,
    max_heap_mb~ : Int32?,
    max_stack_kb~ : Int32?,
  )
}

///|
fn build_cli() -> @cac.CAC {
  let cli = @cac.new(name="mbt-v8", coerce_numbers=false)
  cli
  .command("[file]", description="Evaluate JavaScript or TypeScript")
  .option(
    "-e, --eval <code>",
    "Evaluate inline JavaScript (or TypeScript with --ts)",
    option_type=String,
  )
  .option("--ts", "Strip TypeScript types before evaluation", option_type=Bool)
  .option(
    "--esm",
    "Evaluate as ES module (auto for .mjs/.mts)",
    option_type=Bool,
  )
  .option(
    "--async",
    "Drive Promise / timers / top-level await",
    option_type=Bool,
  )
  .option(
    "--timeout <ms>",
    "Execution timeout in milliseconds",
    option_type=String,
  )
  .option("--max-heap <mb>", "V8 heap ceiling in MiB", option_type=String)
  .option(
    "--max-stack <kb>",
    "V8 JS recursion stack limit in KiB (>= 64)",
    option_type=String,
  )
  |> ignore
  cli.version("0.1.0", custom_flags="-V, --version").help() |> ignore
  cli
}

///|
/// Package-level singleton CLI parser: avoids creating transient `CAC <-> Command`
/// reference cycles in `unmbt/cac@0.1.1` on every `parse_cli` call (which would
/// otherwise be flagged as unreachable leaks under Linux LeakSanitizer).
let cli_app : @cac.CAC = build_cli()

///|
fn last_string(ctx : @cac.Context, key : String) -> String? {
  let vals = ctx.strings(key)
  if vals.is_empty() {
    None
  } else {
    Some(vals[vals.length() - 1])
  }
}

///|
fn last_bool(ctx : @cac.Context, key : String) -> Bool {
  match ctx.get(key) {
    Some(Array(arr)) if arr.length() > 0 =>
      match arr[arr.length() - 1] {
        True | String("true") => true
        _ => false
      }
    _ => ctx.bool(key)
  }
}

///|
/// Normalize `["-e", "<code>"]` / `["--eval", "<code>"]` into `["--eval=<code>"]`
/// before `--` so inline JS expressions starting with `-` (e.g. `-e "-1 + 2"`)
/// are not misinterpreted as option flags by `mri`.
fn normalize_eval_argv(argv : Array[String]) -> Array[String] {
  let out : Array[String] = []
  let mut i = 0
  let mut after_double_dash = false
  while i < argv.length() {
    let arg = argv[i]
    if after_double_dash {
      out.push(arg)
      i += 1
      continue
    }
    if arg == "--" {
      after_double_dash = true
      out.push(arg)
      i += 1
      continue
    }
    if (arg == "-e" || arg == "--eval") && i + 1 < argv.length() {
      out.push("--eval=" + argv[i + 1])
      i += 2
      continue
    }
    out.push(arg)
    i += 1
  }
  out
}

///|
fn parse_cli(argv : Array[String], v8_ver : String) -> CliAction {
  let cli = cli_app
  let norm_argv = normalize_eval_argv(argv)
  let outcome = cli.parse(argv=norm_argv, run=false) catch {
    err => return CliError("\{err}")
  }
  match outcome {
    Help(text) => ShowHelp(text)
    Version(_) => ShowVersion("mbt-v8 (V8 \{v8_ver})")
    Matched(ctx) => {
      let eval_code = last_string(ctx, "eval")
      let file_path = ctx.arg("file")
      if eval_code is None && file_path is None {
        return ShowHelp(cli.render_help())
      }
      let timeout_ms : Int32? = match last_string(ctx, "timeout") {
        Some(raw) => {
          let parsed = @string.parse_int(raw[:]) catch {
            _ => return CliError("invalid --timeout value '\{raw}'")
          }
          Some(parsed)
        }
        None => None
      }
      let max_heap_mb : Int32? = match last_string(ctx, "maxHeap") {
        Some(raw) => {
          let parsed = @string.parse_int(raw[:]) catch {
            _ => return CliError("invalid --max-heap value '\{raw}'")
          }
          Some(parsed)
        }
        None => None
      }
      let max_stack_kb : Int32? = match last_string(ctx, "maxStack") {
        Some(raw) => {
          let parsed = @string.parse_int(raw[:]) catch {
            _ => return CliError("invalid --max-stack value '\{raw}'")
          }
          Some(parsed)
        }
        None => None
      }
      Run(
        eval_code~,
        file_path~,
        ts_mode=last_bool(ctx, "ts"),
        esm_mode=last_bool(ctx, "esm"),
        async_mode=last_bool(ctx, "async"),
        timeout_ms~,
        max_heap_mb~,
        max_stack_kb~,
      )
    }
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
fn is_ts_file(path : String) -> Bool {
  path.has_suffix(".ts") || path.has_suffix(".mts") || path.has_suffix(".cts")
}

///|
fn is_esm_file(path : String) -> Bool {
  path.has_suffix(".mjs") || path.has_suffix(".mts")
}

///|
fn install_console(ctx : @v8.Context) -> Unit raise @v8.V8Error {
  ctx.register_fn("__mbt_v8_print", args => {
    println(args.join(" "))
    ""
  })
  ignore(
    ctx.eval_js(
      (
        #|globalThis.console = {
        #|  log: (...args) => __mbt_v8_print(...args.map(a => typeof a === 'object' && a !== null ? JSON.stringify(a) : String(a))),
        #|  info: (...args) => __mbt_v8_print(...args.map(a => typeof a === 'object' && a !== null ? JSON.stringify(a) : String(a))),
        #|  warn: (...args) => __mbt_v8_print(...args.map(a => typeof a === 'object' && a !== null ? JSON.stringify(a) : String(a))),
        #|  error: (...args) => __mbt_v8_print(...args.map(a => typeof a === 'object' && a !== null ? JSON.stringify(a) : String(a))),
        #|};
      ),
      filename="<console>",
    ),
  )
}

///|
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
    // Preload any static relative specifiers (`from '...'` / `from "..."` / `import '...'`)
    // asynchronously because V8's ESM resolver callback is synchronous.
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
                let dep_bytes = @fs.read_binary(resolved)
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
async fn main {
  let raw_args = @env.args()
  let user_argv : Array[String] = []
  for i in 1..<raw_args.length() {
    user_argv.push(raw_args[i])
  }

  let (
    eval_code,
    file_path,
    ts_mode,
    esm_mode,
    async_mode,
    timeout_ms,
    max_heap_mb,
    max_stack_kb,
  ) = match parse_cli(user_argv, @v8.v8_version()) {
    ShowHelp(text) | ShowVersion(text) => {
      println(text)
      return
    }
    CliError(msg) => {
      println("Error: \{msg}")
      @env.exit(2)
      return
    }
    Run(
      eval_code~,
      file_path~,
      ts_mode~,
      esm_mode~,
      async_mode~,
      timeout_ms~,
      max_heap_mb~,
      max_stack_kb~,
    ) =>
      (
        eval_code, file_path, ts_mode, esm_mode, async_mode, timeout_ms, max_heap_mb,
        max_stack_kb,
      )
  }

  @v8.init_v8()
  let iso = @v8.Isolate::new(max_heap_mb?, max_stack_kb?) catch {
    err => {
      println("Error: \{err}")
      @env.exit(1)
    }
  }
  defer iso.dispose()

  let ctx = @v8.Context::new(iso) catch {
    err => {
      println("Error: \{err}")
      @env.exit(1)
    }
  }
  defer ctx.dispose()

  install_console(ctx) catch {
    err => {
      println("Error: \{err}")
      @env.exit(1)
    }
  }

  match eval_code {
    Some(code) => {
      let filename = if ts_mode { "<eval>.ts" } else { "<eval>.js" }
      let res = try {
        if esm_mode {
          let resolver : (String, String) -> (String, Bytes) raise @v8.V8Error = (
            _ref,
            req,
          ) => {
            raise @v8.ModuleError(
              message="Cannot resolve '\{req}' in inline --eval",
              stack="",
              line=-1,
              column=-1,
            )
          }
          if async_mode {
            ctx.eval_esm_async(
              filename,
              @utf8.encode(code),
              resolver,
              timeout_ms?,
            )
          } else {
            ctx.eval_esm(filename, @utf8.encode(code), resolver, timeout_ms?)
          }
        } else if ts_mode {
          ctx.eval_ts(code, filename~, timeout_ms?)
        } else if async_mode {
          ctx.eval_js_async(code, filename~, timeout_ms?)
        } else {
          ctx.eval_js(code, filename~, timeout_ms?)
        }
      } catch {
        err => {
          println("Error: \{err}")
          @env.exit(1)
          ""
        }
      }
      if res != "undefined" {
        println(res)
      }
    }
    None =>
      match file_path {
        Some(path) => {
          if !@fs.exists(path) {
            println("Error: file not found: \{path}")
            @env.exit(1)
          }
          let raw_bytes = @fs.read_binary(path)
          let use_ts = ts_mode || is_ts_file(path)
          let use_esm = esm_mode || is_esm_file(path)
          let norm_entry = normalize_path(path)
          let res = try {
            if use_esm {
              let mod_cache : Map[String, Bytes] = Map([])
              preload_module_graph(norm_entry, raw_bytes, mod_cache)
              let resolver : (String, String) -> (String, Bytes) raise @v8.V8Error = (
                referrer,
                requested,
              ) => {
                let resolved = resolve_relative_specifier(referrer, requested)
                match mod_cache.get(resolved) {
                  Some(bytes) => (resolved, bytes)
                  None =>
                    raise @v8.ModuleError(
                      message="Module not found: \{requested} (resolved: \{resolved})",
                      stack="",
                      line=-1,
                      column=-1,
                    )
                }
              }
              if async_mode {
                ctx.eval_esm_async(norm_entry, raw_bytes, resolver, timeout_ms?)
              } else {
                ctx.eval_esm(norm_entry, raw_bytes, resolver, timeout_ms?)
              }
            } else if use_ts {
              @utf8.decode_lossy(
                ctx.eval_ts_utf8(raw_bytes, filename=norm_entry, timeout_ms?),
              )
            } else if async_mode {
              ctx.eval_js_async(
                @utf8.decode_lossy(raw_bytes),
                filename=norm_entry,
                timeout_ms?,
              )
            } else {
              @utf8.decode_lossy(
                ctx.eval_js_utf8(raw_bytes, filename=norm_entry, timeout_ms?),
              )
            }
          } catch {
            err => {
              println("Error: \{err}")
              @env.exit(1)
              ""
            }
          }
          if res != "undefined" {
            println(res)
          }
        }
        None => ()
      }
  }
}
