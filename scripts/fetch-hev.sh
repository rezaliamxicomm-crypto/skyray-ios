#!/usr/bin/env bash
# Builds HevSocks5Tunnel.xcframework (iPhone arm64 + simulator arm64) from the hev-socks5-tunnel source release
# pinned in Vendor/hev.lock (sha256 verified) into Packages/SkyRayHev/Vendor/. The same recipe as upstream's
# build-apple.sh, minus the macOS and tvOS slices. Needs Xcode. Idempotent: a matching .tag skips the build.
set -euo pipefail
cd "$(dirname "$0")/.."
TAG=$(sed -n 's/^tag=//p' Vendor/hev.lock); ASSET=$(sed -n 's/^asset=//p' Vendor/hev.lock); SHA=$(sed -n 's/^sha256=//p' Vendor/hev.lock)
DEST=Packages/SkyRayHev/Vendor
# The stamp carries this script's own hash and the payload patch's: a change to the recipe (the lwIP buffer patch, the
# flags, the counters) rebuilds.
STAMP="$TAG-$(cat "$0" Vendor/hev-payload-stats.patch | shasum -a 256 | cut -c1-12)"
if [ -f "$DEST/HevSocks5Tunnel.xcframework/Info.plist" ] && [ "$(cat "$DEST/.tag" 2>/dev/null || true)" = "$STAMP" ]; then
  echo "hev-socks5-tunnel $TAG already in place"; exit 0
fi
mkdir -p "$DEST" build
TARBALL="build/$ASSET"
[ -f "$TARBALL" ] || curl -fsSL -o "$TARBALL" "https://github.com/heiher/hev-socks5-tunnel/releases/download/$TAG/$ASSET"
echo "$SHA  $TARBALL" | shasum -a 256 -c -
rm -rf build/hev-src && mkdir -p build/hev-src
tar -xJf "$TARBALL" -C build/hev-src --strip-components=1
pushd build/hev-src >/dev/null
# SkyRay (3.1.1): the tunnel counts its sessions' payload — what the apps sent and what came back for them, TCP and UDP
# apart (hev_socks5_tunnel_stats_payload, HevTunnel.payload) — beside its packet counters, which also count this stack's own
# TCP answers and so cannot tell a line that carries nothing. The patch is made against this very release (the tarball is
# pinned by its hash): it applies with no fuzz or the build stops.
patch -p1 -s -F0 < ../../Vendor/hev-payload-stats.patch
grep -q 'hev_socks5_tunnel_stats_payload' src/hev-main.h || { echo "the payload counters are not in the header"; exit 1; }
grep -q 'hev_socks5_tunnel_stats_payload_add (0, 0, s)' src/hev-socks5-session-tcp.c || { echo "the payload counters are not in the TCP session"; exit 1; }
# lwIP buffers as shipped are 64 KiB each way per TCP session (TCP_MSS 8191 × 8): with a browser's burst that is the
# memory that took the extension to iOS's 50 MiB limit. lwIP terminates the phone's TCP locally, so a small window
# costs nothing over the in-phone hop; 4 × 1460 caps a session at about 12 KiB.
LWIPOPTS=third-part/lwip/src/ports/include/lwipopts.h
grep -q '^#define TCP_MSS                         8191' "$LWIPOPTS" || { echo "lwipopts.h changed upstream: check the buffer patch"; exit 1; }
sed -i '' -e 's/^#define TCP_MSS                         8191/#define TCP_MSS                         1460/' \
          -e 's/^#define TCP_WND                         (8 \* TCP_MSS)/#define TCP_WND                         (4 * TCP_MSS)/' \
          -e 's/^#define TCP_SND_BUF                     (8 \* TCP_MSS)/#define TCP_SND_BUF                     (4 * TCP_MSS)/' "$LWIPOPTS"
grep -E '^#define (TCP_MSS|TCP_WND|TCP_SND_BUF) ' "$LWIPOPTS"
OUT=apple
rm -rf "$OUT" HevSocks5Tunnel.xcframework; mkdir -p "$OUT/include"
build_static() { # sdk arch min-version-flag
  local sdk=$1 arch=$2 min=$3
  echo "building $sdk $arch"
  make -j"$(sysctl -n hw.ncpu)" PP="xcrun --sdk $sdk clang" CC="xcrun --sdk $sdk clang" \
       CFLAGS="-arch $arch $min" LFLAGS="-arch $arch $min -Wl,-Bsymbolic-functions" static >/dev/null
  mkdir -p "$OUT/$sdk-$arch"
  libtool -static -o "$OUT/$sdk-$arch/libhev-socks5-tunnel.a" \
    bin/libhev-socks5-tunnel.a third-part/lwip/bin/liblwip.a third-part/yaml/bin/libyaml.a third-part/hev-task-system/bin/libhev-task-system.a
  make clean >/dev/null
}
build_static iphoneos arm64 "-mios-version-min=15.0"
build_static iphonesimulator arm64 "-miphonesimulator-version-min=15.0"
# Upstream's header layout, nested under the module's name: Xcode copies every binary target's headers into one
# include/ folder, and LibXray already owns include/module.modulemap there — a flat layout collides with it.
mkdir -p "$OUT/include/HevSocks5Tunnel"
cp src/hev-main.h "$OUT/include/HevSocks5Tunnel/"
cp module.modulemap "$OUT/include/HevSocks5Tunnel/"
xcodebuild -create-xcframework \
  -library "$OUT/iphoneos-arm64/libhev-socks5-tunnel.a" -headers "$OUT/include" \
  -library "$OUT/iphonesimulator-arm64/libhev-socks5-tunnel.a" -headers "$OUT/include" \
  -output HevSocks5Tunnel.xcframework >/dev/null
popd >/dev/null
rm -rf "$DEST/HevSocks5Tunnel.xcframework"
mv build/hev-src/HevSocks5Tunnel.xcframework "$DEST/"
echo "$STAMP" > "$DEST/.tag"
echo "hev-socks5-tunnel $TAG -> $DEST/HevSocks5Tunnel.xcframework"
