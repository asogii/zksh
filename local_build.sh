#!/bin/bash

set -euo pipefail
ROOT="$PWD"
VER="$(tr -d '[:space:]' < dropbear/dropbear-version)"

mkdir -p /tmp/zig-bin
cat <<'EOF' > /tmp/zig-bin/arm-kindle-cc
#!/bin/sh
exec zig cc -target arm-linux-musleabi -mcpu=generic+v7a "$@"
EOF
cat <<'EOF' > /tmp/zig-bin/arm-kindle-ar
#!/bin/sh
exec zig ar "$@"
EOF
cat <<'EOF' > /tmp/zig-bin/arm-kindle-ranlib
#!/bin/sh
exec zig ranlib "$@"
EOF
chmod +x /tmp/zig-bin/arm-kindle-*

rm -rf /tmp/dropbear-build && mkdir -p /tmp/dropbear-build
curl -fsSL "https://github.com/mkj/dropbear/archive/refs/tags/${VER}.tar.gz" \
  | tar -xz --strip-components=1 -C /tmp/dropbear-build

cd /tmp/dropbear-build
patch -p1 < "${ROOT}/dropbear/fixes.patch"
cp "${ROOT}/dropbear/localoptions.h" .

./configure \
  --host=arm-linux-musleabi \
  --disable-harden \
  --disable-zlib \
  --disable-lastlog \
  --disable-utmp \
  --disable-wtmp \
  --enable-openpty \
  --enable-syslog \
  CC=/tmp/zig-bin/arm-kindle-cc \
  AR=/tmp/zig-bin/arm-kindle-ar \
  RANLIB=/tmp/zig-bin/arm-kindle-ranlib \
  CFLAGS="-Os -Wno-undef" \
  LDFLAGS="-static -s"

make -j"$(nproc)" PROGRAMS="dropbear"
mkdir -p "${ROOT}/dist"
cp dropbear "${ROOT}/dist/dropbear"
cd "${ROOT}"
