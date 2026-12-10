#!/usr/bin/env bash
# Static libwebrtc for iOS arm64 (device and simulator): fetch, patch, build, package.
#
#   ./build.sh [--env device|simulator|all] [--from PHASE] [--only PHASE] [--list]
#
# Phases run in order and each one is stamped in $WORK/state; a rerun skips stamped
# phases whose inputs did not change, so an interrupted build resumes where it stopped.
# --from PHASE reruns that phase and everything after it.
#
# Environment:
#   WORK=<dir>        checkout, build and staging (default: ./work)
#   DIST=<dir>        zips, manifests and .sha256 files (default: ./dist)
#   JOBS=<n>          parallel compile jobs (default: CPU count)
#   SYNC_JOBS=<n>     parallel gclient fetches (default: 4)
#   BUILD_TOOL=siso   siso (upstream default) or ninja (adds use_siso=false)
#   FREE_DISK=1       delete objects after merging and the out dir after packaging
#   REVISION=<n>      release revision, recorded in the manifest (digits)
#   XCODE_APP=<path>  if set, the Xcode to use (DEVELOPER_DIR)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$ROOT/work}
DIST=${DIST:-$ROOT/dist}
JOBS=${JOBS:-$(sysctl -n hw.ncpu)}
SYNC_JOBS=${SYNC_JOBS:-4}
BUILD_TOOL=${BUILD_TOOL:-siso}
FREE_DISK=${FREE_DISK:-0}
REVISION=${REVISION:-}

SHARED_PHASES="tools depot_tools sync patch"
ENV_PHASES="gn build merge headers licenses smoke package"

# The defines README.md gives consumers (GCC_PREPROCESSOR_DEFINITIONS). The library must
# be compiled with each of them; the smoke phase uses exactly these, then all of defines.txt.
CONSUMER_DEFINES="WEBRTC_POSIX WEBRTC_MAC WEBRTC_IOS NDEBUG RTC_ENABLE_H265"

die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*"; }

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

# ---- arguments -------------------------------------------------------------------

ENVS=device
FROM=
ONLY=
while [ $# -gt 0 ]; do
  case "$1" in
    --env) [ $# -ge 2 ] || usage 1; ENVS=$2; shift 2 ;;
    --from) [ $# -ge 2 ] || usage 1; FROM=$2; shift 2 ;;
    --only) [ $# -ge 2 ] || usage 1; ONLY=$2; shift 2 ;;
    --list) echo "$SHARED_PHASES $ENV_PHASES"; exit 0 ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 1 ;;
  esac
done
case "$ENVS" in
  device|simulator) ;;
  all) ENVS="device simulator" ;;
  *) die "--env must be device, simulator or all" ;;
esac
for p in $FROM $ONLY; do
  case " $SHARED_PHASES $ENV_PHASES " in
    *" $p "*) ;;
    *) die "unknown phase: $p (phases: $SHARED_PHASES $ENV_PHASES)" ;;
  esac
done
case "$JOBS$SYNC_JOBS" in *[!0-9]*) die "JOBS and SYNC_JOBS must be numbers" ;; esac
case "$BUILD_TOOL" in siso|ninja) ;; *) die "BUILD_TOOL must be siso or ninja" ;; esac
if [ -n "$REVISION" ]; then
  case "$REVISION" in *[!0-9]*) die "REVISION must be digits" ;; esac
fi

# ---- pins ------------------------------------------------------------------------

# Reads KEY from a KEY=VALUE file without executing it.
kv() {
  local v
  v=$(grep -E "^$2=" "$1" | tail -n 1 | cut -d= -f2-) || true
  [ -n "$v" ] || die "$2 missing in $1"
  printf '%s' "$v"
}

V=$ROOT/VERSION
WEBRTC_REPOSITORY=$(kv "$V" WEBRTC_REPOSITORY)
WEBRTC_MILESTONE=$(kv "$V" WEBRTC_MILESTONE)
WEBRTC_BRANCH_NUMBER=$(kv "$V" WEBRTC_BRANCH_NUMBER)
WEBRTC_BRANCH=$(kv "$V" WEBRTC_BRANCH)
WEBRTC_COMMIT=$(kv "$V" WEBRTC_COMMIT)
DEPOT_TOOLS_REPOSITORY=$(kv "$V" DEPOT_TOOLS_REPOSITORY)
DEPOT_TOOLS_COMMIT=$(kv "$V" DEPOT_TOOLS_COMMIT)
IOS_DEPLOYMENT_TARGET=$(kv "$V" IOS_DEPLOYMENT_TARGET)
TARGET_CPU=$(kv "$V" TARGET_CPU)
for sha in "$WEBRTC_COMMIT" "$DEPOT_TOOLS_COMMIT"; do
  case "$sha" in
    *[!0-9a-f]*) die "not a full commit id: $sha" ;;
  esac
  [ ${#sha} -eq 40 ] || die "not a full commit id: $sha"
done

DT=$WORK/depot_tools
CHECKOUT=$WORK/webrtc
SRC=$CHECKOUT/src
STATE=$WORK/state
FETCHED=$WORK/fetched
# python-bin: depot_tools' pinned CPython (after ensure_bootstrap) for hooks and GN scripts.
export PATH="$DT/python-bin:$DT:$PATH"
export DEPOT_TOOLS_UPDATE=0
export DEPOT_TOOLS_METRICS=0
if [ -n "${XCODE_APP:-}" ]; then
  [ -d "$XCODE_APP/Contents/Developer" ] || die "XCODE_APP is not an Xcode: $XCODE_APP"
  export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
fi

mkdir -p "$WORK" "$DIST" "$STATE" "$FETCHED"

# ---- helpers ---------------------------------------------------------------------

sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Digest over the named repository files, by path and content. Pass globs quoted:
# they expand in $ROOT.
files_digest() {
  (
    cd "$ROOT"
    local pat f
    for pat in "$@"; do
      # shellcheck disable=SC2086 # glob expansion intended
      for f in $pat; do
        if [ -f "$f" ]; then printf '%s %s\n' "$f" "$(sha256 "$f")"; fi
      done
    done
  ) | LC_ALL=C sort | shasum -a 256 | cut -d' ' -f1
}

disk_report() {
  echo "--- disk after $1: $(df -h "$WORK" | awk 'NR==2 {print $4 " free of " $2}')"
  local d
  for d in "$SRC/out" "$WORK/stage" "$DIST"; do
    if [ -d "$d" ]; then echo "    $(du -sh "$d" 2>/dev/null | cut -f1)	$d"; fi
  done
  return 0
}

# Prints the GN arg lines of gn-args.txt without comments and blanks.
common_gn_args() {
  sed -e 's/#.*$//' -e 's/[[:space:]]*$//' -e '/^$/d' "$ROOT/gn-args.txt"
}

out_dir() { echo "$SRC/out/ios-$1-$TARGET_CPU"; }
stage_name() { echo "webrtc-ios-$1-$TARGET_CPU"; }
stage_dir() { echo "$WORK/stage/$(stage_name "$1")"; }

sdk_for() { if [ "$1" = device ]; then echo iphoneos; else echo iphonesimulator; fi; }

# Prints LC_BUILD_VERSION of an object as "<platform> <minos>".
build_version() {
  xcrun otool -l "$1" | awk '/LC_BUILD_VERSION/ {f=1} f && /platform/ {p=$2} f && /minos/ {print p, $2; exit}'
}

# Checks the library's symbols for the H.265 code, its users and patch 0004. $1 has
# "defined: <symbol>" and, for undefined ones, "<object>: <symbol>" lines; each line below
# is the start of one that must be there. A bare "H265" also matches a build without it.
# The video_stream_encoder.o line: VideoStreamEncoder's QpParser has the H.265 parsers.
check_symbols() {
  local want missing=
  while read -r want; do
    grep -q "^$want" "$1" || missing="$missing  $want"$'\n'
  done <<'EOF_SYMBOLS'
defined: __ZN6webrtc17RtpPacketizerH26510NextPacketE
defined: __ZN6webrtc24VideoRtpDepacketizerH2655ParseE
defined: __ZN6webrtc19H265BitstreamParser14ParseBitstreamE
defined: __ZN6webrtc4H26515FindNaluIndicesE
defined: __ZN6webrtc8QpParser12H265QpParser5ParseE
defined: __ZN6webrtc21GetSupportedH265LevelE
defined: __ZN6webrtc31ParseSdpForH265ProfileTierLevelE
defined: __ZN6webrtc37H265GenerateProfileTierLevelForAnswerE
rtp_format.o: __ZN6webrtc17RtpPacketizerH265C
create_video_rtp_depacketizer.o: __ZTVN6webrtc24VideoRtpDepacketizerH265E
h26x_packet_buffer.o: __ZN6webrtc4H26515FindNaluIndicesE
codec_vendor.o: __ZN6webrtc37H265GenerateProfileTierLevelForAnswerE
video_stream_encoder.o: __ZN6webrtc19H265BitstreamParserC
defined: __ZN6webrtc16H26xPacketBuffer13InsertPaddingEx
EOF_SYMBOLS
  if [ -n "$missing" ]; then
    printf 'missing:\n%sfound:\n' "$missing" >&2
    grep -E '^(defined: __Z(N|NK|TVN)6webrtc[^ ]*(H265|H26xPacketBuffer13InsertPadding)|(rtp_format|create_video_rtp_depacketizer|h26x_packet_buffer|codec_vendor|video_stream_encoder|rtp_video_stream_receiver2)\.o: .*(H265|InsertPadding))' "$1" >&2 || true
    die "libwebrtc.a lacks H.265 code (rtc_use_h265=true) or patch 0004"
  fi
}

# ---- shared phases ---------------------------------------------------------------

phase_tools() {
  # These need no checkout, so they run before the long sync.
  grep -qx 'rtc_use_h265=true' <<< "$(common_gn_args)" || die "gn-args.txt has no rtc_use_h265=true"
  grep -qxF "GCC_PREPROCESSOR_DEFINITIONS = $CONSUMER_DEFINES" "$ROOT/README.md" ||
    die "README.md's GCC_PREPROCESSOR_DEFINITIONS are not CONSUMER_DEFINES ($CONSUMER_DEFINES)"
  local entry
  while read -r entry; do
    case "$entry" in ''|'#'*) continue ;; esac
    [ -f "$ROOT/patches/$entry" ] || die "patches/series names a missing file: $entry"
  done < "$ROOT/patches/series"
  local t
  for t in git curl python3 shasum zip xcrun xcodebuild sw_vers; do
    command -v "$t" >/dev/null || die "missing tool: $t"
  done
  for t in ld libtool lipo nm otool; do
    xcrun -f "$t" >/dev/null || die "missing Xcode tool: $t"
  done
  xcodebuild -version
  echo "iphoneos SDK $(xcrun --sdk iphoneos --show-sdk-version), iphonesimulator SDK $(xcrun --sdk iphonesimulator --show-sdk-version)"
  echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(sysctl -n hw.ncpu) CPUs, JOBS=$JOBS"
  echo "python3: $(command -v python3), $(python3 --version 2>&1 || echo 'not bootstrapped yet')"
}

phase_depot_tools() {
  if [ ! -d "$DT/.git" ]; then
    rm -rf "$DT"
    git init -q "$DT"
    git -C "$DT" remote add origin "$DEPOT_TOOLS_REPOSITORY"
  fi
  if ! git -C "$DT" cat-file -e "$DEPOT_TOOLS_COMMIT^{commit}" 2>/dev/null; then
    git -C "$DT" fetch -q --depth 1 origin "$DEPOT_TOOLS_COMMIT" ||
      git -C "$DT" fetch -q origin main
  fi
  git -C "$DT" -c advice.detachedHead=false checkout -q --force --detach "$DEPOT_TOOLS_COMMIT"
  [ "$(git -C "$DT" rev-parse HEAD)" = "$DEPOT_TOOLS_COMMIT" ] || die "depot_tools is not at $DEPOT_TOOLS_COMMIT"
  # Sets up depot_tools' pinned Python and CIPD client without updating the checkout;
  # the gn wrapper needs python3_bin_reldir.txt, which only this writes.
  "$DT/ensure_bootstrap"
  [ -s "$DT/python3_bin_reldir.txt" ] || die "ensure_bootstrap wrote no python3_bin_reldir.txt"
  echo "python3: $(command -v python3), $(python3 --version)"
  gclient --version
}

phase_sync() {
  mkdir -p "$CHECKOUT"
  cat > "$CHECKOUT/.gclient" <<EOF
solutions = [
  {
    "name": "src",
    "url": "$WEBRTC_REPOSITORY",
    "deps_file": "DEPS",
    "managed": False,
    "custom_deps": {},
  },
]
target_os = ["ios"]
EOF
  if [ ! -d "$SRC/.git" ]; then
    rm -rf "$SRC"
    git init -q "$SRC"
    git -C "$SRC" remote add origin "$WEBRTC_REPOSITORY"
  fi
  if ! git -C "$SRC" cat-file -e "$WEBRTC_COMMIT^{commit}" 2>/dev/null; then
    # One commit, no history. If the server refuses a fetch by id, fetch the branch
    # head and require the pinned commit to be on it.
    if ! git -C "$SRC" fetch -q --depth 1 --no-tags origin "$WEBRTC_COMMIT"; then
      git -C "$SRC" fetch -q --depth 64 --no-tags origin "+$WEBRTC_BRANCH:refs/remotes/origin/pinned-branch"
      git -C "$SRC" cat-file -e "$WEBRTC_COMMIT^{commit}" ||
        die "$WEBRTC_COMMIT is not in the last 64 commits of $WEBRTC_BRANCH"
    fi
  fi
  if [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$WEBRTC_COMMIT" ]; then
    [ ! -f "$STATE/applied.list" ] || die "src has patches applied; run with --from patch or remove $WORK"
    git -C "$SRC" -c advice.detachedHead=false checkout -q --force --detach "$WEBRTC_COMMIT"
  fi
  [ "$(git -C "$SRC" rev-parse HEAD)" = "$WEBRTC_COMMIT" ] || die "src is not at $WEBRTC_COMMIT"
  # src is unmanaged: gclient fetches its DEPS (shallow, no history) and runs the hooks.
  (cd "$CHECKOUT" && gclient sync --no-history --shallow --force --reset --jobs "$SYNC_JOBS")
  [ "$(git -C "$SRC" rev-parse HEAD)" = "$WEBRTC_COMMIT" ] || die "gclient moved src away from $WEBRTC_COMMIT"
}

# Reverses the patches recorded by an earlier patch phase.
unapply_patches() {
  [ -f "$STATE/applied.list" ] || return 0
  local list p
  list=$(tail -r "$STATE/applied.list" 2>/dev/null || tac "$STATE/applied.list")
  for p in $list; do
    log "reverting $p"
    git -C "$SRC" apply -R --check "$STATE/applied/$p" ||
      die "cannot revert $p: src was changed by hand; remove $SRC and rerun"
    git -C "$SRC" apply -R --whitespace=nowarn "$STATE/applied/$p"
  done
  rm -f "$STATE/applied.list"
  rm -rf "$STATE/applied"
}

# Downloads a .source patch, checks its git blob id, fetches its LICENSE and NOTICE,
# prints the local path.
fetch_source_patch() {
  local src=$1 name url blob lic notice out
  name=$(basename "$src" .source)
  url=$(kv "$src" url)
  blob=$(kv "$src" git_blob)
  lic=$(kv "$src" license_url)
  notice=$(kv "$src" notice_url)
  out=$FETCHED/$name.patch
  if [ ! -f "$out" ] || [ "$(git hash-object "$out")" != "$blob" ]; then
    curl -fsSL --retry 3 --retry-delay 5 -o "$out.tmp" "$url" >&2
    [ "$(git hash-object "$out.tmp")" = "$blob" ] || {
      rm -f "$out.tmp"
      die "$url: git blob id is not $blob"
    }
    mv "$out.tmp" "$out"
  fi
  if [ ! -s "$FETCHED/$name.LICENSE" ]; then
    curl -fsSL --retry 3 --retry-delay 5 -o "$FETCHED/$name.LICENSE" "$lic" >&2
  fi
  if [ ! -s "$FETCHED/$name.NOTICE" ]; then
    curl -fsSL --retry 3 --retry-delay 5 -o "$FETCHED/$name.NOTICE" "$notice" >&2
  fi
  printf '%s' "$out"
}

phase_patch() {
  unapply_patches
  mkdir -p "$STATE/applied"
  : > "$STATE/patches.tsv"
  local entry file applied mode=as-is
  while read -r entry; do
    case "$entry" in ''|'#'*) continue ;; esac
    file=$ROOT/patches/$entry
    [ -f "$file" ] || die "patches/series names a missing file: $entry"
    case "$entry" in
      *.source) applied=$(fetch_source_patch "$file") ;;
      *.patch) applied=$file ;;
      *) die "unknown patch entry: $entry" ;;
    esac
    git -C "$SRC" apply --check --whitespace=nowarn "$applied" || die "$entry does not apply"
    local base
    base=$(basename "$entry" .source)
    base=${base%.patch}.patch
    git -C "$SRC" apply --whitespace=nowarn "$applied"
    cp "$applied" "$STATE/applied/$base"
    echo "$base" >> "$STATE/applied.list"
    printf '%s\t%s\t%s\n' "$base" "$(sha256 "$applied")" "$mode" >> "$STATE/patches.tsv"
    log "applied $base ($mode)"
  done < "$ROOT/patches/series"
}

# ---- per-environment phases ------------------------------------------------------

phase_gn() {
  local env=$1 out
  out=$(out_dir "$env")
  mkdir -p "$out"
  {
    echo "# Written by build.sh; do not edit."
    echo "target_os=\"ios\""
    echo "target_cpu=\"$TARGET_CPU\""
    echo "target_environment=\"$env\""
    echo "ios_deployment_target=\"$IOS_DEPLOYMENT_TARGET\""
    common_gn_args
    if [ "$BUILD_TOOL" = ninja ]; then echo "use_siso=false"; fi
  } > "$out/args.gn"
  (cd "$SRC" && gn gen "$out")
  # Every arg must be one GN knows: a typo or a renamed arg would silently not apply.
  local args known name missing=
  args=$(cd "$SRC" && gn args "$out" --list --short)
  known=$(sed -e 's/ =.*$//' <<< "$args")
  for name in $(grep -v '^#' "$out/args.gn" | sed -e 's/=.*$//'); do
    grep -qx "$name" <<< "$known" || missing="$missing $name"
  done
  [ -z "$missing" ] || die "GN does not know these args:$missing (fix gn-args.txt)"
  # GN's own value ("name = value" lines), before the long build.
  grep -qx 'rtc_use_h265 = true' <<< "$args" ||
    die "GN reports $(grep '^rtc_use_h265 ' <<< "$args" || echo 'no rtc_use_h265'), not rtc_use_h265 = true"
  # The defines the SDK is compiled with; the smoke phase ships them as defines.txt.
  local defines=$STATE/defines-$env.txt
  rm -f "$defines"
  (cd "$SRC" && gn desc "$out" //sdk:peerconnectionfactory_base_objc defines) > "$defines.tmp" || {
    cat "$defines.tmp" >&2
    die "gn desc failed"
  }
  for name in $CONSUMER_DEFINES; do
    grep -qxF "$name" "$defines.tmp" || missing="$missing $name"
  done
  [ -z "$missing" ] || die "the SDK is compiled without these consumer defines:$missing"
  mv "$defines.tmp" "$defines"
}

phase_build() {
  local env=$1 out
  out=$(out_dir "$env")
  # The complete static library target and the ObjC framework (its link proves that
  # every symbol the SDK needs resolves).
  local targets="obj/libwebrtc.a framework_objc"
  if [ "$BUILD_TOOL" = siso ]; then
    (cd "$SRC" && SISO_LIMITS="local=$JOBS" third_party/siso/cipd/siso ninja -C "$out" $targets)
  else
    (cd "$SRC" && third_party/ninja/ninja -C "$out" -j "$JOBS" $targets)
  fi
}

phase_merge() {
  local env=$1 out stage tmp lib
  out=$(out_dir "$env")
  stage=$(stage_dir "$env")
  tmp=$WORK/tmp-$env
  lib=$stage/lib/libwebrtc.a
  rm -rf "$tmp" "$stage/lib" "$stage/frameworks.txt"
  mkdir -p "$tmp" "$stage/lib"
  [ -d "$out/obj/sdk" ] || die "no objects in $out/obj/sdk: run the build phase"

  # The system frameworks and libraries, from the linked SDK binary (GN's own list
  # stops at the bundle target).
  local bin=$out/WebRTC.framework/WebRTC
  [ -f "$bin" ] || die "no $bin: run the build phase"
  xcrun otool -L "$bin" | awk 'NR > 1 {print $1}' | while read -r dep; do
    case "$dep" in
      /System/Library/Frameworks/*.framework/*)
        dep=${dep#/System/Library/Frameworks/}
        echo "-framework ${dep%%.framework/*}" ;;
      /usr/lib/swift/*) ;;
      /usr/lib/lib*.dylib)
        dep=${dep#/usr/lib/lib}
        echo "-l${dep%%.*}" ;;
    esac
  done | LC_ALL=C sort -u > "$stage/frameworks.txt"
  grep -q '^-framework ' "$stage/frameworks.txt" || die "no system frameworks in otool -L $bin"
  echo "link flags: $(tr '\n' ' ' < "$stage/frameworks.txt")"

  if [ "$FREE_DISK" = 1 ]; then
    # Not part of the package: the full static library only forced compilation, the
    # framework only proved the link, resources/ is test media.
    rm -rf "$out/obj/libwebrtc.a" "$out/WebRTC.framework" "$out/WebRTC.framework.dSYM" "$SRC/resources"
  fi

  # rtc_rust=false (gn-args.txt): upstream does not link Rust into the static library yet.
  if [ -n "$(find "$out" \( -name '*.rlib' -o -name '*.rcgu.o' \) -type f | head -n 1)" ]; then
    die "Rust objects in $out: the static library has no place for them (rtc_rust must stay false)"
  fi
  # Ordinary archive members keep their DWARF; -ObjC (README) loads the SDK categories.
  find "$out/obj" -name '*.o' -type f -not -path "$out/obj/third_party/nasm/*" |
    LC_ALL=C sort > "$tmp/all.list"
  grep -qF "$out/obj/sdk/" "$tmp/all.list" || die "no SDK objects"

  xcrun libtool -static -no_warning_for_no_symbols -o "$lib" -filelist "$tmp/all.list"
  echo "libwebrtc.a: $(wc -l < "$tmp/all.list" | tr -d ' ') objects, $(du -h "$lib" | cut -f1)"

  # Duplicate strong definitions would break any consumer that links with -ObjC.
  local dups
  xcrun nm -g -U -m "$lib" > "$tmp/nm.txt"
  dups=$(awk '/ external / && !/ weak / {print $NF}' "$tmp/nm.txt" | LC_ALL=C sort | uniq -d)
  if [ -n "$dups" ]; then
    echo "$dups" | head -n 50 >&2
    die "libwebrtc.a defines $(echo "$dups" | wc -l | tr -d ' ') symbol(s) more than once"
  fi
  # Chromium's own libc++ would clash with the app's. No pipe into grep -q: when it finds
  # a match, nm can die of SIGPIPE, and with pipefail that counts as no match.
  xcrun nm -j "$lib" > "$tmp/names.txt"
  if grep -q '__Cr' "$tmp/names.txt"; then
    die "libwebrtc.a has Chromium libc++ (__Cr) symbols"
  fi
  awk '/ external / {print "defined: " $NF}' "$tmp/nm.txt" > "$tmp/symbols.txt"
  xcrun nm -A -u "$lib" | sed 's/^.*libwebrtc\.a://' >> "$tmp/symbols.txt"
  check_symbols "$tmp/symbols.txt"
  # A debug map or source path with an absolute path would leak the build machine's paths.
  local stabs
  stabs=$(xcrun nm -ap "$lib" | awk '($0 ~ / (OSO|SO|SOL) /) && $NF ~ /^\// {print $NF}' | head -n 5)
  [ -z "$stabs" ] || die "libwebrtc.a has absolute paths in debug entries: $stabs"

  local archs
  archs=$(xcrun lipo -info "$lib")
  case "$archs" in
    *"Non-fat file"*"architecture: $TARGET_CPU") ;;
    *) die "libwebrtc.a is not $TARGET_CPU only: $archs" ;;
  esac
  local build platform minos want first
  first=$(grep -m 1 -F "$out/obj/sdk/" "$tmp/all.list")
  build=$(build_version "$first")
  platform=${build% *}
  minos=${build#* }
  if [ "$env" = device ]; then want="2 IOS"; else want="7 IOSSIMULATOR"; fi
  case " $want " in *" $platform "*) ;; *) die "objects are for platform '$platform', not $env" ;; esac
  [ "$minos" = "$IOS_DEPLOYMENT_TARGET" ] || die "objects have minos $minos, not $IOS_DEPLOYMENT_TARGET"
  echo "platform $platform, minos $minos"

  rm -rf "$tmp"
  if [ "$FREE_DISK" = 1 ]; then
    find "$out" \( -name '*.o' -o -name '*.a' \) -type f -delete
  fi
}

# Copies a set of headers from src, keeping their paths.
copy_headers() {
  local dest=$1
  shift
  (
    cd "$SRC"
    find "$@" -type f \( -name '*.h' -o -name '*.inc' \) -not -path '*/.git/*' -print0
  ) | (cd "$SRC" && tar --null -T - -cf -) | (cd "$dest" && tar -xf -)
}

phase_headers() {
  local env=$1 out inc
  out=$(out_dir "$env")
  inc=$(stage_dir "$env")/include
  rm -rf "$inc"
  mkdir -p "$inc"
  local dirs= d
  for d in api audio call common_audio common_video experiments logging media modules \
    net p2p pc rtc_base sdk/objc sdk/media_constraints.h stats system_wrappers video; do
    if [ -e "$SRC/$d" ]; then dirs="$dirs $d"; fi
  done
  # shellcheck disable=SC2086 # word splitting intended
  copy_headers "$inc" $dirs
  copy_headers "$inc" build/build_config.h build/buildflag.h
  # Third-party headers that the public WebRTC headers include.
  local tp=
  for d in third_party/abseil-cpp/absl third_party/boringssl/src/include \
    third_party/libyuv/include third_party/libsrtp/include third_party/libsrtp/crypto/include \
    third_party/opus/src/include third_party/libvpx/source/libvpx/vpx; do
    if [ -d "$SRC/$d" ]; then tp="$tp $d"; fi
  done
  # shellcheck disable=SC2086 # word splitting intended
  copy_headers "$inc" $tp
  # Headers generated by the build (build flags and the like), at their include paths.
  if [ -d "$out/gen" ]; then
    (cd "$out/gen" && find . -type f -name '*.h' -print0 | tar --null -T - -cf -) | (cd "$inc" && tar -xf -)
  fi
  echo "include/: $(find "$inc" -type f | wc -l | tr -d ' ') files, $(du -sh "$inc" | cut -f1)"
}

phase_licenses() {
  local env=$1 out stage
  out=$(out_dir "$env")
  stage=$(stage_dir "$env")
  rm -rf "$stage/licenses" "$stage/LICENSE.md"
  mkdir -p "$stage/licenses"
  # libwebrtc's own generator: one file with the license of every library linked in.
  (cd "$SRC" && vpython3 tools_webrtc/libs/generate_licenses.py \
    --target //:webrtc --target //sdk:framework_objc "$stage" "$out")
  [ -s "$stage/LICENSE.md" ] || die "generate_licenses.py wrote no LICENSE.md"
  cp "$SRC/LICENSE" "$stage/licenses/webrtc-LICENSE"
  # This repository's license: the build scripts and the patches written for it.
  cp "$ROOT/LICENSE" "$stage/licenses/webrtc-ios-build-LICENSE"
  [ ! -f "$SRC/PATENTS" ] || cp "$SRC/PATENTS" "$stage/licenses/webrtc-PATENTS"
  # Each patch with its header (purpose, origin, license), and the fetched one's LICENSE
  # and NOTICE.
  rm -rf "$stage/patches"
  mkdir -p "$stage/patches"
  cp "$STATE"/applied/*.patch "$stage/patches/"
  local f
  for f in "$FETCHED"/*.LICENSE "$FETCHED"/*.NOTICE; do
    [ -f "$f" ] && cp "$f" "$stage/licenses/$(basename "${f%.*}")-patch-${f##*.}"
  done
  for f in "$ROOT"/patches/*.source; do
    [ -f "$f" ] && cp "$f" "$stage/patches/"
  done
  return 0
}

# Compiles and links one Objective-C++ file against the staged include/ and lib/ with
# the README's settings, as a consumer would.
phase_smoke() {
  local env=$1 out stage sdk inc tmp target cxx_std
  out=$(out_dir "$env")
  stage=$(stage_dir "$env")
  sdk=$(sdk_for "$env")
  inc=$stage/include
  tmp=$WORK/smoke-$env
  [ -f "$stage/lib/libwebrtc.a" ] || die "no libwebrtc.a: run the merge phase"
  [ -d "$inc" ] || die "no include/: run the headers phase"
  [ -s "$stage/frameworks.txt" ] || die "no frameworks.txt: run the merge phase"

  [ -s "$STATE/defines-$env.txt" ] || die "no defines: run the gn phase"
  cp "$STATE/defines-$env.txt" "$stage/defines.txt"
  cxx_std=$(cd "$SRC" && gn desc "$out" //sdk:peerconnectionfactory_base_objc cflags_cc |
    grep -E '^-std=' | tail -n 1 || true)
  [ -n "$cxx_std" ] || die "gn desc gave no -std= for the SDK"
  echo "$cxx_std" > "$STATE/cxx_std-$env"

  target="$TARGET_CPU-apple-ios$IOS_DEPLOYMENT_TARGET"
  [ "$env" = device ] || target="$target-simulator"
  local list defs=() links=() d
  # shellcheck disable=SC2207 # one flag per word
  links=($(cat "$stage/frameworks.txt"))

  rm -rf "$tmp"
  mkdir -p "$tmp"
  cat > "$tmp/smoke.mm" <<'EOF_SMOKE'
#import <Foundation/Foundation.h>

#include <cstdint>
#include <memory>
#include <vector>

#include "absl/strings/string_view.h"
#include "api/frame_transformer_interface.h"
#include "api/make_ref_counted.h"
#include "api/media_stream_interface.h"
#include "api/notifier.h"
#include "api/peer_connection_interface.h"
#include "api/rtp_parameters.h"
#include "api/video/resolution.h"
#include "api/video/video_codec_type.h"
#include "api/video_codecs/h265_profile_tier_level.h"
#include "common_video/h265/h265_bitstream_parser.h"
#include "common_video/h265/h265_common.h"
#include "media/base/sdp_video_format_utils.h"
#include "modules/video_coding/utility/qp_parser.h"
#include <openssl/aead.h>
#import "sdk/objc/api/peerconnection/RTCPeerConnectionFactory+Native.h"
#import "sdk/objc/api/peerconnection/RTCPeerConnectionFactory.h"
#import "sdk/objc/api/peerconnection/RTCRtpSender+Private.h"
#import "sdk/objc/components/video_codec/RTCDefaultVideoEncoderFactory.h"
#include "sdk/objc/native/api/video_encoder_factory.h"

#ifndef RTC_ENABLE_H265
#error "RTC_ENABLE_H265 is not defined"
#endif

// The H.265 parsers, the SDP helpers, and QpParser, whose layout RTC_ENABLE_H265 changes.
static bool UseH265() {
  static const uint8_t kVps[] = {0, 0, 0, 1, 0x40, 0x01};
  const std::vector<webrtc::H265::NaluIndex> nalus = webrtc::H265::FindNaluIndices(kVps);
  webrtc::H265BitstreamParser parser;
  parser.ParseBitstream(kVps);
  webrtc::QpParser qp_parser;
  webrtc::CodecParameterMap params;
  webrtc::CodecParameterMap answer;
  params["level-id"] = "120";
  webrtc::H265GenerateProfileTierLevelForAnswer(params, params, &answer);
  return nalus.size() == 1 && webrtc::H265::ParseNaluType(kVps[4]) == webrtc::H265::kVps &&
         !parser.GetLastSliceQp().has_value() &&
         !qp_parser.Parse(webrtc::kVideoCodecH265, 0, kVps, sizeof(kVps)).has_value() &&
         webrtc::ParseSdpForH265ProfileTierLevel(answer).has_value() &&
         webrtc::GetSupportedH265Level(webrtc::Resolution{1280, 720}, 30.0f).has_value();
}

// Patch 0005: an audio source that delivers its own audio.
class OwnAudioSource : public webrtc::Notifier<webrtc::AudioSourceInterface> {
 public:
  SourceState state() const override { return kLive; }
  bool remote() const override { return false; }
  bool delivers_own_audio() const override { return true; }
};

int main() {
  @autoreleasepool {
    webrtc::scoped_refptr<webrtc::AudioSourceInterface> own_audio =
        webrtc::make_ref_counted<OwnAudioSource>();
    RTC_OBJC_TYPE(RTCPeerConnectionFactory) *factory =
        [[RTC_OBJC_TYPE(RTCPeerConnectionFactory) alloc] init];
    std::unique_ptr<webrtc::VideoEncoderFactory> encoders = webrtc::ObjCToNativeVideoEncoderFactory(
        [[RTC_OBJC_TYPE(RTCDefaultVideoEncoderFactory) alloc] init]);
    absl::string_view name = "smoke";
    const EVP_AEAD *aead = EVP_aead_aes_128_gcm();
    return factory != nil && encoders != nullptr && !name.empty() && aead != nullptr && UseH265() &&
                   own_audio->delivers_own_audio()
               ? 0
               : 1;
  }
}
EOF_SMOKE
  # shellcheck disable=SC2086 # one define per word
  printf '%s\n' $CONSUMER_DEFINES > "$tmp/consumer-defines.txt"
  for list in "$tmp/consumer-defines.txt" "$stage/defines.txt"; do
    defs=()
    while read -r d; do
      if [ -n "$d" ]; then defs+=("-D$d"); fi
    done < "$list"
    xcrun --sdk "$sdk" clang++ -target "$target" "$cxx_std" -stdlib=libc++ -fobjc-arc \
      "${defs[@]}" \
      -I "$inc" -I "$inc/sdk/objc" -I "$inc/sdk/objc/base" \
      -I "$inc/third_party/abseil-cpp" -I "$inc/third_party/boringssl/src/include" \
      -I "$inc/third_party/libyuv/include" \
      "$tmp/smoke.mm" -L "$stage/lib" -lwebrtc -Wl,-ObjC "${links[@]}" -o "$tmp/smoke"
    xcrun nm -j "$tmp/smoke" > "$tmp/smoke-names.txt"
    if grep -q '__Cr' "$tmp/smoke-names.txt"; then
      die "the smoke binary has Chromium libc++ (__Cr) symbols"
    fi
    echo "smoke: compiled and linked for $target ($cxx_std) with ${list##*/}"
  done
  rm -rf "$tmp"
}

phase_package() {
  local env=$1 out stage name sdk
  out=$(out_dir "$env")
  stage=$(stage_dir "$env")
  name=$(stage_name "$env")
  sdk=$(sdk_for "$env")
  [ -f "$stage/lib/libwebrtc.a" ] || die "no libwebrtc.a: run the merge phase"
  [ -d "$stage/include" ] || die "no include/: run the headers phase"
  [ -s "$stage/LICENSE.md" ] || die "no LICENSE.md: run the licenses phase"

  [ -s "$stage/defines.txt" ] && [ -s "$STATE/cxx_std-$env" ] || die "run the smoke phase"
  cp "$out/args.gn" "$stage/args.gn"
  local cxx_std
  cxx_std=$(cat "$STATE/cxx_std-$env")
  [ -n "$cxx_std" ] || die "no C++ standard recorded"
  local clang=$SRC/third_party/llvm-build/Release+Asserts/bin/clang

  local release=
  [ -z "$REVISION" ] || release="m$WEBRTC_MILESTONE.$WEBRTC_BRANCH_NUMBER.$REVISION"
  local builder=local
  if [ -n "${GITHUB_RUN_ID:-}" ]; then
    builder="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/$GITHUB_RUN_ID"
  fi

  M_NAME=$name M_RELEASE=$release M_ENV=$env M_CPU=$TARGET_CPU \
  M_REPO=$WEBRTC_REPOSITORY M_BRANCH=$WEBRTC_BRANCH M_COMMIT=$WEBRTC_COMMIT \
  M_MILESTONE=$WEBRTC_MILESTONE M_DEPOT_TOOLS=$DEPOT_TOOLS_COMMIT \
  M_DEPLOYMENT=$IOS_DEPLOYMENT_TARGET M_PATCHES=$STATE/patches.tsv \
  M_ARGS=$stage/args.gn M_DEFINES=$stage/defines.txt M_FRAMEWORKS=$stage/frameworks.txt \
  M_XCODE="$(xcodebuild -version | tr '\n' ' ' | sed 's/ *$//')" \
  M_SDK="$sdk $(xcrun --sdk "$sdk" --show-sdk-version) ($(xcrun --sdk "$sdk" --show-sdk-build-version))" \
  M_MACOS="$(sw_vers -productVersion) ($(sw_vers -buildVersion))" \
  M_CLANG="$([ -x "$clang" ] && "$clang" --version | head -n 1 || echo unknown)" \
  M_CXX_STD=$cxx_std M_BUILD_TOOL=$BUILD_TOOL M_BUILDER=$builder \
  M_LIB_SHA=$(sha256 "$stage/lib/libwebrtc.a") \
  M_LIB_BYTES=$(stat -f %z "$stage/lib/libwebrtc.a") \
    python3 -I "$ROOT/scripts/write-manifest.py" > "$stage/manifest.json"

  local zip=$DIST/$name.zip
  rm -f "$zip"
  (cd "$WORK/stage" && zip -qry -X "$zip" "$name")
  cp "$stage/manifest.json" "$DIST/$name.manifest.json"
  (cd "$DIST" && shasum -a 256 "$name.zip" > "$name.zip.sha256")
  echo "$(cat "$DIST/$name.zip.sha256"), $(du -h "$zip" | cut -f1)"
  if [ "$FREE_DISK" = 1 ]; then
    rm -rf "$out" "$stage"
  fi
}

# ---- driver ----------------------------------------------------------------------

PATCH_KEY="$WEBRTC_COMMIT $(files_digest 'patches/*')"
BUILD_KEY="$(files_digest VERSION gn-args.txt build.sh LICENSE 'patches/*' 'scripts/*') $BUILD_TOOL"
FORCE=0

# What a phase's result depends on; a changed key reruns the phase.
phase_key() {
  case "$1" in
    depot_tools) echo "$DEPOT_TOOLS_COMMIT" ;;
    sync) echo "$WEBRTC_COMMIT $DEPOT_TOOLS_COMMIT" ;;
    patch) echo "$PATCH_KEY" ;;
    *) echo "$BUILD_KEY" ;;
  esac
}

# Runs one phase unless its stamp matches; once a phase runs, all later ones do too.
run_phase() {
  local phase=$1 env=${2:-} stamp key label
  label=$phase${env:+ ($env)}
  stamp=$STATE/$phase${env:+-$env}.done
  key=$(phase_key "$phase")
  if [ "$phase" = "$FROM" ]; then FORCE=1; fi
  if [ -n "$ONLY" ] && [ "$phase" != "$ONLY" ]; then
    return 0
  fi
  if [ "$FORCE" = 0 ] && [ -z "$ONLY" ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$key" ]; then
    log "$label: done, skipping"
    return 0
  fi
  log "$label"
  local started=$SECONDS
  rm -f "$stamp"
  "phase_$phase" ${env:+"$env"}
  echo "$key" > "$stamp"
  if [ -z "$ONLY" ]; then FORCE=1; fi
  echo "--- $label took $((SECONDS - started)) s"
  disk_report "$label"
}

disk_report start
log tools
phase_tools
if [ "$FROM" = tools ]; then FORCE=1; fi
for p in $SHARED_PHASES; do
  if [ "$p" != tools ]; then run_phase "$p"; fi
done
SHARED_FORCE=$FORCE
for env in $ENVS; do
  FORCE=$SHARED_FORCE
  for p in $ENV_PHASES; do
    run_phase "$p" "$env"
  done
done
log "done: $(ls "$DIST"/*.zip 2>/dev/null | tr '\n' ' ')"
