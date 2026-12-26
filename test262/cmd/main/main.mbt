///|
priv enum Test262CliAction {
  ShowHelp(String)
  CliError(String)
  Run(
    root_override~ : String?,
    mode~ : @test262.RunMode,
    limit~ : Int32,
    timeout_ms~ : Int32,
    max_failures~ : Int32,
    verbose~ : Bool,
    targets~ : Array[String],
  )
}

///|
fn build_test262_cli() -> @cac.CAC {
  let cli = @cac.new(name="mbt-v8-test262", coerce_numbers=false)
  cli
  .command("[...paths]", description="Run TC39 Test262 conformance suites")
  .option(
    "--test262 <dir>",
    "Path to tc39/test262 checkout (default: target/test262)",
    option_type=String,
  )
  .option(
    "--mode <mode>",
    "Strictness mode: default | strict | both",
    default=Json::string("default"),
    option_type=String,
  )
  .option(
    "--limit <n>",
    "Stop after processing <n> test files",
    option_type=String,
  )
  .option(
    "--timeout <ms>",
    "Per-test timeout in ms",
    default=Json::string("5000"),
    option_type=String,
  )
  .option(
    "--max-failures <n>",
    "Max failure details to print",
    default=Json::string("20"),
    option_type=String,
  )
  .option("-v, --verbose", "Print every pass/fail result", option_type=Bool)
  .example(
    "moon run --release test262/cmd/main -- language/expressions/addition",
  )
  .example(
    "moon run --release test262/cmd/main -- built-ins/JSON built-ins/Set",
  )
  .example(
    "moon run --release test262/cmd/main -- --mode both --limit 500 language/statements",
  )
  |> ignore
  cli.help() |> ignore
  cli
}

///|
/// Package-level singleton CLI parser: avoids creating transient `CAC <-> Command`
/// reference cycles in `unmbt/cac@0.1.1` on every `parse_test262_cli` call under
/// Linux LeakSanitizer.
let test262_cli_app : @cac.CAC = build_test262_cli()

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
fn parse_test262_cli(argv : Array[String]) -> Test262CliAction {
  let cli = test262_cli_app
  let outcome = cli.parse(argv~, run=false) catch {
    err => return CliError("\{err}")
  }
  match outcome {
    Help(text) | Version(text) => ShowHelp(text)
    Matched(ctx) => {
      let mode_str = last_string(ctx, "mode").unwrap_or("default")
      let mode : @test262.RunMode = match mode_str {
        "default" => Default
        "strict" => Strict
        "both" => Both
        other =>
          return CliError(
            "unknown mode '\{other}' (expected default|strict|both)",
          )
      }
      let limit = match last_string(ctx, "limit") {
        Some(raw) =>
          @string.parse_int(raw[:]) catch {
            _ => return CliError("invalid --limit value '\{raw}'")
          }
        None => 0
      }
      let timeout_raw = last_string(ctx, "timeout").unwrap_or("5000")
      let timeout_ms = @string.parse_int(timeout_raw[:]) catch {
        _ => return CliError("invalid --timeout value '\{timeout_raw}'")
      }
      let max_fail_raw = last_string(ctx, "maxFailures").unwrap_or("20")
      let max_failures = @string.parse_int(max_fail_raw[:]) catch {
        _ => return CliError("invalid --max-failures value '\{max_fail_raw}'")
      }
      let targets : Array[String] = []
      for p in ctx.rest() {
        targets.push(p)
      }
      for p in ctx.raw_rest {
        targets.push(p)
      }
      Run(
        root_override=last_string(ctx, "test262"),
        mode~,
        limit~,
        timeout_ms~,
        max_failures~,
        verbose=last_bool(ctx, "verbose"),
        targets~,
      )
    }
  }
}

///|
async fn detect_default_root() -> String {
  if @fs.exists("target/test262") {
    "target/test262"
  } else if @fs.exists("../target/test262") {
    "../target/test262"
  } else {
    "target/test262"
  }
}

///|
async fn resolve_target_path(test_dir : String, arg : String) -> String {
  if @fs.exists(arg) {
    arg
  } else {
    @test262.join_path(test_dir, arg)
  }
}

///|
async fn main {
  let raw_args = @env.args()
  let user_argv : Array[String] = []
  for i in 1..<raw_args.length() {
    user_argv.push(raw_args[i])
  }

  let (root_override, mode, limit, timeout_ms, max_failures, verbose, targets) = match
    parse_test262_cli(user_argv) {
    ShowHelp(text) => {
      println(text)
      return
    }
    CliError(msg) => {
      println("Error: \{msg}")
      @env.exit(2)
      return
    }
    Run(
      root_override~,
      mode~,
      limit~,
      timeout_ms~,
      max_failures~,
      verbose~,
      targets~,
    ) =>
      (root_override, mode, limit, timeout_ms, max_failures, verbose, targets)
  }

  let root = match root_override {
    Some(r) => r
    None => detect_default_root()
  }

  let harness_dir = @test262.join_path(root, "harness")
  let test_dir = @test262.join_path(root, "test")
  if !@fs.exists(harness_dir) || !@fs.exists(test_dir) {
    println("Test262 checkout not found at '\{root}'.")
    println("Clone tc39/test262 first:")
    println(
      "  git clone --depth 1 https://github.com/tc39/test262.git target/test262",
    )
    @env.exit(1)
  }

  let files : Array[String] = []
  if targets.length() == 0 {
    let found = @test262.collect_test_files(test_dir) catch {
      err => {
        println("Error scanning \{test_dir}: \{err}")
        @env.exit(1)
        []
      }
    }
    for f in found {
      files.push(f)
    }
  } else {
    for target in targets {
      let resolved = resolve_target_path(test_dir, target)
      if !@fs.exists(resolved) {
        println("Error: path not found: \{target} (tried \{resolved})")
        @env.exit(1)
      }
      let found = @test262.collect_test_files(resolved) catch {
        err => {
          println("Error scanning \{resolved}: \{err}")
          @env.exit(1)
          []
        }
      }
      for f in found {
        files.push(f)
      }
    }
  }

  let start_ms = @async.now()
  let summary = @test262.run_test_files(
    files,
    harness_dir,
    mode~,
    limit~,
    timeout_ms~,
    verbose~,
  )
  let elapsed_ms = @async.now() - start_ms

  println(
    "test262: \{summary.passed} passed, \{summary.failed} failed, \{summary.skipped} skipped (total \{summary.total}) in \{elapsed_ms}ms",
  )

  if summary.failures.length() > 0 {
    let shown = if summary.failures.length() > max_failures {
      max_failures
    } else {
      summary.failures.length()
    }
    println("")
    println("Failures (showing \{shown} of \{summary.failures.length()}):")
    for idx in 0..<shown {
      let f = summary.failures[idx]
      println("  - \{f.path}: \{f.message}")
    }
  }

  if summary.failed > 0 {
    @env.exit(1)
  }
}
