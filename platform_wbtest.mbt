///|
extern "c" fn mbt_v8_abi_probe() -> Int32 = "mbt_v8_abi_probe"

///|
test "phase 0 abi probe succeeds without macro mismatch" {
  assert_eq(mbt_v8_abi_probe(), 0)
}
