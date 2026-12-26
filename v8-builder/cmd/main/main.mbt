///|
fn print_usage() -> Unit {
  println("Usage: v8-builder <COMMAND> [OPTIONS]")
  println("")
  println("Commands:")
  println(
    "  print-args   Print rendered args.gn and build_meta.json preview (no checkout)",
  )
  println(
    "  fetch        Fetch V8 source via depot_tools and checkout pinned tag",
  )
  println(
    "  patch        Apply idempotent cross-platform patches to V8 checkout",
  )
  println(
    "  gen          Generate out/release/args.gn, run gn gen, and verify ABI",
  )
  println("  compile      Build v8_monolith with Ninja")
  println("  package      Stage artifacts, create archive, and write SHA-256")
  println(
    "  smoke        Compile & run C++20 ABI/Intl/Temporal probe on stage dir",
  )
  println("  all          Run fetch -> patch -> gen -> compile -> package")
  println("")
  println("Options:")
  println(
    "  --version <ver>       V8 tag version (default: \{@builder.default_v8_version})",
  )
  println(
    "  --target <id>         Target: linux-x64 | linux-arm64 | darwin-arm64 |",
  )
  println(
    "                        darwin-x64 | win32-x64 | win32-arm64 (default: host)",
  )
  println(
    "  --work-dir <dir>      Working directory for v8-src (default: .v8-build)",
  )
  println(
    "  --out-dir <dir>       Output directory for archives (default: dist/v8)",
  )
  println("  --stage-dir <dir>     Staged directory for smoke test")
  println(
    "  --depot-tools <dir>   Path to depot_tools directory to prepend to PATH",
  )
  println(
    "  --win-sdk <ver>       Override Windows SDK version (e.g. 10.0.26100.0)",
  )
  println("  --jobs <n>            Ninja parallel jobs (-j)")
  println(
    "  --dry-run             Print planned commands without modifying files",
  )
  println("  -h, --help            Show this help message")
}

///|
async fn main {
  let args = @env.args()
  if args.length() < 2 {
    print_usage()
    return
  }
  let cmd = args[1]
  if cmd == "-h" || cmd == "--help" || cmd == "help" {
    print_usage()
    return
  }

  let mut version = @builder.default_v8_version
  let mut target_override : String? = None
  let mut work_dir = ".v8-build"
  let mut out_dir = "dist/v8"
  let mut stage_dir_override : String? = None
  let mut depot_tools_dir : String? = None
  let mut win_sdk_version : String? = None
  let mut jobs : Int32? = None
  let mut dry_run = false

  let mut i = 2
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      print_usage()
      return
    } else if a == "--dry-run" {
      dry_run = true
      i += 1
    } else if a == "--version" && i + 1 < args.length() {
      version = args[i + 1]
      i += 2
    } else if a == "--target" && i + 1 < args.length() {
      target_override = Some(args[i + 1])
      i += 2
    } else if a == "--work-dir" && i + 1 < args.length() {
      work_dir = args[i + 1]
      i += 2
    } else if a == "--out-dir" && i + 1 < args.length() {
      out_dir = args[i + 1]
      i += 2
    } else if a == "--stage-dir" && i + 1 < args.length() {
      stage_dir_override = Some(args[i + 1])
      i += 2
    } else if a == "--depot-tools" && i + 1 < args.length() {
      depot_tools_dir = Some(args[i + 1])
      i += 2
    } else if a == "--win-sdk" && i + 1 < args.length() {
      win_sdk_version = Some(args[i + 1])
      i += 2
    } else if a == "--jobs" && i + 1 < args.length() {
      jobs = Some(@string.parse_int(args[i + 1]))
      i += 2
    } else {
      fail("Unknown or incomplete argument: \{a}")
    }
  }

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
