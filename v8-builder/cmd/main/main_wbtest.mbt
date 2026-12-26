///|
test "v8-builder CLI: help, subcommands, --version tag, --win-sdk, and --flag=value" {
  match parse_builder_cli([]) {
    ShowHelp(text) => {
      assert_true(text.contains("v8-builder"))
      assert_true(text.contains("print-args"))
      assert_true(text.contains("--version <ver>"))
    }
    _ => fail("expected ShowHelp for empty argv")
  }

  match parse_builder_cli(["--help"]) {
    ShowHelp(text) => assert_true(text.contains("compile"))
    _ => fail("expected ShowHelp for --help")
  }

  match
    parse_builder_cli([
      "all", "--version=15.9.128.73", "--target", "win32-x64", "--win-sdk=10.0.26100.0",
      "--jobs=8", "--dry-run", "--work-dir", "/tmp/v8",
    ]) {
    Run(
      cmd~,
      version~,
      target_override~,
      work_dir~,
      win_sdk_version~,
      jobs~,
      dry_run~,
      ..
    ) => {
      assert_eq(cmd, "all")
      assert_eq(version, "15.9.128.73")
      assert_eq(target_override, Some("win32-x64"))
      assert_eq(work_dir, "/tmp/v8")
      assert_eq(win_sdk_version, Some("10.0.26100.0"))
      assert_eq(jobs, Some(8))
      assert_eq(dry_run, true)
    }
    _ => fail("expected Run")
  }

  // Unknown option rejected cleanly
  try parse_builder_cli(["print-args", "--nonexistent"]) catch {
    _ => ()
  } noraise {
    _ => fail("expected unknown option to fail")
  }

  // Invalid --jobs rejected cleanly
  try parse_builder_cli(["compile", "--jobs", "abc"]) catch {
    _ => ()
  } noraise {
    _ => fail("expected invalid --jobs to fail")
  }

  // `help` subcommand shows help
  match parse_builder_cli(["help"]) {
    ShowHelp(text) => assert_true(text.contains("v8-builder"))
    _ => fail("expected ShowHelp for help")
  }

  // Repeated options use last-wins semantics
  match
    parse_builder_cli([
      "all", "--version", "15.9.128.73", "--version", "15.9.129.0", "--jobs", "4",
      "--jobs", "16", "--dry-run", "--dry-run",
    ]) {
    Run(cmd~, version~, jobs~, dry_run~, ..) => {
      assert_eq(cmd, "all")
      assert_eq(version, "15.9.129.0")
      assert_eq(jobs, Some(16))
      assert_eq(dry_run, true)
    }
    _ => fail("expected Run for repeated options")
  }

  // Unknown flag without subcommand reports the offending argument (not blank)
  try parse_builder_cli(["--nonexistent"]) catch {
    err => assert_true("\{err}".contains("--nonexistent"))
  } noraise {
    _ => fail("expected unknown flag without subcommand to fail")
  }
}
