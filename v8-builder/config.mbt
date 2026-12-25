///|
/// Default pinned V8 version aligned with Chrome 159 Stable.
pub let default_v8_version : String = "15.9.128.73"

///|
/// Build target metadata for prebuilt `libv8_monolith` archives.
#derive(Eq, Debug)
pub struct Target {
  id : String
  gn_os : String
  gn_cpu : String
  lib_name : String
  archive_ext : String
  is_windows : Bool
}

///|
/// Resolve a target identifier (`linux-x64`, `linux-arm64`, `darwin-arm64`,
/// `darwin-x64`, `win32-x64`, `win32-arm64`).
pub fn resolve_target(id : String) -> Target? {
  match id {
    "linux-x64" =>
      Some({
        id: "linux-x64",
        gn_os: "linux",
        gn_cpu: "x64",
        lib_name: "libv8_monolith.a",
        archive_ext: "tar.gz",
        is_windows: false,
      })
    "linux-arm64" =>
      Some({
        id: "linux-arm64",
        gn_os: "linux",
        gn_cpu: "arm64",
        lib_name: "libv8_monolith.a",
        archive_ext: "tar.gz",
        is_windows: false,
      })
    "darwin-arm64" =>
      Some({
        id: "darwin-arm64",
        gn_os: "mac",
        gn_cpu: "arm64",
        lib_name: "libv8_monolith.a",
        archive_ext: "tar.gz",
        is_windows: false,
      })
    "darwin-x64" =>
      Some({
        id: "darwin-x64",
        gn_os: "mac",
        gn_cpu: "x64",
        lib_name: "libv8_monolith.a",
        archive_ext: "tar.gz",
        is_windows: false,
      })
    "win32-x64" =>
      Some({
        id: "win32-x64",
        gn_os: "win",
        gn_cpu: "x64",
        lib_name: "v8_monolith.lib",
        archive_ext: "zip",
        is_windows: true,
      })
    "win32-arm64" =>
      Some({
        id: "win32-arm64",
        gn_os: "win",
        gn_cpu: "arm64",
        lib_name: "v8_monolith.lib",
        archive_ext: "zip",
        is_windows: true,
      })
    _ => None
  }
}

///|
/// Full configuration for a `libv8_monolith` build.
/// Currently ships one default full-featured configuration (Intl + embedded ICU
/// + Temporal + WebAssembly + pointer compression + system STL ABI).
#derive(Eq, Debug)
pub struct BuildConfig {
  version : String
  target : Target
  work_dir : String
  out_dir : String
  depot_tools_dir : String?
  win_sdk_version : String?
  jobs : Int32?
  dry_run : Bool
}

///|
/// Create a default `BuildConfig` for the given target.
pub fn BuildConfig::new(
  target : Target,
  version~ : String = default_v8_version,
  work_dir~ : String = ".v8-build",
  out_dir~ : String = "dist/v8",
  depot_tools_dir~ : String? = None,
  win_sdk_version~ : String? = None,
  jobs~ : Int32? = None,
  dry_run~ : Bool = false,
) -> BuildConfig {
  {
    version,
    target,
    work_dir,
    out_dir,
    depot_tools_dir,
    win_sdk_version,
    jobs,
    dry_run,
  }
}

///|
/// Standardized archive filename, e.g. `v8-15.9.128.73-linux-x64.tar.gz`.
pub fn BuildConfig::archive_name(self : BuildConfig) -> String {
  "v8-\{self.version}-\{self.target.id}.\{self.target.archive_ext}"
}

///|
/// Standardized staging directory name inside `out_dir`.
pub fn BuildConfig::stage_dir_name(self : BuildConfig) -> String {
  "v8-\{self.version}-\{self.target.id}"
}

///|
/// Lowercase ASCII string helper.
pub fn to_lower_ascii(s : String) -> String {
  let sb = StringBuilder(capacity=s.length())
  for ch in s {
    if ch >= 'A' && ch <= 'Z' {
      sb.write_char((ch.to_int() + 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Join two filesystem paths using `/`.
pub fn join_path(a : String, b : String) -> String {
  if a.length() == 0 {
    b
  } else if a.has_suffix("/") || a.has_suffix("\\") {
    a + b
  } else {
    a + "/" + b
  }
}

///|
/// Detect the current host target (`linux-x64`, `linux-arm64`, `darwin-arm64`,
/// `darwin-x64`, `win32-x64`, `win32-arm64`).
pub async fn detect_host_target() -> Target {
  if @env.get_env_var("OS") == Some("Windows_NT") {
    let arch = to_lower_ascii(
      @env.get_env_var("PROCESSOR_ARCHITECTURE").unwrap_or("amd64"),
    )
    let id = if arch == "arm64" || arch == "aarch64" {
      "win32-arm64"
    } else if arch == "amd64" || arch == "x64" || arch == "x86_64" {
      "win32-x64"
    } else {
      fail("Unsupported Windows architecture: \{arch}")
    }
    return match resolve_target(id) {
      Some(t) => t
      None => fail("Unreachable target id: \{id}")
    }
  }
  let os_res = @process.run("uname", ["-s"], stdout=Collect)
  let arch_res = @process.run("uname", ["-m"], stdout=Collect)
  let os_name = os_res.stdout_text().trim().to_owned()
  let arch_name = arch_res.stdout_text().trim().to_owned()
  let id = match (os_name, arch_name) {
    ("Darwin", "arm64") | ("Darwin", "aarch64") => "darwin-arm64"
    ("Darwin", "x86_64") => "darwin-x64"
    ("Linux", "x86_64") | ("Linux", "amd64") => "linux-x64"
    ("Linux", "aarch64") | ("Linux", "arm64") => "linux-arm64"
    _ => fail("Unsupported host platform: \{os_name} / \{arch_name}")
  }
  match resolve_target(id) {
    Some(t) => t
    None => fail("Unreachable target id: \{id}")
  }
}
