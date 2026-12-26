///|
let sha256_k : FixedArray[UInt32] = [
  0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U,
  0xab1c5ed5U, 0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU,
  0x9bdc06a7U, 0xc19bf174U, 0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU,
  0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU, 0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
  0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U, 0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU,
  0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U, 0xa2bfe8a1U, 0xa81a664bU,
  0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U, 0x19a4c116U,
  0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
  0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U,
  0xc67178f2U,
]

///|
fn rotr(x : UInt32, n : Int32) -> UInt32 {
  (x >> n) | (x << (32 - n))
}

///|
fn sha256_compress_block(
  state : FixedArray[UInt32],
  w : FixedArray[UInt32],
  get_byte : (Int32) -> Byte,
  base : Int32,
) -> Unit {
  for i in 0..<16 {
    let idx = base + i * 4
    w[i] = (get_byte(idx).to_uint() << 24) |
      (get_byte(idx + 1).to_uint() << 16) |
      (get_byte(idx + 2).to_uint() << 8) |
      get_byte(idx + 3).to_uint()
  }
  for i in 16..<64 {
    let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
    let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
    w[i] = w[i - 16] + s0 + w[i - 7] + s1
  }
  let mut a = state[0]
  let mut b = state[1]
  let mut c = state[2]
  let mut d = state[3]
  let mut e = state[4]
  let mut f = state[5]
  let mut g = state[6]
  let mut h = state[7]
  for i in 0..<64 {
    let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
    let ch = (e & f) ^ (e.lnot() & g)
    let temp1 = h + s1 + ch + sha256_k[i] + w[i]
    let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
    let maj = (a & b) ^ (a & c) ^ (b & c)
    let temp2 = s0 + maj
    h = g
    g = f
    f = e
    e = d + temp1
    d = c
    c = b
    b = a
    a = temp1 + temp2
  }
  state[0] = state[0] + a
  state[1] = state[1] + b
  state[2] = state[2] + c
  state[3] = state[3] + d
  state[4] = state[4] + e
  state[5] = state[5] + f
  state[6] = state[6] + g
  state[7] = state[7] + h
}

///|
/// Compute lowercase hex SHA-256 digest of a `Bytes` buffer.
pub fn sha256_hex(data : Bytes) -> String {
  let state : FixedArray[UInt32] = [
    0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU, 0x510e527fU, 0x9b05688cU,
    0x1f83d9abU, 0x5be0cd19U,
  ]
  let w = FixedArray::make(64, 0U)
  let len = data.length()
  let full_blocks = len / 64
  for blk in 0..<full_blocks {
    sha256_compress_block(state, w, i => data[i], blk * 64)
  }

  let rem = len % 64
  let tail_len = if rem + 9 <= 64 { 64 } else { 128 }
  let tail = FixedArray::make(tail_len, b'\x00')
  let offset = full_blocks * 64
  for i in 0..<rem {
    tail[i] = data[offset + i]
  }
  tail[rem] = b'\x80'
  let bit_len : UInt64 = len.to_uint64() * 8UL
  for i in 0..<8 {
    let shift = (7 - i) * 8
    tail[tail_len - 8 + i] = ((bit_len >> shift) & 0xffUL).to_byte()
  }
  let tail_blocks = tail_len / 64
  for blk in 0..<tail_blocks {
    sha256_compress_block(state, w, i => tail[i], blk * 64)
  }

  let hex_chars = "0123456789abcdef"
  let sb = StringBuilder(capacity=64)
  for word in state {
    for shift_idx in 0..<8 {
      let nibble = ((word >> ((7 - shift_idx) * 4)) & 0xfU).reinterpret_as_int()
      sb.write_char(hex_chars[nibble].to_int().unsafe_to_char())
    }
  }
  sb.to_string()
}

///|
/// Compute SHA-256 hex digest of a file on disk.
pub async fn sha256_file(path : String) -> String {
  let bytes = @fs.read_binary(path)
  sha256_hex(bytes)
}
