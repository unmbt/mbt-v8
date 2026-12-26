name = "unmbt/v8_builder"

version = "0.1.0"

private = true

readme = "README.md"

repository = "https://github.com/unmbt/mbt-v8"

license = "MIT"

keywords = [ "v8", "builder", "monolith", "native" ]

description = "Cross-platform MoonBit builder, patcher, verifier, and packager for prebuilt libv8_monolith static libraries."

preferred_target = "native"

supported_targets = "native"

source = "."

import {
  "unmbt/cac@0.1.1",
}
