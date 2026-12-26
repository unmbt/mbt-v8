///|
test "test262 CLI: parses options, --flag=value, paths, and rejects unknown flags" {
  match parse_test262_cli(["--help"]) {
    ShowHelp(text) => {
      assert_true(text.contains("mbt-v8-test262"))
      assert_true(text.contains("--test262 <dir>"))
    }
    _ => fail("expected ShowHelp")
  }

  match
    parse_test262_cli([
      "--mode=both", "--limit", "50", "--timeout=1200", "-v", "built-ins/JSON", "built-ins/Set",
    ]) {
    Run(mode~, limit~, timeout_ms~, max_failures~, verbose~, targets~, ..) => {
      assert_eq(mode, Both)
      assert_eq(limit, 50)
      assert_eq(timeout_ms, 1200)
      assert_eq(max_failures, 20)
      assert_eq(verbose, true)
      assert_eq(targets, ["built-ins/JSON", "built-ins/Set"])
    }
    _ => fail("expected Run")
  }

  // Unknown option must return CliError (previously silently treated as target path!)
  match parse_test262_cli(["--unknown-flag"]) {
    CliError(msg) => assert_true(msg.contains("Unknown option"))
    _ => fail("expected CliError for unknown flag")
  }

  // Invalid integer value returns CliError
  match parse_test262_cli(["--limit", "notanumber"]) {
    CliError(msg) => assert_true(msg.contains("invalid --limit"))
    _ => fail("expected CliError for bad --limit")
  }

  // Repeated options must preserve last-wins values (never revert to 0/defaults)
  match
    parse_test262_cli([
      "--limit", "100", "--limit", "10", "--mode", "strict", "--mode", "both", "--timeout",
      "9000", "--timeout", "1500", "--max-failures", "50", "--max-failures", "5",
      "-v", "-v",
    ]) {
    Run(mode~, limit~, timeout_ms~, max_failures~, verbose~, ..) => {
      assert_eq(mode, Both)
      assert_eq(limit, 10)
      assert_eq(timeout_ms, 1500)
      assert_eq(max_failures, 5)
      assert_eq(verbose, true)
    }
    _ => fail("expected Run for repeated options")
  }

  // Targets after `--` separator must be preserved
  match parse_test262_cli(["--", "built-ins/JSON"]) {
    Run(targets~, ..) => assert_eq(targets, ["built-ins/JSON"])
    _ => fail("expected Run with target after --")
  }

  // Invalid mode & max-failures return CliError
  match parse_test262_cli(["--mode", "invalid"]) {
    CliError(msg) => assert_true(msg.contains("unknown mode"))
    _ => fail("expected CliError for bad --mode")
  }
  match parse_test262_cli(["--max-failures", "xyz"]) {
    CliError(msg) => assert_true(msg.contains("invalid --max-failures"))
    _ => fail("expected CliError for bad --max-failures")
  }
}
