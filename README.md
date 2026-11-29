# webrtc-ios-build

A static build of [libwebrtc](https://webrtc.googlesource.com/src) for iOS: one
`libwebrtc.a` with the C++ API and the Objective-C SDK, plus every header needed to
compile against it, for arm64 devices and the arm64 simulator. Built by GitHub Actions
from a pinned upstream release branch with three small patches.

- Upstream: `refs/branch-heads/8127` (M158) at `fb1c41a93d92d4188f068f437d80ef2c4b50c3a9`
  ([VERSION](VERSION)).
- Deployment target: iOS 18.0. Architecture: arm64 only.
- Releases are tagged `m158.8127.<revision>`.

## Release contents

Each release has `webrtc-ios-device-arm64.zip`, `webrtc-ios-simulator-arm64.zip`, their
`*.manifest.json` and `SHA256SUMS`. A zip holds one folder:

| Path | What |
|---|---|
| `lib/libwebrtc.a` | the `//:webrtc` target and the Objective-C SDK (`RTCPeerConnectionFactory` and the rest, as ordinary archive members with their debug info; link with `-ObjC` so the SDK's categories load). C++ symbols are visible (`rtc_enable_symbol_export=true`), built against Apple's libc++ (`use_custom_libcxx=false`). It also holds the Rust code libwebrtc builds (WebRTC's crates, the cxx bridge, Chromium's allocator shim) and the Rust standard library they need (`core`, `alloc`, `std` and their dependencies, built in-tree with `panic=abort`), taken from the rlibs the upstream link uses: no Rust toolchain or extra library is needed to link |
| `include/` | the headers of `api/`, `pc/`, `rtc_base/`, `modules/`, `media/`, `call/`, `p2p/`, `sdk/objc/` (with the `+Private.h` and native headers) and the rest of libwebrtc, `third_party/abseil-cpp`, `third_party/boringssl/src/include`, `third_party/libyuv/include` and the other third-party headers they include, and the generated headers |
| `defines.txt` | the preprocessor defines the library was compiled with |
| `frameworks.txt` | the linker flags for the system frameworks and libraries the SDK links (`-framework …`, `-l…`), read from the linked SDK binary |
| `args.gn` | the exact GN args |
| `manifest.json` | upstream branch and commit, patches with sha256, GN args, Xcode, SDK and macOS of the builder, deployment target, sha256 of `libwebrtc.a` |
| `LICENSE.md` | the license of libwebrtc and of every third-party library linked in (upstream's generator) |
| `licenses/` | WebRTC's `LICENSE` and `PATENTS`, this repository's `LICENSE`, and the `LICENSE` and `NOTICE` of the simulcast patch's repository |
| `patches/` | the patches as applied, each with its header |

Check a download with `shasum -a 256 -c SHA256SUMS`.

## Using it from Xcode

Unzip both slices, for example into `Vendor/webrtc-ios-device-arm64` and
`Vendor/webrtc-ios-simulator-arm64`. Then, in the target's build settings:

```
LIBRARY_SEARCH_PATHS[sdk=iphoneos*]        = $(PROJECT_DIR)/Vendor/webrtc-ios-device-arm64/lib
LIBRARY_SEARCH_PATHS[sdk=iphonesimulator*] = $(PROJECT_DIR)/Vendor/webrtc-ios-simulator-arm64/lib
WEBRTC_INC                                  = $(PROJECT_DIR)/Vendor/webrtc-ios-device-arm64/include
HEADER_SEARCH_PATHS = $(WEBRTC_INC) $(WEBRTC_INC)/sdk/objc $(WEBRTC_INC)/sdk/objc/base
                      $(WEBRTC_INC)/third_party/abseil-cpp
                      $(WEBRTC_INC)/third_party/boringssl/src/include
                      $(WEBRTC_INC)/third_party/libyuv/include
OTHER_LDFLAGS       = -lwebrtc -ObjC
CLANG_CXX_LANGUAGE_STANDARD = c++20   (the library's standard: manifest.json consumer.cxxStandard)
CLANG_CXX_LIBRARY   = libc++
GCC_PREPROCESSOR_DEFINITIONS = WEBRTC_POSIX WEBRTC_MAC WEBRTC_IOS NDEBUG
```

- Take the defines from `defines.txt` (at least `WEBRTC_POSIX`, `WEBRTC_MAC`, `WEBRTC_IOS`).
  Define `NDEBUG` in every file that includes the C++ headers, Debug builds too: the library
  is a release build, and some classes change layout with `RTC_DCHECK_IS_ON`.
- Include the C++ headers only from Objective-C++ (`.mm`) or C++ files. Swift reaches the
  library through your own Objective-C wrappers or the public `RTC*.h` headers.
- `-ObjC` is required at link time: it loads the SDK's Objective-C categories, which export no symbols. Given to
  the clang driver in one compile-and-link command, write it `-Wl,-ObjC`: there `-ObjC` means "compile as Objective-C".
- Add the flags in `frameworks.txt` to `OTHER_LDFLAGS` (system frameworks such as
  AVFoundation, AudioToolbox, VideoToolbox, Metal and Network, and system libraries).
  libc++ comes with `CLANG_CXX_LIBRARY`. The list is read from a binary that links the Rust
  code too, so it covers what the Rust standard library needs; no other flag is required.
- An app that also links its own Rust static library carries a second Rust standard
  library; its unmangled symbols (such as `rust_eh_personality`) can then be defined twice.
- Each build compiles and links one Objective-C++ file against the zip's `include/` and
  `lib/` with exactly these settings before it is packaged.

To keep one setting for both slices, wrap them in an XCFramework:

```
xcodebuild -create-xcframework \
  -library webrtc-ios-device-arm64/lib/libwebrtc.a -headers webrtc-ios-device-arm64/include \
  -library webrtc-ios-simulator-arm64/lib/libwebrtc.a -headers webrtc-ios-simulator-arm64/include \
  -output libwebrtc.xcframework
```

## Building

On GitHub: run the `build` workflow (Actions, `workflow_dispatch`) with a revision number.
It builds both slices in parallel on the standard arm64 macOS runner with Xcode 27.2
(`runs-on: xcode-27`), frees disk first (and stops if less than 25 GB is free), and
uploads the zips as run artifacts. With `publish` on, from `main` only, it also creates
the tagged release. `build_tool` picks Siso (default) or Ninja.

On a Mac with Xcode (about 30 GB free):

```
./build.sh --env device          # or simulator, or all
./build.sh --env all --from gn   # redo from a phase
./build.sh --list                # phases
```

Phases: `tools`, `depot_tools` (pinned commit, no self-update), `sync` (the pinned commit
without history and its DEPS for `target_os = ["ios"]`), `patch` (each patch checked with
`git apply --check` first), then per slice `gn`, `build` (Siso, or `BUILD_TOOL=ninja`;
`JOBS=` bounds the jobs), `merge`, `headers`, `licenses`, `smoke` (a consumer compile
and link against the staged files), `package`. Each finished phase
is stamped, so a rerun resumes where it stopped. `FREE_DISK=1` deletes objects once they
are in `libwebrtc.a` and the out dir once the zip is written. Output goes to `dist/`, work
files to `work/`.

## Patches

Applied in the order of [patches/series](patches/series):

1. **ios-simulcast** — `RTCVideoEncoderFactorySimulcast` (a `SimulcastEncoderAdapter`
   over a primary and a fallback encoder factory, so simulcast works with the
   VideoToolbox H.264 encoder). Shiguredo's
   [`ios_simulcast.patch`](https://github.com/shiguredo-webrtc-build/webrtc-build) at
   tag `m158.8127.1.0`, Apache-2.0; downloaded at build time, checked against its git
   blob id and applied unmodified. Its default encoder factory lists AV1, so AV1 stays at upstream defaults.
2. **require-frame-transformer** — `CryptoOptions::frame_transformer.require_frame_transformer`
   (`RTCCryptoOptions.frameTransformerRequireFrameTransformer`): every media frame that
   would be sent or decoded without passing through a frame transformer is dropped and
   counted (`webrtc::DroppedUntransformedFrameCount`,
   `+[RTCCryptoOptions droppedUntransformedFrameCounts]`). Off by default. Telephone-event
   (DTMF) packets are not media frames and are not affected; the audio-receive counter
   counts dropped RTP packets.
3. **voice-processing-ducking** — `RTCAudioSession.overridesOtherAudioDucking`,
   `otherAudioDuckingLevel` and `advancedOtherAudioDuckingEnabled`, applied as
   `kAUVoiceIOProperty_OtherAudioDuckingConfiguration` when the voice-processing unit
   initializes. Off by default.

The C++ API and the SDK's `+Private.h` headers are shipped, so no patch is needed to
reach native objects.

GN args: [gn-args.txt](gn-args.txt). VideoToolbox H.264 is in; OpenH264, H.265, VP9,
tests, examples and tools are out.

## Licenses

libwebrtc is under the BSD 3-Clause license with an additional patent grant; the
third-party libraries it links have their own licenses, all listed in each zip's
`LICENSE.md`. Patch 1 is under the Apache License 2.0 (its `LICENSE` and `NOTICE` ship
in `licenses/`). The build scripts, the workflow and patches 2 and 3 are under the BSD
3-Clause license in [LICENSE](LICENSE), also shipped in each zip's `licenses/`.
