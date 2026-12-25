///|
fn print_usage() -> Unit {
  println("Usage: mbt-v8 [OPTIONS] [FILE]")
  println("")
  println("Options:")
  println(
    "  -e, --eval <code>     Evaluate inline JavaScript (or TypeScript with --ts)",
  )
  println("  --ts                  Strip TypeScript types before evaluation")
  println("  --esm                 Evaluate as ES module (auto for .mjs/.mts)")
  println("  --async               Drive Promise / timers / top-level await")
  println("  --timeout <ms>        Execution timeout in milliseconds")
  println("  --max-heap <mb>       V8 heap ceiling in MiB")
  println("  -V, --version         Print V8 version and exit")
  println("  -h, --help            Show this help message")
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
  let args = @env.args()
  let mut eval_code : String? = None
  let mut file_path : String? = None
  let mut ts_mode = false
  let mut esm_mode = false
  let mut async_mode = false
  let mut timeout_ms : Int32? = None
  let mut max_heap_mb : Int32? = None

  let mut i = 1
  while i < args.length() {
    let arg = args[i]
    match arg {
      "-h" | "--help" => {
        print_usage()
        return
      }
      "-V" | "--version" => {
        println("mbt-v8 (V8 \{@v8.v8_version()})")
        return
      }
      "--ts" => {
        ts_mode = true
        i += 1
      }
      "--esm" => {
        esm_mode = true
        i += 1
      }
      "--async" => {
        async_mode = true
        i += 1
      }
      "-e" | "--eval" => {
        if i + 1 >= args.length() {
          println("Error: \{arg} requires a code string")
          @env.exit(2)
        }
        eval_code = Some(args[i + 1])
        i += 2
      }
      "--timeout" => {
        if i + 1 >= args.length() {
          println("Error: --timeout requires milliseconds")
          @env.exit(2)
        }
        let parsed = @string.parse_int(args[i + 1][:]) catch {
          _ => {
            println("Error: invalid --timeout value '\{args[i + 1]}'")
            @env.exit(2)
          }
        }
        timeout_ms = Some(parsed)
        i += 2
      }
      "--max-heap" => {
        if i + 1 >= args.length() {
          println("Error: --max-heap requires MiB integer")
          @env.exit(2)
        }
        let parsed = @string.parse_int(args[i + 1][:]) catch {
          _ => {
            println("Error: invalid --max-heap value '\{args[i + 1]}'")
            @env.exit(2)
          }
        }
        max_heap_mb = Some(parsed)
        i += 2
      }
      _ => {
        if arg.has_prefix("-") {
          println("Error: unknown option '\{arg}'")
          @env.exit(2)
        }
        file_path = Some(arg)
        i += 1
      }
    }
  }

  if eval_code is None && file_path is None {
    print_usage()
    return
  }

  @v8.init_v8()
  let iso = @v8.Isolate::new(max_heap_mb?) catch {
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
