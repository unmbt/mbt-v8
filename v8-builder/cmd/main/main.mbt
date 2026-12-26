///|
priv enum BuilderCliAction {
  ShowHelp(String)
  Run(
    cmd~ : String,
    version~ : String,
    target_override~ : String?,
    work_dir~ : String,
    out_dir~ : String,
    stage_dir_override~ : String?,
    depot_tools_dir~ : String?,
    win_sdk_version~ : String?,
    jobs~ : Int32?,
    dry_run~ : Bool,
  )
}

///|
fn build_builder_cli() -> @cac.CAC {
  // Note: `--version <ver>` specifies the V8 git tag to build, so we must NOT
  // call `cli.version(...)` which would claim `--version`.
  let cli = @cac.new(name="v8-builder", coerce_numbers=false)
  cli
  .option(
    "--version <ver>",
    "V8 tag version",
    default=Json::string(@builder.default_v8_version),
    option_type=String,
  )
  .option(
    "--target <id>",
    "Target: linux-x64 | linux-arm64 | darwin-arm64 | darwin-x64 | win32-x64 | win32-arm64 (default: host)",
    option_type=String,
  )
  .option(
    "--work-dir <dir>",
    "Working directory for v8-src",
    default=Json::string(".v8-build"),
    option_type=String,
  )
  .option(
    "--out-dir <dir>",
    "Output directory for archives",
    default=Json::string("dist/v8"),
    option_type=String,
  )
  .option(
    "--stage-dir <dir>",
    "Staged directory for smoke test",
    option_type=String,
  )
  .option(
    "--depot-tools <dir>",
    "Path to depot_tools directory to prepend to PATH",
    option_type=String,
  )
  .option(
    "--win-sdk <ver>",
    "Override Windows SDK version (e.g. 10.0.26100.0)",
    option_type=String,
  )
  .option("--jobs <n>", "Ninja parallel jobs (-j)", option_type=String)
  .option(
    "--dry-run",
    "Print planned commands without modifying files",
    option_type=Bool,
  )
  .help()
  |> ignore

  cli.command(
    "print-args",
    description="Print rendered args.gn and build_meta.json preview (no checkout)",
  )
  |> ignore
  cli.command(
    "fetch",
    description="Fetch V8 source via depot_tools and checkout pinned tag",
  )
  |> ignore
  cli.command(
    "patch",
    description="Apply idempotent cross-platform patches to V8 checkout",
  )
  |> ignore
  cli.command(
    "gen",
    description="Generate out/release/args.gn, run gn gen, and verify ABI",
  )
  |> ignore
  cli.command("compile", description="Build v8_monolith with Ninja") |> ignore
  cli.command(
    "package",
    description="Stage artifacts, create archive, and write SHA-256",
  )
  |> ignore
  cli.command(
    "smoke",
    description="Compile & run C++20 ABI/Intl/Temporal probe on stage dir",
  )
  |> ignore
  cli.command(
    "all",
    description="Run fetch -> patch -> gen -> compile -> package",
  )
  |> ignore

  cli
}

///|
/// Package-level singleton CLI parser: avoids creating transient `CAC <-> Command`
/// reference cycles in `unmbt/cac@0.1.1` on every `parse_builder_cli` call under
/// Linux LeakSanitizer.
let builder_cli_app : @cac.CAC = build_builder_cli()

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
fn parse_builder_cli(argv : Array[String]) -> BuilderCliAction raise {
  let cli = builder_cli_app
  if argv.is_empty() || argv[0] == "help" {
    match cli.parse(argv=["--help"], run=false) {
      Help(text) | Version(text) => return ShowHelp(text)
      Matched(_) => return ShowHelp(cli.render_help())
    }
  }
  match cli.parse(argv~, run=false) {
    Help(text) => ShowHelp(text)
    Version(text) => ShowHelp(text)
    Matched(ctx) => {
      if ctx.command_name.is_empty() {
        let bad = if ctx.args.length() > 0 { ctx.args[0] } else { argv[0] }
        fail("Unknown command: \{bad} (run with --help)")
      }
      let jobs = match last_string(ctx, "jobs") {
        Some(raw) =>
          Some(
            @string.parse_int(raw[:]) catch {
              _ => fail("Invalid --jobs value: \{raw}")
            },
          )
        None => None
      }
      Run(
        cmd=ctx.command_name,
        version=last_string(ctx, "version").unwrap_or(
          @builder.default_v8_version,
        ),
        target_override=last_string(ctx, "target"),
        work_dir=last_string(ctx, "workDir").unwrap_or(".v8-build"),
        out_dir=last_string(ctx, "outDir").unwrap_or("dist/v8"),
        stage_dir_override=last_string(ctx, "stageDir"),
        depot_tools_dir=last_string(ctx, "depotTools"),
        win_sdk_version=last_string(ctx, "winSdk"),
        jobs~,
        dry_run=last_bool(ctx, "dryRun"),
      )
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

  match parse_builder_cli(user_argv) {
    ShowHelp(text) => {
      println(text)
      return
    }
    Run(
      cmd~,
      version~,
      target_override~,
      work_dir~,
      out_dir~,
      stage_dir_override~,
      depot_tools_dir~,
      win_sdk_version~,
      jobs~,
      dry_run~,
    ) => {
      let target = match target_override {
        Some(id) =>
          match @builder.resolve_target(id) {
            Some(t) => t
            None => fail("Unknown target: \{id}")
          }
        None => @builder.detect_host_target()
      }

      let config = @builder.BuildConfig::new(
        target,
        version~,
        work_dir~,
        out_dir~,
        depot_tools_dir~,
        win_sdk_version~,
        jobs~,
        dry_run~,
      )

      match cmd {
        "print-args" => {
          println("=== args.gn (\{target.id}) ===")
          println(@builder.render_gn_args(target))
          println("=== build_meta.json preview ===")
          println(
            @builder.render_build_meta(
              config,
              @builder.default_resolved_flags(),
              "<computed-at-package-time>",
            ),
          )
        }
        "fetch" => @builder.step_fetch(config)
        "patch" => @builder.step_patch(config)
        "gen" => @builder.step_gen(config)
        "compile" => @builder.step_compile(config)
        "package" => ignore(@builder.step_package(config))
        "smoke" => {
          let stage_dir = match stage_dir_override {
            Some(d) => d
            None => @builder.join_path(config.out_dir, config.stage_dir_name())
          }
          @builder.step_smoke(target, stage_dir, dry_run~)
        }
        "all" => ignore(@builder.run_all(config))
        _ => fail("Unknown command: \{cmd} (run with --help)")
      }
    }
  }
}
