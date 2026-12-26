///|
test "v8_version returns pinned V8 semver string" {
  let ver = @v8.v8_version()
  inspect(ver, content="15.9.128.73")
}

///|
test "init_v8 is idempotent" {
  @v8.init_v8()
  @v8.init_v8()
  let ver = @v8.v8_version()
  assert_true(ver.length() > 0)
}
