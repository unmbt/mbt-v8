///|
/// Status of a single idempotent V8 source patch.
#derive(Eq, Debug)
pub(all) enum PatchStatus {
  Applied
  AlreadyApplied
  NotApplicable
  MissingTarget
}

///|
/// Result record for one source patch step.
#derive(Eq, Debug)
pub struct PatchOutcome {
  name : String
  file : String
  status : PatchStatus
  detail : String
}

///|
/// Parse dotted numeric version string like `"10.0.26100.0"` for ordering.
fn parse_sdk_tuple(name : String) -> Array[Int32]? {
  let parts : Array[Int32] = []
  for seg in name.split(".") {
    let s = seg.trim().to_owned()
    if s.length() == 0 {
      return None
    }
    let parsed = @string.parse_int(s) catch { _ => return None }
    parts.push(parsed)
  }
  if parts.length() == 4 {
    Some(parts)
  } else {
    None
  }
}

///|
fn sdk_tuple_gt(a : Array[Int32], b : Array[Int32]) -> Bool {
  for i in 0..<4 {
    if a[i] != b[i] {
      return a[i] > b[i]
    }
  }
  false
}

///|
/// Select the highest valid 4-part Windows SDK directory name from entries.
pub fn pick_latest_win_sdk(entries : Array[String]) -> String? {
  let mut best_name : String? = None
  let mut best_tuple : Array[Int32] = [0, 0, 0, 0]
  for entry in entries {
    let trimmed = entry.trim().to_owned()
    if parse_sdk_tuple(trimmed) is Some(tup) {
      if best_name is None || sdk_tuple_gt(tup, best_tuple) {
        best_name = Some(trimmed)
        best_tuple = tup
      }
    }
  }
  best_name
}

///|
/// Auto-detect the latest installed Windows 10/11 SDK version on disk.
pub async fn detect_installed_win_sdk() -> String? {
  let roots : Array[String] = [
    "C:/Program Files (x86)/Windows Kits/10/Include", "C:/Program Files/Windows Kits/10/Include",
  ]
  for root in roots {
    if @fs.exists(root) {
      let entries = @fs.readdir(root)
      if pick_latest_win_sdk(entries) is Some(ver) {
        return Some(ver)
      }
    }
  }
  None
}

///|
/// Pure transform for `build/toolchain/win/setup_toolchain.py`:
/// Chromium V8 15.3+ hardcodes `SDK_VERSION = '10.0.28000.0'` which is often
/// absent on GitHub Actions runners (e.g. `10.0.26100.0` or `10.0.22621.0`).
/// Replaces any `SDK_VERSION = '...'` assignment with `target_sdk` idempotently.
pub fn patch_win_sdk_version_content(
  content : String,
  target_sdk : String,
) -> (String, PatchStatus, String) {
  let desired_line = "SDK_VERSION = '\{target_sdk}'"
  let lines : Array[String] = []
  let mut found = false
  let mut changed = false
  let mut previous = ""
  for raw_line in content.split("\n") {
    let line_str = raw_line.to_owned()
    let has_cr = line_str.has_suffix("\r")
    let clean = if has_cr {
      line_str[:line_str.length() - 1].to_owned()
    } else {
      line_str
    }
    if clean.has_prefix("SDK_VERSION = '") && clean.has_suffix("'") {
      found = true
      if clean == desired_line {
        lines.push(line_str)
      } else {
        previous = clean
        changed = true
        let replacement = if has_cr {
          desired_line + "\r"
        } else {
          desired_line
        }
        lines.push(replacement)
      }
    } else {
      lines.push(line_str)
    }
  }
  if !found {
    (content, NotApplicable, "No SDK_VERSION assignment found")
  } else if !changed {
    (content, AlreadyApplied, "Already pinned to \{target_sdk}")
  } else {
    (lines.join("\n"), Applied, "Replaced \{previous} -> \{desired_line}")
  }
}

///|
/// Map a Windows SDK version (e.g. `"10.0.26100.0"`) to the highest `NTDDI_*`
/// constant defined in that SDK's `sdkddkver.h`.
pub fn ntddi_for_win_sdk(sdk : String) -> String {
  match parse_sdk_tuple(sdk.trim().to_owned()) {
    Some(parts) => {
      let build = parts[2]
      if build >= 28000 {
        "NTDDI_WIN11_BR"
      } else if build >= 26100 {
        "NTDDI_WIN11_GE"
      } else if build >= 22621 {
        "NTDDI_WIN11_NI"
      } else if build >= 22000 {
        "NTDDI_WIN11_CO"
      } else {
        "NTDDI_WIN10_FE"
      }
    }
    None => "NTDDI_WIN11_GE"
  }
}

///|
/// Pure transform for `build/config/win/BUILD.gn`:
/// Chromium V8 15.9 sets `"NTDDI_VERSION=NTDDI_WIN11_BR"` (SDK 10.0.28000.0).
/// On runners with SDK 10.0.26100.0, `NTDDI_WIN11_BR` is undefined, evaluating
/// to `0` and breaking `minwinbase.h` / `fileapi.h` (`FILE_INFO_BY_HANDLE_CLASS`).
pub fn patch_win_ntddi_version_content(
  content : String,
  target_ntddi : String,
) -> (String, PatchStatus, String) {
  let desired = "\"NTDDI_VERSION=\{target_ntddi}\""
  let lines : Array[String] = []
  let mut found = false
  let mut changed = false
  let mut previous = ""
  for raw_line in content.split("\n") {
    let line_str = raw_line.to_owned()
    let has_cr = line_str.has_suffix("\r")
    let clean = if has_cr {
      line_str[:line_str.length() - 1].to_owned()
    } else {
      line_str
    }
    match clean.find("\"NTDDI_VERSION=") {
      Some(start) => {
        let rest = clean[start + 1:]
        match rest.find("\"") {
          Some(end_rel) => {
            found = true
            let token_end = start + 1 + end_rel + 1
            let existing = clean[start:token_end].to_owned()
            if existing == desired {
              lines.push(line_str)
            } else {
              previous = existing
              changed = true
              let updated = clean[:start].to_owned() +
                desired +
                clean[token_end:].to_owned()
              lines.push(if has_cr { updated + "\r" } else { updated })
            }
          }
          None => lines.push(line_str)
        }
      }
      None => lines.push(line_str)
    }
  }
  if !found {
    (content, NotApplicable, "No NTDDI_VERSION define found")
  } else if !changed {
    (content, AlreadyApplied, "Already aligned to \{desired}")
  } else {
    (lines.join("\n"), Applied, "Replaced \{previous} -> \{desired}")
  }
}

///|
/// Pure transform for `build/config/compiler/BUILD.gn`:
/// Chromium V8 15.9 passes `-Wa,--crel,--allow-experimental-crel` on Linux
/// when `use_lld` is true, emitting experimental ELF CREL sections that system
/// GNU `ld` (binutils 2.42 on Ubuntu 24.04) rejects with
/// `unknown architecture of input file ... is incompatible with i386:x86-64 output`.
/// Commenting out the CREL flag keeps standard ELF RELA object files inside
/// `libv8_monolith.a` while preserving Chromium's internal lld build.
pub fn patch_linux_no_crel_content(
  content : String,
) -> (String, PatchStatus, String) {
  let marker = "# [v8-builder] disabled CREL for GNU ld compatibility: "
  let lines : Array[String] = []
  let mut found = false
  let mut changed = false
  for raw_line in content.split("\n") {
    let line_str = raw_line.to_owned()
    let has_cr = line_str.has_suffix("\r")
    let clean = if has_cr {
      line_str[:line_str.length() - 1].to_owned()
    } else {
      line_str
    }
    let trimmed = clean.trim().to_owned()
    if trimmed.contains("--allow-experimental-crel") ||
      trimmed.contains("-Wa,--crel") {
      found = true
      if trimmed.has_prefix("#") {
        lines.push(line_str)
      } else {
        changed = true
        let updated = marker + trimmed
        lines.push(if has_cr { updated + "\r" } else { updated })
      }
    } else {
      lines.push(line_str)
    }
  }
  if !found {
    (content, NotApplicable, "No CREL assembler flag found")
  } else if !changed {
    (content, AlreadyApplied, "CREL flag already disabled")
  } else {
    (
      lines.join("\n"),
      Applied,
      "Commented out -Wa,--crel,--allow-experimental-crel for standard ELF RELA output",
    )
  }
}

///|
/// Apply all idempotent cross-platform patches to a V8 checkout at `v8_dir`.
pub async fn apply_v8_patches(
  v8_dir : String,
  config : BuildConfig,
) -> Array[PatchOutcome] {
  let outcomes : Array[PatchOutcome] = []

  // Patch 1 & 2: Windows SDK version & NTDDI_VERSION alignment
  let win_toolchain_rel = "build/toolchain/win/setup_toolchain.py"
  let win_build_gn_rel = "build/config/win/BUILD.gn"
  if config.target.is_windows {
    let resolved_sdk = match config.win_sdk_version {
      Some(v) if v.length() > 0 => Some(v)
      _ => detect_installed_win_sdk()
    }
    match resolved_sdk {
      None => {
        outcomes.push({
          name: "win-sdk-version",
          file: win_toolchain_rel,
          status: NotApplicable,
          detail: "No local Windows Kits/10/Include SDK detected; keeping upstream default",
        })
        outcomes.push({
          name: "win-ntddi-version",
          file: win_build_gn_rel,
          status: NotApplicable,
          detail: "No local Windows Kits/10/Include SDK detected; keeping upstream default",
        })
      }
      Some(sdk) => {
        let full_path = join_path(v8_dir, win_toolchain_rel)
        if !@fs.exists(full_path) {
          outcomes.push({
            name: "win-sdk-version",
            file: win_toolchain_rel,
            status: MissingTarget,
            detail: "File not found at \{full_path}",
          })
        } else {
          let before = @fs.read_text(full_path)
          let (after, status, detail) = patch_win_sdk_version_content(
            before, sdk,
          )
          if status == Applied && !config.dry_run {
            @fs.write_text(full_path, after)
          }
          outcomes.push({
            name: "win-sdk-version",
            file: win_toolchain_rel,
            status,
            detail,
          })
        }

        let gn_path = join_path(v8_dir, win_build_gn_rel)
        let target_ntddi = ntddi_for_win_sdk(sdk)
        if !@fs.exists(gn_path) {
          outcomes.push({
            name: "win-ntddi-version",
            file: win_build_gn_rel,
            status: MissingTarget,
            detail: "File not found at \{gn_path}",
          })
        } else {
          let before = @fs.read_text(gn_path)
          let (after, status, detail) = patch_win_ntddi_version_content(
            before, target_ntddi,
          )
          if status == Applied && !config.dry_run {
            @fs.write_text(gn_path, after)
          }
          outcomes.push({
            name: "win-ntddi-version",
            file: win_build_gn_rel,
            status,
            detail,
          })
        }
      }
    }
  } else {
    outcomes.push({
      name: "win-sdk-version",
      file: win_toolchain_rel,
      status: NotApplicable,
      detail: "Skipped on non-Windows target \{config.target.id}",
    })
    outcomes.push({
      name: "win-ntddi-version",
      file: win_build_gn_rel,
      status: NotApplicable,
      detail: "Skipped on non-Windows target \{config.target.id}",
    })
  }

  // Patch 3: Disable experimental ELF CREL on Linux so GNU ld can link libv8_monolith.a
  let compiler_gn_rel = "build/config/compiler/BUILD.gn"
  if config.target.gn_os == "linux" {
    let compiler_gn_path = join_path(v8_dir, compiler_gn_rel)
    if !@fs.exists(compiler_gn_path) {
      outcomes.push({
        name: "linux-no-crel",
        file: compiler_gn_rel,
        status: MissingTarget,
        detail: "File not found at \{compiler_gn_path}",
      })
    } else {
      let before = @fs.read_text(compiler_gn_path)
      let (after, status, detail) = patch_linux_no_crel_content(before)
      if status == Applied && !config.dry_run {
        @fs.write_text(compiler_gn_path, after)
      }
      outcomes.push({
        name: "linux-no-crel",
        file: compiler_gn_rel,
        status,
        detail,
      })
    }
  } else {
    outcomes.push({
      name: "linux-no-crel",
      file: compiler_gn_rel,
      status: NotApplicable,
      detail: "Skipped on non-Linux target \{config.target.id}",
    })
  }

  outcomes
}
