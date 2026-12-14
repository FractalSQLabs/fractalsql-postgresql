#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Daniel Gardiner d/b/a FractalSQLabs
#
# build_openssl_x86_64.sh -- on an Apple Silicon macOS runner, put an x86_64 OpenSSL 3 where Intel Homebrew
# keeps its openssl@3, and make sure Rosetta can run what is built against it.
#
# Homebrew publishes no new Intel bottles, so it is built from source. The prefix is Intel Homebrew's own, so a
# binary linked here records the same library paths as one built on an Intel Mac.
set -euo pipefail

VERSION=3.5.10
SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
PREFIX=/usr/local/opt/openssl@3

arch -x86_64 /usr/bin/true 2>/dev/null || softwareupdate --install-rosetta --agree-to-license

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
curl -fsSL --proto '=https' --retry 3 -o "${WORK}/openssl.tar.gz" \
    "https://github.com/openssl/openssl/releases/download/openssl-${VERSION}/openssl-${VERSION}.tar.gz"
echo "${SHA256}  ${WORK}/openssl.tar.gz" | shasum -a 256 -c -
tar -xzf "${WORK}/openssl.tar.gz" -C "${WORK}"

sudo mkdir -p "${PREFIX}"
sudo chown "$(id -un)" "${PREFIX}"
cd "${WORK}/openssl-${VERSION}"
./Configure darwin64-x86_64-cc shared no-tests --prefix="${PREFIX}" --libdir=lib \
    --openssldir=/usr/local/etc/openssl@3 -mmacosx-version-min=11.0
make -j"$(sysctl -n hw.ncpu)" build_sw >"${WORK}/build.log" 2>&1 || { tail -50 "${WORK}/build.log"; exit 1; }
make install_sw >"${WORK}/install.log" 2>&1 || { tail -50 "${WORK}/install.log"; exit 1; }
lipo -info "${PREFIX}/lib/libcrypto.dylib"
