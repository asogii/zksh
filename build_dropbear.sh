#!/bin/bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
VER="$(tr -d '[:space:]' < "${ROOT}/dropbear/dropbear-version")"
WORK_DIR="$(mktemp -d)"

if [[ "${KEEP_WORK_DIR:-0}" == "1" ]]; then
  echo "Keeping work directory: ${WORK_DIR}" >&2
else
  trap 'rm -rf "${WORK_DIR}"' EXIT
fi

mkdir -p "${WORK_DIR}/zig-bin" "${WORK_DIR}/src"

cat <<'EOF' > "${WORK_DIR}/zig-bin/arm-kindle-cc"
#!/bin/sh
exec zig cc -target arm-linux-musleabi -mcpu=generic+v7a "$@"
EOF
cat <<'EOF' > "${WORK_DIR}/zig-bin/arm-kindle-ar"
#!/bin/sh
exec zig ar "$@"
EOF
cat <<'EOF' > "${WORK_DIR}/zig-bin/arm-kindle-ranlib"
#!/bin/sh
exec zig ranlib "$@"
EOF
chmod +x "${WORK_DIR}/zig-bin/arm-kindle-"*

TARBALL="${WORK_DIR}/dropbear.tar.gz"
curl -fsSL --retry 3 \
  "https://github.com/mkj/dropbear/archive/refs/tags/${VER}.tar.gz" \
  -o "${TARBALL}"

SHA_FILE="${ROOT}/dropbear/dropbear-sha256"
if [[ -f "${SHA_FILE}" ]]; then
  EXPECTED_SHA="$(tr -d '[:space:]' < "${SHA_FILE}")"
  if [[ -n "${EXPECTED_SHA}" ]]; then
    echo "${EXPECTED_SHA}  ${TARBALL}" | sha256sum -c -
  fi
else
  echo "Warning: ${SHA_FILE} not found, skipping SHA256 verification" >&2
fi

tar -xzf "${TARBALL}" --strip-components=1 -C "${WORK_DIR}/src"

cd "${WORK_DIR}/src"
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
  CC="${WORK_DIR}/zig-bin/arm-kindle-cc" \
  AR="${WORK_DIR}/zig-bin/arm-kindle-ar" \
  RANLIB="${WORK_DIR}/zig-bin/arm-kindle-ranlib" \
  CFLAGS="-O2 -ffunction-sections -fdata-sections -Wno-undef" \
  LDFLAGS="-static -s -Wl,--gc-sections"

make -j"$(nproc)" PROGRAMS="dropbear"
chmod +x dropbear

mkdir -p "${ROOT}/dist"
cp dropbear "${ROOT}/dist/dropbear"
