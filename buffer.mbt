///|
/// A zero-copy binary buffer backed by `std::shared_ptr<v8::BackingStore>` and
/// an atomic strong reference to its owning `MbtIsolateCore`.
///
/// Sharing a `V8Buffer` with JavaScript via `attach_global` or acquiring one
/// from JS via `V8Value::to_buffer` performs zero copies of the underlying
/// memory while respecting MoonBit `Bytes` immutability and dual-GC safety.
struct V8Buffer {
  raw : RawBuffer
}

///|
/// Allocate a zero-initialized `v8::BackingStore` of `byte_length` bytes owned
/// jointly by MoonBit and `self`'s `ArrayBuffer::Allocator`.
pub fn Isolate::new_buffer(
  self : Isolate,
  byte_length : Int32,
) -> V8Buffer raise V8Error {
  let out_buf = Ref(mbt_v8_buffer_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_new(self.raw, byte_length, out_buf, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_buf.val, }
}

///|
/// Create a `V8Buffer` initialized with a single memcpy from immutable `Bytes`.
pub fn Isolate::buffer_from_bytes(
  self : Isolate,
  data : Bytes,
) -> V8Buffer raise V8Error {
  let out_buf = Ref(mbt_v8_buffer_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_from_bytes(self.raw, data, out_buf, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_buf.val, }
}

///|
/// Expose this `V8Buffer` as `globalThis[name]` (`Uint8Array`) inside `ctx`
/// with zero memory copies (shared `v8::BackingStore`).
pub fn V8Buffer::attach_global(
  self : V8Buffer,
  ctx : Context,
  name : String,
) -> Unit raise V8Error {
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_attach_global(
    ctx.raw,
    self.raw,
    @utf8.encode(name),
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Wrap this `V8Buffer` as a JS `Uint8Array` `V8Value` inside `ctx` with zero
/// memory copies (shared `v8::BackingStore`).
pub fn V8Buffer::to_value(
  self : V8Buffer,
  ctx : Context,
) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_to_value(ctx.raw, self.raw, out_val, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Return the current byte length of this buffer (`0` if disposed).
pub fn V8Buffer::length(self : V8Buffer) -> Int32 {
  mbt_v8_buffer_byte_length(self.raw)
}

///|
/// Copy a slice `[offset, offset + length)` out of the backing store into
/// immutable MoonBit `Bytes`. If `length` is omitted, reads through the end.
pub fn V8Buffer::read_bytes(
  self : V8Buffer,
  offset~ : Int32 = 0,
  length? : Int32,
) -> Bytes raise V8Error {
  // Pass -1 when offset < 0 without early-raising in MoonBit so C++ checks
  // `released` (`IsolateDisposed`) before `offset < 0` (`InvalidArgument`),
  // while avoiding signed integer overflow in `self.length() - offset`.
  let read_len = match length {
    Some(n) => n
    None => if offset < 0 { -1 } else { self.length() - offset }
  }
  let out_bytes = Ref(b"")
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_read_bytes(
    self.raw,
    offset,
    read_len,
    out_bytes,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_bytes.val
}

///|
/// Write `data` into the backing store starting at `offset`.
pub fn V8Buffer::write_bytes(
  self : V8Buffer,
  data : Bytes,
  offset~ : Int32 = 0,
) -> Unit raise V8Error {
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_write_bytes(self.raw, offset, data, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Read a single byte at `index` directly from the backing store (zero allocation).
pub fn V8Buffer::get(self : V8Buffer, index : Int32) -> Byte raise V8Error {
  let out_byte = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_get_byte(self.raw, index, out_byte, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_byte.val.to_byte()
}

///|
/// Write a single byte at `index` directly into the backing store (zero allocation).
pub fn V8Buffer::set(
  self : V8Buffer,
  index : Int32,
  value : Byte,
) -> Unit raise V8Error {
  let out_err = Ref(b"")
  let status = mbt_v8_buffer_set_byte(self.raw, index, value.to_int(), out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
/// Deterministically release this `V8Buffer`'s `std::shared_ptr<v8::BackingStore>`
/// and decrement its owning `Isolate`'s reference count (idempotent).
pub fn V8Buffer::dispose(self : V8Buffer) -> Unit {
  mbt_v8_buffer_dispose(self.raw)
}
