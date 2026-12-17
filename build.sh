#!/usr/bin/env bash
set -euo pipefail

Usage() {
  cat <<'EOF'
SmartStreamSlicer all-in-one build script (POSIX).

  ./build.sh [-static] [--smoke] [--ragel <path>] [--boost-root <dir>]
             [--build-dir <dir>] [-j <n>]

  -static      Link bundled libraries statically (default: shared build).
  --smoke      Run the test suite (tests/smoke.sh) against the new binary.
  --ragel      Path to ragel if it is not on PATH.
  --boost-root Use an existing Boost install instead of downloading one. It is
               verified to be exactly Boost 1.84 (boost/version.hpp check).
  --build-dir  Output directory (default: build_linux for -static,
               build_linux_shared otherwise). It is removed and
               recreated, so each run is a clean build.
  -j           Number of parallel jobs (default: machine maximum, i.e. all cores).

The script ensures prerequisites (git, CMake 3.18+, a C/C++ compiler, make/ninja,
ragel, curl/wget, tar, Boost 1.84 headers) are present - installing or
downloading and hash-verifying what is missing - then drives the CMake build.
Downloads (Boost) go to a temp-dir cache (override: SSS_CACHE), so reboots clean
them up automatically and each run re-verifies what it uses.
EOF
  exit 0
}

STATIC=OFF
DO_SMOKE=0
RAGEL_PATH=""
BOOST_ROOT_DIR=""
BUILD_DIR=""
JOBS=""

while (($#)); do
  case "$1" in
    -static) STATIC=ON; shift ;;
    --smoke) DO_SMOKE=1; shift ;;
    --ragel) RAGEL_PATH="$2"; shift 2 ;;
    -ragel) RAGEL_PATH="$2"; shift 2 ;;
    --boost-root) BOOST_ROOT_DIR="$2"; shift 2 ;;
    --build-dir) BUILD_DIR="$2"; shift 2 ;;
    -j) JOBS="$2"; shift 2 ;;
    -j*) JOBS="${1#-j}"; shift ;;
    -h|--help|-help) Usage ;;
    *) echo "unknown option: $1"; Usage ;;
  esac
done

# Flavor-specific defaults keep Linux builds out of Windows' build/ dir:
# static -> build_linux, shared -> build_linux_shared.
if [ -z "$BUILD_DIR" ]; then
  BUILD_DIR="build_linux"
  if [ "$STATIC" = OFF ]; then BUILD_DIR="build_linux_shared"; fi
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

fail() { echo "error: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
log() { echo "[*] $*"; }
ok() { echo "[ok] $*"; }
warn() { echo "[!!] $*" >&2; }

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if have sudo; then SUDO="sudo"; fi
fi

pkg_install() {
  # Best-effort package install across common distros.
  if have apt-get; then
    $SUDO apt-get update -y >/dev/null 2>&1 || true
    $SUDO apt-get install -y "$@" >/dev/null
  elif have dnf; then
    $SUDO dnf install -y "$@"
  elif have yum; then
    $SUDO yum install -y "$@"
  elif have pacman; then
    $SUDO pacman -S --noconfirm --needed "$@"
  elif have zypper; then
    $SUDO zypper --non-interactive install "$@"
  elif have apk; then
    $SUDO apk add --no-cache "$@"
  elif have brew; then
    brew install "$@"
  else
    return 1
  fi
}

ensure_tool() {
  local cmd="$1"; shift
  local label="$1"; shift
  if have "$cmd"; then return 0; fi
  log "$label not found; attempting to install ($*)..."
  pkg_install "$@" || true
  have "$cmd"
}

log "SmartStreamSlicer all-in-one build (POSIX)"

# --- Base tools -------------------------------------------------------------
if ! have git; then
  ensure_tool git "git" git || fail "git is required to fetch vendored submodules (fastcdc, vectorscan). Install git and retry."
fi

# C/C++ toolchain
if ! have g++ || ! have gcc; then
  log "C/C++ compiler not found; attempting to install build toolchain..."
  pkg_install build-essential g++ gcc || pkg_install gcc gcc-c++ make || pkg_install base-devel || true
fi
have g++ || fail "g++ not found. Install a C++ toolchain (e.g. sudo apt-get install build-essential)."
have gcc || fail "gcc not found. Install a C toolchain (e.g. sudo apt-get install build-essential)."

# make/ninja (cmake generator backend)
if ! have ninja && ! have make; then
  ensure_tool make "make" make build-essential || true
fi
if ! have ninja && ! have make; then
  fail "need 'make' or 'ninja' for the CMake generator. Install one (e.g. sudo apt-get install make)."
fi

# curl/wget/tar for boost download
if ! have curl && ! have wget; then
  ensure_tool curl "curl/wget" curl wget || fail "need curl or wget to download Boost headers."
fi
have tar || ensure_tool tar "tar" tar || fail "tar is required to extract Boost headers."

# --- CMake (>= 3.18) --------------------------------------------------------
need_cmake_install=0
if ! have cmake; then
  need_cmake_install=1
else
  CMAKE_VER="$(cmake --version | head -1)"
  if [[ "$CMAKE_VER" =~ cmake\ version\ ([0-9]+)\.([0-9]+) ]]; then
    CMAKE_MAJOR="${BASH_REMATCH[1]}"
    CMAKE_MINOR="${BASH_REMATCH[2]}"
    if (( CMAKE_MAJOR < 3 )) || (( CMAKE_MAJOR == 3 && CMAKE_MINOR < 18 )); then
      warn "cmake $CMAKE_MAJOR.$CMAKE_MINOR is too old (need 3.18+); attempting to install a newer one..."
      need_cmake_install=1
    fi
  else
    need_cmake_install=1
  fi
fi

if [ "$need_cmake_install" = 1 ]; then
  log "installing cmake..."
  pkg_install cmake || true
  # If distro cmake is still too old/missing, try pip (user install) as a fallback.
  if ! have cmake; then
    if have python3; then
      log "installing cmake via pip (user)..."
      python3 -m pip install --user --upgrade cmake >/dev/null 2>&1 || true
      export PATH="$HOME/.local/bin:$PATH"
    elif have pip3; then
      pip3 install --user --upgrade cmake >/dev/null 2>&1 || true
      export PATH="$HOME/.local/bin:$PATH"
    fi
  fi
fi

have cmake || fail "cmake not found. Install CMake 3.18+ (e.g. sudo apt-get install cmake)."
CMAKE_VER="$(cmake --version | head -1)"
if [[ ! "$CMAKE_VER" =~ cmake\ version\ ([0-9]+)\.([0-9]+) ]]; then
  fail "unexpected cmake output: $CMAKE_VER"
fi
CMAKE_MAJOR="${BASH_REMATCH[1]}"
CMAKE_MINOR="${BASH_REMATCH[2]}"
if (( CMAKE_MAJOR < 3 )) || (( CMAKE_MAJOR == 3 && CMAKE_MINOR < 18 )); then
  fail "cmake $CMAKE_MAJOR.$CMAKE_MINOR is too old; need 3.18+. Install a newer cmake (e.g. pip install --user cmake) and retry."
fi
ok "cmake $CMAKE_MAJOR.$CMAKE_MINOR"

# --- Submodules -------------------------------------------------------------
log "initializing submodules (shallow, non-recursive)..."
git submodule update --init --depth 1
git -C "$REPO_ROOT/thirdparty/vectorscan" submodule update --init --depth 1

# --- Ragel ------------------------------------------------------------------
if [ -n "$RAGEL_PATH" ]; then
  :
elif have ragel; then
  RAGEL_PATH="$(command -v ragel)"
else
  log "ragel not on PATH; attempting to install it..."
  pkg_install ragel || true
  have ragel || fail "ragel still missing. Install it or pass --ragel <path> (e.g. sudo apt-get install ragel)."
  RAGEL_PATH="$(command -v ragel)"
fi
"$RAGEL_PATH" -v >/dev/null 2>&1 || fail "ragel at '$RAGEL_PATH' failed to run."
ok "ragel: $RAGEL_PATH"

# --- Boost 1.84 headers (hash-verified) -------------------------------------
CACHE_DIR="${SSS_CACHE:-${TMPDIR:-/tmp}/smartstreamslicer}"
LEGACY_CACHE="$HOME/.cache/smartstreamslicer"
if [ "$CACHE_DIR" != "$LEGACY_CACHE" ] && [ -d "$LEGACY_CACHE" ]; then
  log "removing legacy cache dir $LEGACY_CACHE (cache now lives in the OS temp dir)..."
  rm -rf "$LEGACY_CACHE"
fi
BOOST_TGZ="$CACHE_DIR/boost_1_84_0.tar.gz"
BOOST_SHA256="a5800f405508f5df8114558ca9855d2640a2de8f0445f051fa1c7c3383045724"
BOOST_URL="https://archives.boost.io/release/1.84.0/source/boost_1_84_0.tar.gz"
BOOST_DIR="$CACHE_DIR/boost_1_84_0"
BOOST_ARGS=()

hashtest() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'
  elif have shasum; then shasum -a 256 "$1" | awk '{print $1}'
  elif have openssl; then openssl dgst -sha256 "$1" | awk '{print $NF}'
  else fail "need sha256sum/shasum/openssl to verify Boost download."
  fi
}

if [ -n "$BOOST_ROOT_DIR" ]; then
  BOOST_ROOT_DIR="$(cd "$BOOST_ROOT_DIR" && pwd)"
  [ -f "$BOOST_ROOT_DIR/boost/version.hpp" ] || fail "BOOST_ROOT '$BOOST_ROOT_DIR' has no boost/version.hpp."
  grep -q 'BOOST_VERSION 108400' "$BOOST_ROOT_DIR/boost/version.hpp" || fail "BOOST_ROOT '$BOOST_ROOT_DIR' is not Boost 1.84 (expected BOOST_VERSION 108400)."
  ok "boost: using $BOOST_ROOT_DIR"
  BOOST_ARGS+=("-DBOOST_ROOT=$BOOST_ROOT_DIR")
else
  mkdir -p "$CACHE_DIR"
  if [ ! -f "$BOOST_DIR/boost/version.hpp" ]; then
    if [ -f "$BOOST_TGZ" ]; then
      if [ "$(hashtest "$BOOST_TGZ")" = "$BOOST_SHA256" ]; then
        ok "boost: cached tarball verified (SHA256 $BOOST_SHA256)"
      else
        log "cached boost tarball SHA256 mismatch; re-downloading..."
        rm -f "$BOOST_TGZ"
      fi
    fi
    if [ ! -f "$BOOST_TGZ" ]; then
      log "downloading boost 1.84.0 headers..."
      if have curl; then
        curl -fSL -o "$BOOST_TGZ" "$BOOST_URL"
      elif have wget; then
        wget -O "$BOOST_TGZ" "$BOOST_URL"
      else
        fail "need curl or wget to download boost."
      fi
      [ "$(hashtest "$BOOST_TGZ")" = "$BOOST_SHA256" ] || fail "downloaded boost tarball SHA256 mismatch."
    fi
    rm -rf "$BOOST_DIR" 2>/dev/null || true
    log "extracting boost headers into $CACHE_DIR..."
    tar -xzf "$BOOST_TGZ" -C "$CACHE_DIR"
    [ -f "$BOOST_DIR/boost/version.hpp" ] || fail "boost extraction produced no boost/version.hpp."
  fi
  ok "boost: headers in $BOOST_DIR"
  BOOST_ARGS+=("-DBOOST_ROOT=$BOOST_DIR")
fi

[ -e "$BUILD_DIR" ] && rm -rf "$BUILD_DIR"

GENERATOR="Unix Makefiles"
if have ninja; then GENERATOR="Ninja"; fi

if [ -z "$JOBS" ]; then
  if have nproc; then
    JOBS="$(nproc)"
  elif have getconf; then
    JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
  elif have sysctl; then
    JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 1)"
  else
    JOBS=1
  fi
fi

log "configuring (SSS_STATIC=$STATIC) via cmake..."
cmake -S "$REPO_ROOT" -B "$BUILD_DIR" -G "$GENERATOR" \
  -DCMAKE_BUILD_TYPE=Release "-DSSS_STATIC=$STATIC" "-DRAGEL=$RAGEL_PATH" \
  -Wno-dev \
  "${BOOST_ARGS[@]}"

log "building (parallel jobs: $JOBS)..."
cmake --build "$BUILD_DIR" -j "$JOBS"

BIN="$BUILD_DIR/sss"
[ -x "$BIN" ] || fail "expected binary not found: $BIN"
log "binary:"
"$BIN" --version

if [ "$DO_SMOKE" = 1 ]; then
  WD="$(mktemp -d)"
  log "running smoke tests..."
  SMOKE_MANIFEST_DIR="$WD" bash "$REPO_ROOT/tests/smoke.sh" "$BIN" "$WD"
fi

echo "OK: $BIN"