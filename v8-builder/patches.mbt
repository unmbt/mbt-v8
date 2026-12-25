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
/// Apply all idempotent cross-platform patches to a V8 checkout at `v8_dir`.
pub async fn apply_v8_patches(
  v8_dir : String,
  config : BuildConfig,
) -> Array[PatchOutcome] {
  let outcomes : Array[PatchOutcome] = []

  // Patch 1: Windows SDK version alignment in build/toolchain/win/setup_toolchain.py
  let win_toolchain_rel = "build/toolchain/win/setup_toolchain.py"
  if config.target.is_windows {
    let resolved_sdk = match config.win_sdk_version {
      Some(v) if v.length() > 0 => Some(v)
      _ => detect_installed_win_sdk()
    }
    match resolved_sdk {
      None =>
        outcomes.push({
          name: "win-sdk-version",
          file: win_toolchain_rel,
          status: NotApplicable,
          detail: "No local Windows Kits/10/Include SDK detected; keeping upstream default",
        })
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
      }
    }
  } else {
    outcomes.push({
      name: "win-sdk-version",
      file: win_toolchain_rel,
      status: NotApplicable,
      detail: "Skipped on non-Windows target \{config.target.id}",
    })
  }

  outcomes
}
