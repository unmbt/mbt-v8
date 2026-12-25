///|
/// Unified checked error type for V8 operations.
#derive(Debug, Eq)
pub(all) suberror V8Error {
  SyntaxError(
    message~ : String,
    stack~ : String,
    line~ : Int32,
    column~ : Int32,
  )
  RuntimeError(
    message~ : String,
    stack~ : String,
    line~ : Int32,
    column~ : Int32,
  )
  IsolateDisposed(message~ : String)
  InvalidArgument(message~ : String)
  CodeCacheRejected(message~ : String)
  ModuleError(
    message~ : String,
    stack~ : String,
    line~ : Int32,
    column~ : Int32,
  )
  TypeScriptError(message~ : String, line~ : Int32, column~ : Int32)
  InternalError(message~ : String)
  ExecutionTerminated(message~ : String)
  OutOfMemory(message~ : String)
}

///|
pub impl Show for V8Error with fn output(self, logger) {
  match self {
    SyntaxError(message~, stack~, line~, column~) => {
      logger.write_string("SyntaxError(\{line}:\{column}): \{message}")
      if stack.length() > 0 {
        logger.write_string("\n\{stack}")
      }
    }
    RuntimeError(message~, stack~, line~, column~) => {
      logger.write_string("RuntimeError(\{line}:\{column}): \{message}")
      if stack.length() > 0 {
        logger.write_string("\n\{stack}")
      }
    }
    IsolateDisposed(message~) =>
      logger.write_string("IsolateDisposed: \{message}")
    InvalidArgument(message~) =>
      logger.write_string("InvalidArgument: \{message}")
    CodeCacheRejected(message~) =>
      logger.write_string("CodeCacheRejected: \{message}")
    ModuleError(message~, stack~, line~, column~) => {
      logger.write_string("ModuleError(\{line}:\{column}): \{message}")
      if stack.length() > 0 {
        logger.write_string("\n\{stack}")
      }
    }
    TypeScriptError(message~, line~, column~) =>
      logger.write_string("TypeScriptError(\{line}:\{column}): \{message}")
    InternalError(message~) => logger.write_string("InternalError: \{message}")
    ExecutionTerminated(message~) =>
      logger.write_string("ExecutionTerminated: \{message}")
    OutOfMemory(message~) => logger.write_string("OutOfMemory: \{message}")
  }
}

///|
fn read_u32_le(data : Bytes, offset : Int32) -> UInt32 {
  data[offset].to_uint() |
  (data[offset + 1].to_uint() << 8) |
  (data[offset + 2].to_uint() << 16) |
  (data[offset + 3].to_uint() << 24)
}

///|
fn read_u64_le(data : Bytes, offset : Int32) -> UInt64 {
  let lo = read_u32_le(data, offset).to_uint64()
  let hi = read_u32_le(data, offset + 4).to_uint64()
  lo | (hi << 32)
}

///|
fn decode_error_frame(frame : Bytes) -> (Int32, Int32, String, String) {
  let len = frame.length()
  if len < 16 {
    return (-1, -1, @utf8.decode_lossy(frame), "")
  }
  let line = read_u32_le(frame, 0).reinterpret_as_int()
  let column = read_u32_le(frame, 4).reinterpret_as_int()
  let msg_len = read_u32_le(frame, 8).reinterpret_as_int()
  if msg_len < 0 || msg_len > len - 16 {
    return (line, column, "Malformed V8 error frame", "")
  }
  let msg = @utf8.decode_lossy(frame[12:12 + msg_len])
  let stack_len_offset = 12 + msg_len
  let stack_len = read_u32_le(frame, stack_len_offset).reinterpret_as_int()
  let stack_start = stack_len_offset + 4
  let stack = if stack_len > 0 && stack_len <= len - stack_start {
    @utf8.decode_lossy(frame[stack_start:stack_start + stack_len])
  } else {
    ""
  }
  (line, column, msg, stack)
}

///|
fn v8_error_from_status(status : Int32, frame : Bytes) -> V8Error {
  let (line, column, message, stack) = decode_error_frame(frame)
  match status {
    1 => SyntaxError(message~, stack~, line~, column~)
    2 => RuntimeError(message~, stack~, line~, column~)
    3 => IsolateDisposed(message~)
    4 => InvalidArgument(message~)
    5 => CodeCacheRejected(message~)
    6 => ModuleError(message~, stack~, line~, column~)
    8 => TypeScriptError(message~, line~, column~)
    9 => ExecutionTerminated(message~)
    10 => OutOfMemory(message~)
    _ => InternalError(message~)
  }
}

///|
fn validate_timeout_ms(timeout_ms : Int32?) -> Int32 raise V8Error {
  match timeout_ms {
    None => 0
    Some(ms) =>
      if ms <= 0 {
        raise InvalidArgument(message="timeout_ms must be > 0")
      } else {
        ms
      }
  }
}
