# webrtc-ios-build

A static build of [libwebrtc](https://webrtc.googlesource.com/src) for iOS: one
`libwebrtc.a` with the C++ API and the Objective-C SDK, plus every header needed to
compile against it, for arm64 devices and the arm64 simulator. Built by GitHub Actions
from a pinned upstream release branch with five small patches.

- Upstream: `refs/branch-heads/8127` (M158) at `fb1c41a93d92d4188f068f437d80ef2c4b50c3a9`
  ([VERSION](VERSION)).
- Deployment target: iOS 18.0. Architecture: arm64 only.
- Releases are tagged `m158.8127.<revision>`.

## Release contents

Each release has `webrtc-ios-device-arm64.zip`, `webrtc-ios-simulator-arm64.zip`, their
`*.manifest.json` and `SHA256SUMS`. A zip holds one folder:

| Path | What |
|---|---|
| `lib/libwebrtc.a` | the `//:webrtc` target and the Objective-C SDK (`RTCPeerConnectionFactory` and the rest, as ordinary archive members with their debug info; link with `-ObjC` so the SDK's categories load). C++ symbols are visible (`rtc_enable_symbol_export=true`), built against Apple's libc++ (`use_custom_libcxx=false`). No Rust: built with `rtc_rust=false`, since upstream does not link Rust into the static library yet ([bugs.webrtc.org/430260876](https://bugs.webrtc.org/430260876)); the corruption-detection RTP header extension, the only Rust in the library, uses its C++ implementation |
| `include/` | the headers of `api/`, `pc/`, `rtc_base/`, `modules/`, `media/`, `call/`, `p2p/`, `sdk/objc/` (with the `+Private.h` and native headers) and the rest of libwebrtc, `third_party/abseil-cpp`, `third_party/boringssl/src/include`, `third_party/libyuv/include` and the other third-party headers they include, and the generated headers |
| `defines.txt` | the preprocessor defines the SDK target was compiled with, `RTC_ENABLE_H265` among them |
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
CLANG_ENABLE_OBJC_ARC = YES
GCC_PREPROCESSOR_DEFINITIONS = WEBRTC_POSIX WEBRTC_MAC WEBRTC_IOS NDEBUG RTC_ENABLE_H265
```

- Use all of `defines.txt` in every file that includes the C++ headers, Debug builds too,
  except the toolchain's own entries (`CR_*`, `_FORTIFY_SOURCE`, `__STDC_*`,
  `__ARM_NEON__`, `NS_BLOCK_ASSERTIONS`, `WEBRTC_LIBRARY_IMPL`). The five above are the
  least the public API needs; never leave them out. A mismatch can link and then corrupt
  memory:
  - `NDEBUG`: the library is a release build, and some classes change layout with
    `RTC_DCHECK_IS_ON`.
  - `RTC_ENABLE_H265`: it changes the layout of `webrtc::QpParser` and of
    `webrtc::VideoStreamEncoder`, which has one as a member, and declares
    `webrtc::H265GenerateProfileTierLevelForAnswer`.

  Some internal headers, such as the audio processing ones, change with other entries.
- Include the C++ headers only from Objective-C++ (`.mm`) or C++ files. Swift reaches the
  library through your own Objective-C wrappers or the public `RTC*.h` headers.
- `-ObjC` is required at link time: it loads the SDK's Objective-C categories, which export no symbols. Given to
  the clang driver in one compile-and-link command, write it `-Wl,-ObjC`: there `-ObjC` means "compile as Objective-C".
- Add the flags in `frameworks.txt` to `OTHER_LDFLAGS` (system frameworks such as
  AVFoundation, AudioToolbox, VideoToolbox, Metal and Network, and system libraries).
  libc++ comes with `CLANG_CXX_LIBRARY`.
- Each build compiles and links one Objective-C++ file, which also uses the H.265 parsers,
  the SDP helpers and an audio source of patch 5, against the zip's `include/` and `lib/`
  before it is packaged. It uses exactly these settings, then the same ones with all of
  `defines.txt` as the defines.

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
and link against the staged files), `package`. H.265 is checked in `tools`
(`gn-args.txt`), `gn` (GN's own value and the SDK's defines, before compiling), `merge`
(the symbols in `libwebrtc.a`) and `smoke`. Each finished phase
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
4. **h26x-padding-sequence-number** — `H26xPacketBuffer::InsertPadding` takes the unwrapped
   RTP sequence number instead of its low 16 bits. Without it, once the 16-bit number has
   wrapped, RTP padding on the media SSRC stops received H.265 until the next key frame.
   VP8 doesn't use this buffer, and H.264 uses it only with the field trial
   `WebRTC-Video-H26xPacketBuffer`.
5. **own-audio-source** — `AudioSourceInterface::delivers_own_audio()`, false by default:
   a local audio track whose source returns true is sent with the audio the source
   delivers to its sinks and nothing else, so a second local audio track next to the
   microphone's carries only its own audio. Its send stream
   (`AudioSendStream::Config::own_audio_only`) stays out of `AudioState`: it gets no audio
   recorded by the audio device module, leaves the capture's sample rate and channel count
   alone, and does not start recording. The sender adds its sink only after that, so the
   recording and the source never feed the stream at once. A send stream takes the
   recorded audio as upstream until such a source is first set on it: attach the track
   before the sender starts sending. The source delivers 10 ms frames of 16-bit PCM. Wrap such a native source with
   `-[RTCAudioSource initWithFactory:nativeAudioSource:]` (`RTCAudioSource+Private.h`).
   Tracks of other sources are sent as before.

The C++ API and the SDK's `+Private.h` headers are shipped, so no patch is needed to
reach native objects.

GN args: [gn-args.txt](gn-args.txt). VideoToolbox H.264 is in; OpenH264, VP9, Rust,
tests, examples and tools are out.

H.265 (`rtc_use_h265=true`) is in for RTP (packetizing, depacketizing and frame assembly),
bitstream parsing and SDP. The library has no H.265 encoder or decoder, and the default
factories don't list H.265: provide both through your own `webrtc::VideoEncoderFactory`
and `webrtc::VideoDecoderFactory`. The encoder must set `CodecSpecificInfo::codecType` to
`webrtc::kVideoCodecH265`; upstream's native wrapper reports an Objective-C H.265 encoder
as `kVideoCodecGeneric`. Frames are Annex B, and each key frame must include its VPS, SPS
and PPS. A format with no parameters means Main profile, Main tier, level 3.1: list the
level you support.

## Licenses

libwebrtc is under the BSD 3-Clause license with an additional patent grant; the
third-party libraries it links have their own licenses, all listed in each zip's
`LICENSE.md`. Patch 1 is under the Apache License 2.0 (its `LICENSE` and `NOTICE` ship
in `licenses/`). The build scripts, the workflow and patches 2 to 5 are under the BSD
3-Clause license in [LICENSE](LICENSE), also shipped in each zip's `licenses/`.
