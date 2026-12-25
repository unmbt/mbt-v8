///|
fn is_host_windows() -> Bool {
  @env.get_env_var("OS") == Some("Windows_NT")
}

///|
fn to_win_path(p : String) -> String {
  p.replace_all(old="/", new="\\")
}

///|
fn resolve_depot_tool(config : BuildConfig, tool : String) -> String {
  match config.depot_tools_dir {
    Some(dt) if dt.length() > 0 => {
      let full = join_path(dt, tool)
      if is_host_windows() {
        to_win_path(full)
      } else {
        full
      }
    }
    _ => tool
  }
}

///|
fn build_depot_env(config : BuildConfig) -> Map[String, String] {
  let env_map : Map[String, String] = { "DEPOT_TOOLS_WIN_TOOLCHAIN": "0" }
  if config.depot_tools_dir is Some(dt) && dt.length() > 0 {
    let is_win = is_host_windows()
    let sep = if is_win { ";" } else { ":" }
    let dt_norm = if is_win { to_win_path(dt) } else { dt }
    let existing = @env.get_env_var("PATH").unwrap_or("")
    env_map["PATH"] = if existing.length() > 0 {
      dt_norm + sep + existing
    } else {
      dt_norm
    }
  }
  env_map
}

///|
/// Run a command (wrapping `.bat`/`.cmd` via `cmd.exe /c` on Windows) and fail on non-zero exit.
async fn run_checked(
  program : String,
  args : Array[String],
  cwd~ : String = "",
  extra_env~ : Map[String, String] = Map([]),
  use_cmd_on_win~ : Bool = false,
  dry_run~ : Bool = false,
) -> Unit {
  let cmd_preview = program + " " + args.join(" ")
  if dry_run {
    let cwd_note = if cwd.length() > 0 { " (cwd=\{cwd})" } else { "" }
    println("[v8-builder][dry-run] \{cmd_preview}\{cwd_note}")
    return
  }
  let (actual_prog, actual_args) = if use_cmd_on_win && is_host_windows() {
    let wrapped : Array[String] = ["/c", program]
    for a in args {
      wrapped.push(a)
    }
    ("cmd.exe", wrapped)
  } else {
    (program, args)
  }
  let res = if cwd.length() > 0 {
    @process.run(
      actual_prog,
      actual_args,
      cwd~,
      extra_env~,
      stdout=Inherit,
      stderr=Inherit,
    )
  } else {
    @process.run(
      actual_prog,
      actual_args,
      extra_env~,
      stdout=Inherit,
      stderr=Inherit,
    )
  }
  if res.exit_code != 0 {
    fail("Command failed (exit \{res.exit_code}): \{cmd_preview}")
  }
}

///|
async fn run_collect(
  program : String,
  args : Array[String],
  cwd~ : String = "",
  extra_env~ : Map[String, String] = Map([]),
  use_cmd_on_win~ : Bool = false,
) -> String {
  let (actual_prog, actual_args) = if use_cmd_on_win && is_host_windows() {
    let wrapped : Array[String] = ["/c", program]
    for a in args {
      wrapped.push(a)
    }
    ("cmd.exe", wrapped)
  } else {
    (program, args)
  }
  let res = if cwd.length() > 0 {
    @process.run(
      actual_prog,
      actual_args,
      cwd~,
      extra_env~,
      stdout=Collect,
      stderr=Inherit,
    )
  } else {
    @process.run(
      actual_prog,
      actual_args,
      extra_env~,
      stdout=Collect,
      stderr=Inherit,
    )
  }
  if res.exit_code != 0 {
    let joined = args.join(" ")
    fail("Command failed (exit \{res.exit_code}): \{program} \{joined}")
  }
  res.stdout_text()
}

///|
/// Recursively copy files and subdirectories from `src` to `dst`.
async fn copy_tree(src : String, dst : String) -> Unit {
  @fs.mkdir(dst, recursive=true, allow_existing=true)
  for entry in @fs.readdir(src) {
    let src_path = join_path(src, entry)
    let dst_path = join_path(dst, entry)
    match @fs.kind(src_path) {
      Directory => copy_tree(src_path, dst_path)
      Regular => {
        let data = @fs.read_binary(src_path)
        @fs.write_binary(dst_path, data)
      }
      _ => ()
    }
  }
}

///|
/// Render `.gclient` spec for direct tag checkout without double-syncing HEAD.
pub fn render_gclient_spec() -> String {
  let sb = StringBuilder(capacity=256)
  sb.write_string("solutions = [\n")
  sb.write_string("  {\n")
  sb.write_string("    \"name\": \"v8\",\n")
  sb.write_string(
    "    \"url\": \"https://chromium.googlesource.com/v8/v8.git\",\n",
  )
  sb.write_string("    \"deps_file\": \"DEPS\",\n")
  sb.write_string("    \"managed\": False,\n")
  sb.write_string("    \"custom_deps\": {},\n")
  sb.write_string("  },\n")
  sb.write_string("]\n")
  sb.to_string()
}

///|
/// Step 1: Fetch V8 source tree via direct tag clone + `gclient sync`.
/// Pre-warms `depot_tools` (and `gsutil.py` on Windows) serially before parallel
/// `gclient sync` to avoid Windows `lockfile.LockError` (Win32 error code 6).
pub async fn step_fetch(config : BuildConfig) -> Unit {
  let src_root = join_path(config.work_dir, "v8-src")
  let v8_dir = join_path(src_root, "v8")
  let env_map = build_depot_env(config)
  println("[v8-builder] Step fetch: V8 \{config.version} -> \{v8_dir}")
  if !config.dry_run {
    @fs.mkdir(src_root, recursive=true, allow_existing=true)
    @fs.write_text(join_path(src_root, ".gclient"), render_gclient_spec())
  }

  // Pre-warm depot_tools bootstrap Python (and gsutil on Windows) serially so
  // concurrent gclient workers never race on lockfile.py.
  run_checked(
    resolve_depot_tool(config, "gclient"),
    ["--version"],
    cwd=src_root,
    extra_env=env_map,
    use_cmd_on_win=true,
    dry_run=config.dry_run,
  )
  if is_host_windows() {
    run_checked(
      resolve_depot_tool(config, "python3"),
      [resolve_depot_tool(config, "gsutil.py"), "version"],
      cwd=src_root,
      extra_env=env_map,
      use_cmd_on_win=true,
      dry_run=config.dry_run,
    )
  }

  if !@fs.exists(join_path(v8_dir, ".git")) {
    run_checked(
      "git",
      [
        "clone",
        "--depth=1",
        "--branch",
        config.version,
        "https://chromium.googlesource.com/v8/v8.git",
        "v8",
      ],
      cwd=src_root,
      extra_env=env_map,
      dry_run=config.dry_run,
    )
  } else {
    println("[v8-builder] Reusing existing V8 checkout at \{v8_dir}")
    run_checked(
      "git",
      [
        "fetch",
        "--depth=1",
        "origin",
        "refs/tags/\{config.version}:refs/tags/\{config.version}",
      ],
      cwd=v8_dir,
      extra_env=env_map,
      dry_run=config.dry_run,
    )
    run_checked(
      "git",
      ["checkout", "--force", "refs/tags/\{config.version}"],
      cwd=v8_dir,
      extra_env=env_map,
      dry_run=config.dry_run,
    )
  }

  let sync_args : Array[String] = ["sync", "-D", "--no-history"]
  if is_host_windows() {
    sync_args.push("-j")
    sync_args.push("4")
  }
  run_checked(
    resolve_depot_tool(config, "gclient"),
    sync_args,
    cwd=src_root,
    extra_env=env_map,
    use_cmd_on_win=true,
    dry_run=config.dry_run,
  )
}

///|
/// Step 2: Apply idempotent cross-platform V8 source patches.
pub async fn step_patch(config : BuildConfig) -> Unit {
  let v8_dir = join_path(join_path(config.work_dir, "v8-src"), "v8")
  println("[v8-builder] Step patch: \{v8_dir}")
  let outcomes = apply_v8_patches(v8_dir, config)
  for o in outcomes {
    println("[v8-builder]   patch \{o.name} (\{o.file}): \{o.detail}")
    if o.status == MissingTarget && !config.dry_run {
      fail("Patch target missing: \{o.file}")
    }
  }
}

///|
/// Step 3: Write `out/release/args.gn`, run `gn gen`, capture & verify `gn-args.txt`.
pub async fn step_gen(config : BuildConfig) -> Unit {
  let v8_dir = join_path(join_path(config.work_dir, "v8-src"), "v8")
  let out_rel = "out/release"
  let out_abs = join_path(v8_dir, out_rel)
  let args_gn = render_gn_args(config.target)
  let env_map = build_depot_env(config)
  println(
    "[v8-builder] Step gen: target=\{config.target.id} -> \{out_abs}/args.gn",
  )
  if !config.dry_run {
    @fs.mkdir(out_abs, recursive=true, allow_existing=true)
    @fs.write_text(join_path(out_abs, "args.gn"), args_gn)
  }
  run_checked(
    resolve_depot_tool(config, "gn"),
    ["gen", out_rel],
    cwd=v8_dir,
    extra_env=env_map,
    use_cmd_on_win=true,
    dry_run=config.dry_run,
  )
  if config.dry_run {
    println("[v8-builder][dry-run] gn args \{out_rel} --list > gn-args.txt")
    return
  }
  let gn_list = run_collect(
    resolve_depot_tool(config, "gn"),
    ["args", out_rel, "--list"],
    cwd=v8_dir,
    extra_env=env_map,
    use_cmd_on_win=true,
  )
  @fs.write_text(join_path(out_abs, "gn-args.txt"), gn_list)
  let mismatches = verify_gn_args_list(gn_list)
  if mismatches.length() > 0 {
    let report = mismatches.join("\n  - ")
    fail("GN args verification failed:\n  - \{report}")
  }
  println(
    "[v8-builder] GN args verified OK (Intl + embedded ICU + Temporal + system STL).",
  )
}

///|
/// Step 4: Compile `v8_monolith` static library with Ninja.
pub async fn step_compile(config : BuildConfig) -> Unit {
  let v8_dir = join_path(join_path(config.work_dir, "v8-src"), "v8")
  let env_map = build_depot_env(config)
  let ninja_args : Array[String] = ["-C", "out/release"]
  if config.jobs is Some(j) && j > 0 {
    ninja_args.push("-j")
    ninja_args.push(j.to_string())
  }
  ninja_args.push("v8_monolith")
  let joined = ninja_args.join(" ")
  println("[v8-builder] Step compile: ninja \{joined}")
  run_checked(
    resolve_depot_tool(config, "ninja"),
    ninja_args,
    cwd=v8_dir,
    extra_env=env_map,
    use_cmd_on_win=true,
    dry_run=config.dry_run,
  )
}

///|
/// Step 5: Stage `include/`, `lib/`, `gn-args.txt`, `build_meta.json`,
/// package archive (`.tar.gz` or `.zip`), and emit `.sha256` + `SHA256SUMS.txt`.
pub async fn step_package(config : BuildConfig) -> String {
  let v8_dir = join_path(join_path(config.work_dir, "v8-src"), "v8")
  let out_abs = join_path(v8_dir, "out/release")
  let stage_dir = join_path(config.out_dir, config.stage_dir_name())
  let archive_name = config.archive_name()
  let archive_path = join_path(config.out_dir, archive_name)
  println("[v8-builder] Step package: \{stage_dir} -> \{archive_path}")

  if config.dry_run {
    println(
      "[v8-builder][dry-run] Would stage include/, lib/\{config.target.lib_name}, gn-args.txt, build_meta.json",
    )
    println(
      "[v8-builder][dry-run] Would create \{archive_path} and \{archive_path}.sha256",
    )
    return archive_path
  }

  let lib_src = join_path(join_path(out_abs, "obj"), config.target.lib_name)
  if !@fs.exists(lib_src) {
    fail("Built static library not found: \{lib_src}")
  }
  let inc_src = join_path(v8_dir, "include")
  if !@fs.exists(join_path(inc_src, "v8.h")) {
    fail("V8 headers not found: \{inc_src}")
  }

  @fs.remove(stage_dir, recursive=true, allow_missing=true)
  @fs.mkdir(join_path(stage_dir, "lib"), recursive=true, allow_existing=true)
  copy_tree(inc_src, join_path(stage_dir, "include"))
  let lib_bytes = @fs.read_binary(lib_src)
  @fs.write_binary(
    join_path(join_path(stage_dir, "lib"), config.target.lib_name),
    lib_bytes,
  )

  let gn_list_src = join_path(out_abs, "gn-args.txt")
  let flags = if @fs.exists(gn_list_src) {
    let gn_text = @fs.read_text(gn_list_src)
    @fs.write_text(join_path(stage_dir, "gn-args.txt"), gn_text)
    resolve_flags_from_gn_list(gn_text)
  } else {
    default_resolved_flags()
  }

  // Write initial build_meta.json (sha256 populated outside archive in .sha256)
  let stage_meta = render_build_meta(config, flags, "")
  @fs.write_text(join_path(stage_dir, "build_meta.json"), stage_meta)

  @fs.remove(archive_path, allow_missing=true)
  if config.target.is_windows {
    run_checked("pwsh", [
      "-NoProfile",
      "-Command",
      "Compress-Archive -Path '\{stage_dir}' -DestinationPath '\{archive_path}' -Force",
    ])
  } else {
    run_checked("tar", [
      "-czf",
      archive_path,
      "-C",
      config.out_dir,
      config.stage_dir_name(),
    ])
  }

  let digest = sha256_file(archive_path)
  let sha_line = "\{digest}  \{archive_name}\n"
  @fs.write_text(archive_path + ".sha256", sha_line)
  let final_meta = render_build_meta(config, flags, digest)
  @fs.write_text(
    join_path(config.out_dir, "build_meta-\{config.target.id}.json"),
    final_meta,
  )
  println("[v8-builder] Packaged \{archive_path}")
  println("[v8-builder] SHA-256 = \{digest}")
  archive_path
}

///|
/// Step 6 (Verification): Compile and run a C++20 smoke test linking against a
/// staged `include/` + `lib/<lib_name>` directory using the system compiler.
pub async fn step_smoke(
  target : Target,
  stage_dir : String,
  dry_run~ : Bool = false,
) -> Unit {
  let smoke_dir = join_path(stage_dir, ".smoke-tmp")
  let cpp_path = join_path(smoke_dir, "smoke.cc")
  let exe_path = join_path(
    smoke_dir,
    if target.is_windows {
      "smoke.exe"
    } else {
      "smoke"
    },
  )
  let inc_dir = join_path(stage_dir, "include")
  let lib_dir = join_path(stage_dir, "lib")
  let lib_path = join_path(lib_dir, target.lib_name)

  let flags = {
    let gn_path = join_path(stage_dir, "gn-args.txt")
    if !dry_run && @fs.exists(gn_path) {
      resolve_flags_from_gn_list(@fs.read_text(gn_path))
    } else {
      default_resolved_flags()
    }
  }
  let defines = derive_abi_defines(flags)

  println(
    "[v8-builder] Step smoke: compiling & running C++20 ABI/Intl/Temporal probe",
  )
  if !dry_run {
    @fs.remove(smoke_dir, recursive=true, allow_missing=true)
    @fs.mkdir(smoke_dir, recursive=true, allow_existing=true)
    @fs.write_text(cpp_path, render_smoke_cpp())
  }

  if target.is_windows {
    let cl_args : Array[String] = [
      "/nologo", "/std:c++20", "/EHsc", "/MT", "/I", inc_dir,
    ]
    for d in defines {
      cl_args.push("/D" + d)
    }
    cl_args.push(cpp_path)
    cl_args.push("/Fe:" + exe_path)
    cl_args.push("/Fo:" + join_path(smoke_dir, "smoke.obj"))
    cl_args.push("/link")
    cl_args.push(lib_path)
    cl_args.push("winmm.lib")
    cl_args.push("dbghelp.lib")
    cl_args.push("shlwapi.lib")
    cl_args.push("advapi32.lib")
    run_checked("cl.exe", cl_args, dry_run~)
  } else {
    let cxx = @env.get_env_var("CXX").unwrap_or("clang++")
    let cxx_args : Array[String] = [
      "-std=c++20", "-fno-rtti", "-O2", "-I", inc_dir,
    ]
    for d in defines {
      cxx_args.push("-D" + d)
    }
    cxx_args.push(cpp_path)
    cxx_args.push(lib_path)
    if target.gn_os == "mac" {
      cxx_args.push("-lc++")
    } else {
      cxx_args.push("-lstdc++")
      cxx_args.push("-lpthread")
      cxx_args.push("-ldl")
      cxx_args.push("-lm")
    }
    cxx_args.push("-o")
    cxx_args.push(exe_path)
    run_checked(cxx, cxx_args, dry_run~)
  }

  run_checked(exe_path, [], dry_run~)
  if !dry_run {
    @fs.remove(smoke_dir, recursive=true, allow_missing=true)
  }
  println(
    "[v8-builder] Smoke test PASSED (system STL + Intl/ICU + Temporal + Wasm).",
  )
}

///|
/// Execute the complete pipeline: fetch -> patch -> gen -> compile -> package.
pub async fn run_all(config : BuildConfig) -> String {
  step_fetch(config)
  step_patch(config)
  step_gen(config)
  step_compile(config)
  step_package(config)
}
