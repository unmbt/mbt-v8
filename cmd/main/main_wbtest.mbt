///|
test "mbt-v8 CLI: help, version, -e 123 string preservation, --flag=value, and errors" {
  match parse_cli([], "15.9.128.73") {
    ShowHelp(text) => {
      assert_true(text.contains("mbt-v8"))
      assert_true(text.contains("--eval <code>"))
    }
    _ => fail("expected ShowHelp")
  }

  match parse_cli(["-V"], "15.9.128.73") {
    ShowVersion(text) => assert_eq(text, "mbt-v8 (V8 15.9.128.73)")
    _ => fail("expected ShowVersion for -V")
  }

  match parse_cli(["--version"], "15.9.128.73") {
    ShowVersion(text) => assert_eq(text, "mbt-v8 (V8 15.9.128.73)")
    _ => fail("expected ShowVersion for --version")
  }

  // `-e 123` MUST stay a String "123", not coerced to number
  match
    parse_cli(
      [
        "--ts", "--timeout=250", "--max-heap", "64", "--max-stack=256", "-e", "123",
      ],
      "15.9.128.73",
    ) {
    Run(
      eval_code~,
      file_path~,
      ts_mode~,
      esm_mode~,
      async_mode~,
      timeout_ms~,
      max_heap_mb~,
      max_stack_kb~,
    ) => {
      assert_eq(eval_code, Some("123"))
      assert_eq(file_path, None)
      assert_eq(ts_mode, true)
      assert_eq(esm_mode, false)
      assert_eq(async_mode, false)
      assert_eq(timeout_ms, Some(250))
      assert_eq(max_heap_mb, Some(64))
      assert_eq(max_stack_kb, Some(256))
    }
    _ => fail("expected Run for -e 123")
  }

  match parse_cli(["--esm", "--async", "app.mts"], "15.9.128.73") {
    Run(eval_code~, file_path~, esm_mode~, async_mode~, ..) => {
      assert_eq(eval_code, None)
      assert_eq(file_path, Some("app.mts"))
      assert_eq(esm_mode, true)
      assert_eq(async_mode, true)
    }
    _ => fail("expected Run for app.mts")
  }

  match parse_cli(["--bogus"], "15.9.128.73") {
    CliError(msg) => assert_true(msg.contains("bogus"))
    _ => fail("expected CliError for --bogus")
  }

  match parse_cli(["--timeout", "xyz", "-e", "1"], "15.9.128.73") {
    CliError(msg) => assert_true(msg.contains("invalid --timeout"))
    _ => fail("expected CliError for invalid --timeout")
  }

  // Inline JS starting with `-` must be parsed as eval code, not a flag
  match parse_cli(["-e", "-1 + 2"], "15.9.128.73") {
    Run(eval_code~, ..) => assert_eq(eval_code, Some("-1 + 2"))
    _ => fail("expected Run for -e '-1 + 2'")
  }

  // Repeated options must use last-wins semantics (never silently dropped to None!)
  match
    parse_cli(
      [
        "--timeout", "5000", "--timeout", "100", "--max-heap", "64", "--max-heap",
        "32", "--max-stack", "256", "--max-stack", "128", "--ts", "--ts", "-e", "1",
        "-e", "2",
      ],
      "15.9.128.73",
    ) {
    Run(eval_code~, ts_mode~, timeout_ms~, max_heap_mb~, max_stack_kb~, ..) => {
      assert_eq(eval_code, Some("2"))
      assert_eq(ts_mode, true)
      assert_eq(timeout_ms, Some(100))
      assert_eq(max_heap_mb, Some(32))
      assert_eq(max_stack_kb, Some(128))
    }
    _ => fail("expected Run for repeated options")
  }

  // Missing option value & invalid numeric options return CliError
  match parse_cli(["-e"], "15.9.128.73") {
    CliError(_) => ()
    _ => fail("expected CliError for missing -e value")
  }
  match parse_cli(["--max-heap", "bad", "-e", "1"], "15.9.128.73") {
    CliError(msg) => assert_true(msg.contains("invalid --max-heap"))
    _ => fail("expected CliError for invalid --max-heap")
  }
  match parse_cli(["--max-stack", "bad", "-e", "1"], "15.9.128.73") {
    CliError(msg) => assert_true(msg.contains("invalid --max-stack"))
    _ => fail("expected CliError for invalid --max-stack")
  }
}
