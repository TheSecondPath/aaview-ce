#!/usr/bin/env bash
# Builds aarecvd inside Docker and, on request, runs the desk tests. The build images are
# veloaa-aarecvd-build:<arch>-<debian> (docker/Dockerfile.build), layered on the aasdk build images
# veloaa-aasdk-build:<arch>-<debian> (docker/aasdk/Dockerfile, aasdk at a fixed commit in /opt/aasdk). Both are made
# here when they are missing. Results go to pi/aarecvd/out/, which is not in git.
# DEBIAN (default bookworm) is the Debian release built on. The Pi binary then needs at most that release's glibc
# (bookworm: 2.36) and so runs on Raspberry Pi OS bookworm and on later ones such as trixie.
#
#   ./build.sh                 amd64 (for the desk tests) and the static arm64 binary for the Pi
#   ./build.sh amd64           out/aarecvd-amd64, dynamic, runs inside veloaa-aarecvd-build:amd64-<debian>
#   ./build.sh arm64           out/aarecvd-arm64, static but for glibc (at most GLIBC_MAX) and libsystemd
#   ./build.sh test            builds amd64, then runs test/aarecvd_selftest.py (the session) in the amd64 image
#   ./build.sh bttest          builds amd64, then runs test/aarecvd_bt_selftest.py (--bt-only against a pretend
#                              BlueZ on a private D-Bus) in the amd64 image
#   ./build.sh settingstest    builds amd64, then runs test/aarecvd_settings_test.py (veloaa.txt, --show-settings,
#                              --quit-aaview) in the amd64 image
#   ./build.sh shtest          builds amd64, then runs pi's test_aa_ap.sh and test_install.sh with it (they read
#                              the settings through aarecvd) in the amd64 image
#   ./build.sh alltest         all four tests
#   ./build.sh aasdk           make the aasdk images again (amd64 and arm64), then the aarecvd images on top of them
#
# Making a build image the first time needs the network for Debian packages and aasdk's source from GitHub. From
# nothing, amd64 takes about 5 minutes and arm64, under qemu, about an hour and a half. After that an arm64 build
# takes a few minutes.
#
# Works from Git Bash on Windows (path conversion is turned off below) or any Linux host with Docker.
set -euo pipefail
export MSYS_NO_PATHCONV=1
HERE="$(cd "$(dirname "$0")" && pwd)"
PI="$(cd "$HERE/.." && pwd)"            # pi, mounted as /work; the tests read veloaa.txt.example there
mkdir -p "$HERE/out"
JOBS="${JOBS:-8}"
DEBIAN="${DEBIAN:-bookworm}"
GLIBC_MAX="${GLIBC_MAX:-2.36}"          # the newest glibc symbol version the Pi binary may need (bookworm's)

aasdk_image() {   # arch [again]: make veloaa-aasdk-build:<arch>-<debian> if it is missing, or always with "again"
  local arch=$1 again=${2:-}
  if [ -n "$again" ] || ! docker image inspect "veloaa-aasdk-build:$arch-$DEBIAN" > /dev/null 2>&1; then
    (cd "$HERE/docker/aasdk" && docker build --platform "linux/$arch" --build-arg "JOBS=$JOBS" \
                                             --build-arg "DEBIAN_TAG=$DEBIAN" --target build \
                                             -t "veloaa-aasdk-build:$arch-$DEBIAN" .)
  fi
}

image() {   # arch: make veloaa-aarecvd-build:<arch>-<debian> if it is missing
  local arch=$1
  aasdk_image "$arch"
  docker image inspect "veloaa-aarecvd-build:$arch-$DEBIAN" > /dev/null 2>&1 ||
    (cd "$HERE" && docker build --platform "linux/$arch" --build-arg "TAG=$arch-$DEBIAN" \
                                -t "veloaa-aarecvd-build:$arch-$DEBIAN" \
                                -f docker/Dockerfile.build docker)   # relative paths: Docker on Windows can't read /c/...
}

build() {   # arch static
  local arch=$1 static=$2 b=/work/aarecvd/out/build-$1-$DEBIAN
  image "$arch"
  docker run --rm --platform "linux/$arch" -v "$PI:/work" "veloaa-aarecvd-build:$arch-$DEBIAN" bash -c "
    set -e
    cmake -S /work/aarecvd -B $b -G Ninja -DCMAKE_BUILD_TYPE=Release -DAARECVD_STATIC=$static > /dev/null
    cmake --build $b --parallel $JOBS
    cp $b/aarecvd /work/aarecvd/out/aarecvd-$arch
    echo; file /work/aarecvd/out/aarecvd-$arch; ls -l /work/aarecvd/out/aarecvd-$arch
    echo needs:; readelf -d /work/aarecvd/out/aarecvd-$arch | awk '/NEEDED/{print \"   \", \$5}'"
  [ "$static" = ON ] && glibc_check "$arch"
  return 0
}

# The Pi binary must not need a newer glibc than GLIBC_MAX, or it fails to start on that Raspberry Pi OS
# ("GLIBC_2.38 not found"). Building on a newer Debian than bookworm is how that would happen.
glibc_check() {   # arch
  local arch=$1 g
  g=$(docker run --rm --platform "linux/$arch" -v "$PI:/work" "veloaa-aarecvd-build:$arch-$DEBIAN" \
        sh -c "objdump -T /work/aarecvd/out/aarecvd-$arch | grep -o 'GLIBC_[0-9.]*' | sort -Vu | tail -1")
  echo "newest glibc needed: $g (at most GLIBC_$GLIBC_MAX)"
  if [ "$(printf '%s\n' "$g" "GLIBC_$GLIBC_MAX" | sort -V | tail -1)" != "GLIBC_$GLIBC_MAX" ]; then
    echo "aarecvd-$arch needs $g, newer than GLIBC_$GLIBC_MAX" >&2
    exit 1
  fi
}

run_test() {   # test script
  docker run --rm --platform linux/amd64 -v "$PI:/work" "veloaa-aarecvd-build:amd64-$DEBIAN" \
    python3 "/work/aarecvd/test/$1" /work/aarecvd/out/aarecvd-amd64 ${SELFTEST_ARGS:-}
}

run_shtest() {
  docker run --rm --platform linux/amd64 -v "$PI:/work" -e VELOAA_AARECVD=/work/aarecvd/out/aarecvd-amd64 \
    "veloaa-aarecvd-build:amd64-$DEBIAN" sh -c 'cd /work && sh test_aa_ap.sh && sh test_install.sh'
}

[ $# -eq 0 ] && set -- amd64 arm64
for what in "$@"; do
  case "$what" in
    amd64) build amd64 OFF ;;
    arm64) build arm64 ON ;;
    test) build amd64 OFF; run_test aarecvd_selftest.py ;;
    bttest) build amd64 OFF; run_test aarecvd_bt_selftest.py ;;
    settingstest) build amd64 OFF; run_test aarecvd_settings_test.py ;;
    shtest) build amd64 OFF; run_shtest ;;
    alltest) build amd64 OFF; run_test aarecvd_settings_test.py; run_shtest; run_test aarecvd_selftest.py
             run_test aarecvd_bt_selftest.py ;;
    aasdk) for a in amd64 arm64; do
             aasdk_image "$a" again
             # the aarecvd image is made again on top of the new aasdk image
             docker image rm "veloaa-aarecvd-build:$a-$DEBIAN" > /dev/null 2>&1 || true
             image "$a"
           done ;;
    *) echo "usage: $0 [amd64] [arm64] [test] [bttest] [settingstest] [shtest] [alltest] [aasdk]" >&2; exit 2 ;;
  esac
done
