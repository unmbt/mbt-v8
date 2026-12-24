# Third-Party Notices

`unmbt/v8` (`mbt-v8`) itself is licensed under the [MIT License](LICENSE).
It builds on, links against, or downloads the third-party components listed
below, each of which remains under its own license. This file is a good-faith
summary; the authoritative terms are those shipped by each upstream project.

| Component | How it is used | License |
| :-- | :-- | :-- |
| [V8](https://v8.dev) (`13.1.201.22`) and the third-party code bundled into `libv8_monolith` | Statically linked into the final native binary; V8 headers are compiled against | BSD-3-Clause (V8) + bundled component licenses (see below) |
| [`kuoruan/libv8`](https://github.com/kuoruan/libv8) release archives | Prebuilt `libv8_monolith` + headers downloaded by `scripts/fetch_v8.mbtx` (not vendored in this repository) | No separate license declared by the packaging repo (it publishes builds of upstream V8); the V8 terms govern the binaries |
| [`unmbt/ts-strip`](https://github.com/unmbt/ts-strip) `0.1.0` | MoonBit dependency (TypeScript type stripping) | MIT |
| [`moonbitlang/core`](https://github.com/moonbitlang/core) | MoonBit standard library and runtime, compiled/linked into every build | Apache-2.0 |
| Microsoft Visual C++ runtime (`libcmt` / `libcpmt`, static CRT `/MT`) | Statically linked on Windows builds | Microsoft Software License Terms (Visual Studio / Build Tools); redistribution per Microsoft's "Redistributable Code" terms |
| macOS `libc++` (system library, `-lc++`) | Dynamically linked on macOS builds | Apache-2.0 with LLVM Exception |
| Linux `libstdc++` / glibc (`libpthread`, `libdl`, `libm`) | Dynamically linked on Linux builds | GPL-3.0 with GCC Runtime Library Exception (`libstdc++`); LGPL-2.1-or-later (glibc) |
| [`depot_tools`](https://chromium.googlesource.com/chromium/tools/depot_tools) | Used only by the optional CI template `scripts/build_v8_ci.yml` to build V8 | BSD-3-Clause |

## What is and is not in this repository

- `third_party/v8/` and `.v8-cache/` are **git-ignored downloads** produced by
  `moonx scripts/fetch_v8.mbtx`; they are not distributed with this source tree.
- The normalized download contains only V8 headers (`include/`), the prebuilt
  static library (`lib/`), `build_meta.json`, and `gn-args.txt`. The `libv8`
  archives do **not** ship V8's `LICENSE` files, and `fetch_v8.mbtx` does not
  download them.
- If you **redistribute binaries** that statically link `libv8_monolith`
  (for example an application built with this library), you must reproduce the
  V8 BSD-3-Clause notice below **and** the notices of the components bundled in
  the exact V8 version you ship. The complete set lives in the V8 source tree
  for tag `13.1.201.22`
  (<https://chromium.googlesource.com/v8/v8/+/refs/tags/13.1.201.22/>):
  the top-level `LICENSE` plus the `LICENSE` files in sub-directories
  (`third_party/*/LICENSE`, etc.). Collect them from that tag before shipping a
  binary.

## V8 (BSD-3-Clause)

```text
This license applies to all parts of V8 that are not externally
maintained libraries.  The externally maintained libraries used by V8
are:

  - PCRE test suite, located in
    test/mjsunit/third_party/regexp-pcre/regexp-pcre.js.  This is based on the
    test suite from PCRE-7.3, which is copyrighted by the University
    of Cambridge and Google, Inc.  The copyright notice and license
    are embedded in regexp-pcre.js.

  - Layout tests, located in test/mjsunit/third_party/object-keys.  These are
    based on layout tests from webkit.org which are copyrighted by
    Apple Computer, Inc. and released under a 3-clause BSD license.

  - Strongtalk assembler, the basis of the files assembler-arm-inl.h,
    assembler-arm.cc, assembler-arm.h, assembler-ia32-inl.h,
    assembler-ia32.cc, assembler-ia32.h, assembler-x64-inl.h,
    assembler-x64.cc, assembler-x64.h, assembler.cc and assembler.h.
    This code is copyrighted by Sun Microsystems Inc. and released
    under a 3-clause BSD license.

  - Valgrind client API header, located at src/third_party/valgrind/valgrind.h
    This is released under the BSD license.

  - The Wasm C/C++ API headers, located at third_party/wasm-api/wasm.{h,hh}
    This is released under the Apache license. The API's upstream prototype
    implementation also formed the basis of V8's implementation in
    src/wasm/c-api.cc.

These libraries have their own licenses; we recommend you read them,
as their terms may differ from the terms below.

Further license information can be found in LICENSE files located in
sub-directories.

Copyright 2014, the V8 project authors. All rights reserved.
Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

    * Redistributions of source code must retain the above copyright
      notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above
      copyright notice, this list of conditions and the following
      disclaimer in the documentation and/or other materials provided
      with the distribution.
    * Neither the name of Google Inc. nor the names of its
      contributors may be used to endorse or promote products derived
      from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

### Components bundled into V8 / `libv8_monolith`

V8's own `LICENSE` files (in the V8 source tree for the pinned version) list
the bundled third-party code and its license text. The set that applies to
V8 `13.1` includes, among others:

| Bundled component | License |
| :-- | :-- |
| ICU (International Components for Unicode) | Unicode License (ICU License) |
| zlib | zlib License |
| Abseil (`abseil-cpp`) | Apache-2.0 |
| Highway | Apache-2.0 / BSD-3-Clause |
| simdutf | MIT / Apache-2.0 |
| fast_float | Apache-2.0 / MIT |
| dragonbox | Apache-2.0 with LLVM exception / Boost-1.0 |
| fp16 | MIT |
| Other Chromium/V8 `third_party` code | Per-component licenses in V8's `LICENSE` and sub-directory `LICENSE` files |

> The table above is indicative. For compliance, consult the `LICENSE` and
> sub-directory `LICENSE` files of the exact V8 tag (`13.1.201.22`) and the
> contents of the `libv8` release you download, since the bundled set can
> change between V8 versions and builds.

## MIT components

`unmbt/ts-strip` is licensed under the MIT License. Its license text ships with
the package at `.mooncakes/unmbt/ts-strip/LICENSE` after `moon install`/build
(and in the `unmbt/ts-strip` repository at `LICENSE`). Keep that notice when
redistributing.

## Apache-2.0 components

`moonbitlang/core` is licensed under the Apache License, Version 2.0
(<https://www.apache.org/licenses/LICENSE-2.0>). Its license text ships with the
MoonBit toolchain / package cache. Apache-2.0 is compatible with distribution
alongside MIT-licensed code; keep its notices when redistributing.
