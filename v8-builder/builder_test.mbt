///|
test "default version and target metadata" {
  assert_eq(@v8_builder.default_v8_version, "15.9.128.73")
  let linux = @v8_builder.resolve_target("linux-x64").unwrap()
  assert_eq(linux.gn_os, "linux")
  assert_eq(linux.gn_cpu, "x64")
  assert_eq(linux.lib_name, "libv8_monolith.a")
  assert_eq(linux.archive_ext, "tar.gz")
  assert_eq(linux.is_windows, false)

  let mac = @v8_builder.resolve_target("darwin-arm64").unwrap()
  assert_eq(mac.gn_os, "mac")
  assert_eq(mac.gn_cpu, "arm64")

  let win = @v8_builder.resolve_target("win32-x64").unwrap()
  assert_eq(win.gn_os, "win")
  assert_eq(win.lib_name, "v8_monolith.lib")
  assert_eq(win.archive_ext, "zip")
  assert_eq(win.is_windows, true)

  assert_true(@v8_builder.resolve_target("unknown-os") is None)

  let cfg = @v8_builder.BuildConfig::new(win)
  assert_eq(cfg.archive_name(), "v8-15.9.128.73-win32-x64.zip")
  assert_eq(cfg.stage_dir_name(), "v8-15.9.128.73-win32-x64")
}

///|
test "render_gn_args enables modern APIs and system STL ABI across all 3 OSes" {
  let targets = ["linux-x64", "darwin-arm64", "win32-x64"]
  for id in targets {
    let t = @v8_builder.resolve_target(id).unwrap()
    let gn = @v8_builder.render_gn_args(t)
    assert_true(gn.contains("v8_monolithic = true"))
    assert_true(gn.contains("v8_use_external_startup_data = false"))
    assert_true(gn.contains("use_custom_libcxx = false"))
    assert_true(gn.contains("v8_enable_i18n_support = true"))
    assert_true(gn.contains("icu_use_data_file = false"))
    assert_true(gn.contains("enable_rust = true"))
    assert_true(gn.contains("v8_enable_temporal_support = true"))
    assert_true(gn.contains("v8_enable_webassembly = true"))
    assert_true(gn.contains("v8_enable_pointer_compression = true"))
    assert_true(gn.contains("v8_enable_sandbox = false"))
    assert_true(gn.contains("v8_enable_partition_alloc = false"))
  }

  let mac_gn = @v8_builder.render_gn_args(
    @v8_builder.resolve_target("darwin-arm64").unwrap(),
  )
  assert_true(mac_gn.contains("is_cfi = false"))
  assert_true(mac_gn.contains("is_asan = false"))

  let win_gn = @v8_builder.render_gn_args(
    @v8_builder.resolve_target("win32-x64").unwrap(),
  )
  assert_true(win_gn.contains("chrome_pgo_phase = 0"))
}

///|
test "verify_gn_args_list catches silent ABI or feature drift" {
  let ok_list =
    #|use_custom_libcxx
    #|    Current value = false
    #|v8_monolithic
    #|    Current value = true
    #|v8_use_external_startup_data
    #|    Current value = false
    #|v8_enable_i18n_support
    #|    Current value = true
    #|icu_use_data_file
    #|    Current value = false
    #|enable_rust
    #|    Current value = true
    #|v8_enable_temporal_support
    #|    Current value = true
    #|v8_enable_pointer_compression
    #|    Current value = true
    #|v8_enable_sandbox
    #|    Current value = false
  assert_eq(@v8_builder.verify_gn_args_list(ok_list).length(), 0)

  let bad_list =
    #|use_custom_libcxx
    #|    Current value (from the default) = true
    #|v8_enable_temporal_support
    #|    Current value = false
  let errs = @v8_builder.verify_gn_args_list(bad_list)
  assert_eq(errs.length(), 2)
  assert_true(errs[0].contains("use_custom_libcxx"))
  assert_true(errs[1].contains("v8_enable_temporal_support"))
}

///|
test "render_build_meta produces valid fetch_v8-compatible JSON" {
  let target = @v8_builder.resolve_target("linux-x64").unwrap()
  let cfg = @v8_builder.BuildConfig::new(target)
  let flags = @v8_builder.default_resolved_flags()
  let meta = @v8_builder.render_build_meta(cfg, flags, "deadbeef")
  assert_true(meta.contains("\"version\": \"15.9.128.73\""))
  assert_true(meta.contains("\"target\": \"linux-x64\""))
  assert_true(meta.contains("\"use_custom_libcxx\": false"))
  assert_true(meta.contains("\"v8_enable_i18n_support\": true"))
  assert_true(meta.contains("\"icu_use_data_file\": false"))
  assert_true(meta.contains("\"v8_enable_temporal_support\": true"))
  assert_true(meta.contains("\"V8_COMPRESS_POINTERS\""))
  assert_true(meta.contains("\"V8_COMPRESS_POINTERS_IN_SHARED_CAGE\""))
  assert_true(meta.contains("\"V8_31BIT_SMIS_ON_64BIT_ARCH\""))
  assert_false(meta.contains("\"V8_ENABLE_SANDBOX\""))
}

///|
test "pick_latest_win_sdk and patch_win_sdk_version_content are idempotent" {
  let latest = @v8_builder.pick_latest_win_sdk([
    "10.0.19041.0", "10.0.26100.0", "10.0.22621.0", "README.txt",
  ])
  assert_eq(latest, Some("10.0.26100.0"))

  let sample =
    #|import os
    #|SCRIPT_DIR = os.path.dirname(__file__)
    #|SDK_VERSION = '10.0.28000.0'
    #|MSVC_DIR = None
  let (patched, status1, _) = @v8_builder.patch_win_sdk_version_content(
    sample, "10.0.26100.0",
  )
  assert_eq(status1, @v8_builder.Applied)
  assert_true(patched.contains("SDK_VERSION = '10.0.26100.0'"))
  assert_false(patched.contains("10.0.28000.0"))

  // Second run must be idempotent
  let (patched2, status2, _) = @v8_builder.patch_win_sdk_version_content(
    patched, "10.0.26100.0",
  )
  assert_eq(status2, @v8_builder.AlreadyApplied)
  assert_eq(patched2, patched)
}

///|
test "sha256_hex matches NIST vectors" {
  assert_eq(
    @v8_builder.sha256_hex(b""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  assert_eq(
    @v8_builder.sha256_hex(b"abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
}

///|
test "render_smoke_cpp probes Intl, Temporal, and WebAssembly" {
  let cpp = @v8_builder.render_smoke_cpp()
  assert_true(cpp.contains("v8::V8::InitializeICU()"))
  assert_true(cpp.contains("Intl.DateTimeFormat"))
  assert_true(cpp.contains("Temporal.PlainDate.from"))
  assert_true(cpp.contains("WebAssembly"))
}

///|
test "ntddi_for_win_sdk and patch_win_ntddi_version_content are idempotent" {
  assert_eq(@v8_builder.ntddi_for_win_sdk("10.0.28000.0"), "NTDDI_WIN11_BR")
  assert_eq(@v8_builder.ntddi_for_win_sdk("10.0.26100.0"), "NTDDI_WIN11_GE")
  assert_eq(@v8_builder.ntddi_for_win_sdk("10.0.22621.0"), "NTDDI_WIN11_NI")

  let sample =
    #|config("winver") {
    #|  defines = [
    #|    "NTDDI_VERSION=NTDDI_WIN11_BR",
    #|    "_WIN32_WINNT=0x0A00",
    #|  ]
    #|}
  let (patched, st1, _) = @v8_builder.patch_win_ntddi_version_content(
    sample, "NTDDI_WIN11_GE",
  )
  assert_eq(st1, @v8_builder.Applied)
  assert_true(patched.contains("\"NTDDI_VERSION=NTDDI_WIN11_GE\","))
  assert_false(patched.contains("NTDDI_WIN11_BR"))

  let (patched2, st2, _) = @v8_builder.patch_win_ntddi_version_content(
    patched, "NTDDI_WIN11_GE",
  )
  assert_eq(st2, @v8_builder.AlreadyApplied)
  assert_eq(patched2, patched)
}

///|
test "patch_linux_no_crel_content disables CREL idempotently" {
  let sample =
    #|if (is_linux && use_lld && current_cpu != "arm") {
    #|  cflags += [ "-Wa,--crel,--allow-experimental-crel" ]
    #|}
  let (patched, st1, _) = @v8_builder.patch_linux_no_crel_content(sample)
  assert_eq(st1, @v8_builder.Applied)
  assert_true(patched.contains("# [v8-builder] disabled CREL"))

  let (patched2, st2, _) = @v8_builder.patch_linux_no_crel_content(patched)
  assert_eq(st2, @v8_builder.AlreadyApplied)
  assert_eq(patched2, patched)
}

///|
test "rlib filtering excludes host tools, test crates, and rmeta files" {
  assert_true(
    @v8_builder.is_host_rust_dir("win_clang_x64_for_rust_host_build_tools"),
  )
  assert_true(@v8_builder.is_host_rust_dir("prebuilt_rustc_sysroot"))
  assert_false(@v8_builder.is_host_rust_dir("local_rustc_sysroot"))
  assert_false(@v8_builder.is_host_rust_dir("third_party"))

  assert_true(@v8_builder.is_target_rlib_filename("libtemporal_capi_lib.rlib"))
  assert_true(@v8_builder.is_target_rlib_filename("libcore_core.rlib"))
  assert_false(@v8_builder.is_target_rlib_filename("libtest.rlib"))
  assert_false(@v8_builder.is_target_rlib_filename("libproc_macro.rlib"))
  assert_false(@v8_builder.is_target_rlib_filename("libgetopts.rlib"))
  assert_false(@v8_builder.is_target_rlib_filename("libtemporal_capi.rmeta"))

  assert_true(@v8_builder.is_object_member("temporal_capi.rcgu.o"))
  assert_true(@v8_builder.is_object_member("foo.obj"))
  assert_false(@v8_builder.is_object_member("lib.rmeta"))
}

///|
test "render_win_rust_compat_cpp provides ProcessPrng and f16 builtins" {
  let cpp = @v8_builder.render_win_rust_compat_cpp()
  assert_true(cpp.contains("__imp_ProcessPrng"))
  assert_true(cpp.contains("BCryptGenRandom"))
  assert_true(cpp.contains("__extendhfsf2"))
  assert_true(cpp.contains("__truncsfhf2"))
}

///|
test "render_gclient_spec targets upstream v8.git" {
  let spec = @v8_builder.render_gclient_spec()
  assert_true(spec.contains("\"name\": \"v8\""))
  assert_true(spec.contains("https://chromium.googlesource.com/v8/v8.git"))
  assert_true(spec.contains("\"managed\": False"))
}
