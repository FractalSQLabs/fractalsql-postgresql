#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Daniel Gardiner d/b/a FractalSQLabs
#
# install_pg_macos.sh -- put one PostgreSQL major on a macOS runner, and say
# where it is.
#
# usage: install_pg_macos.sh MAJOR
#
# Homebrew is the usual source, but it DISABLES a formula once the major
# reaches its upstream end of life: postgresql@14 was disabled on
# 2026-11-30, and `brew install postgresql@14` then fails outright. The
# fallback is EDB's per-major macOS archive -- the same source the Windows
# jobs already use. It is a Mach-O universal binary (x86_64 + arm64), so
# one download serves both runner architectures.
#
# The archive is unpacked as $RUNNER_TEMP/pgbuild because EDB builds these
# on a GitHub runner: the paths inside are baked to
# /Users/runner/work/_temp/pgbuild, which is what $RUNNER_TEMP is on
# macOS. Unpacking there makes every baked path resolve as it stands, so
# nothing is rewritten.
#
# Exports, for the later steps of the job (via $GITHUB_ENV, which does not
# reach the step that calls this script):
#   PG_BINDIR          the major's bin/ directory
#   PKG_CONFIG_PATH    its lib/pkgconfig plus openssl@3's, so the MCP
#                      server's build links the same libpq the gate runs
#                      against
#   FSQL_OPENSSL_*     the extension Makefile's escape hatch for a
#                      non-system OpenSSL: the archive's PostgreSQL was
#                      built against the OpenSSL it ships, and its own
#                      PGXS makefile points at the build directory of the
#                      machine that made it -- a path that does not exist
#                      on a runner -- so without this the extension's own
#                      <openssl/evp.h> is not found
#   RPATH              where the MCP server finds the libpq it links
#
# Environment:
#   PG_MAJOR       the major to install          (required; also $1)
#   EDB_VERSION    the EDB archive's version     (default: the major's latest)
#   EDB_ITER       the EDB archive's iteration   (default: 1)
#   PG_SOURCE      "edb" skips Homebrew. The x86_64 cross builds on Apple Silicon need it: the EDB archive
#                  is universal, while Homebrew's PostgreSQL is arm64 only there.

set -euo pipefail

PG_MAJOR="${PG_MAJOR:-${1:-}}"
if [[ -z "$PG_MAJOR" ]]; then
  echo "ERROR: install_pg_macos.sh needs a PostgreSQL major." >&2
  exit 2
fi

# EDB publishes one archive per major, named for that major's last release
# (14.25 for 14, 15.20 for 15, ...). The versions are spelled out because
# the minor moves with each upstream point release. EDB_VERSION overrides.
case "$PG_MAJOR" in
  14) EDB_DEFAULT_VERSION="14.25" ;;
  15) EDB_DEFAULT_VERSION="15.20" ;;
  16) EDB_DEFAULT_VERSION="16.16" ;;
  17) EDB_DEFAULT_VERSION="17.12" ;;
  18) EDB_DEFAULT_VERSION="18.7" ;;
  19) EDB_DEFAULT_VERSION="19.0" ;;
  *)  echo "ERROR: no known EDB archive version for PostgreSQL $PG_MAJOR." >&2
      echo "       Set EDB_VERSION to the version EDB published for it." >&2
      exit 2 ;;
esac
EDB_VERSION="${EDB_VERSION:-$EDB_DEFAULT_VERSION}"
EDB_ITER="${EDB_ITER:-1}"

# openssl@3 and pkg-config are always from Homebrew: the MCP server's build
# resolves libpq and OpenSSL through pkg-config, and without them the MCP
# gates self-skip -- so a green CI would say nothing about the MCP surface.
brew install openssl@3 pkg-config
OPENSSL_PREFIX="$(brew --prefix openssl@3)"

pc_path="$OPENSSL_PREFIX/lib/pkgconfig"

# ---- Homebrew first. A disabled formula exits non-zero, so the failure is
# caught here rather than being fatal.
if [[ "${PG_SOURCE:-}" != "edb" ]] && brew install "postgresql@$PG_MAJOR" 2>/dev/null; then
  pg_prefix="$(brew --prefix "postgresql@$PG_MAJOR")"
  pg_pc="$(find "$pg_prefix/lib" -name libpq.pc -print -quit 2>/dev/null || true)"
  if [[ -n "$pg_pc" ]]; then
    pc_path="$(dirname "$pg_pc"):$pc_path"
  fi
  echo "PG_BINDIR=$pg_prefix/bin" >> "$GITHUB_ENV"
  echo "PKG_CONFIG_PATH=$pc_path" >> "$GITHUB_ENV"
  echo "$pg_prefix/bin" >> "$GITHUB_PATH"
  echo "install_pg_macos: PostgreSQL $PG_MAJOR from Homebrew ($pg_prefix)"
  exit 0
fi

echo "install_pg_macos: using the EDB binaries archive for PostgreSQL $PG_MAJOR."

# ---- EDB's per-major macOS archive.
zip_name="postgresql-${EDB_VERSION}-${EDB_ITER}-osx-binaries.zip"
url="https://get.enterprisedb.com/postgresql/$zip_name"

target="${RUNNER_TEMP:-/tmp}/pgbuild"
mkdir -p "$target"
echo "install_pg_macos: fetching $url"
curl -fsSL --retry 3 --retry-delay 5 -o "$target/edb.zip" "$url"

# The archive's top directory is "pgsql"; it becomes "pgbuild" so the baked
# prefix matches. Unpack with the top directory stripped, so bin/, lib/,
# include/ and share/ land directly in $target.
rm -rf "$target/pgsql"
unzip -q "$target/edb.zip" -d "$target/tmp-unpack"
mv "$target/tmp-unpack/pgsql"/* "$target/" 2>/dev/null || true
mv "$target/tmp-unpack/pgsql"/.[!.]* "$target/" 2>/dev/null || true
rm -rf "$target/tmp-unpack" "$target/edb.zip"

if [[ ! -x "$target/bin/pg_config" || ! -x "$target/bin/initdb" ]]; then
  echo "ERROR: $zip_name did not unpack to bin/pg_config and bin/initdb under $target" >&2
  exit 1
fi

# The baked prefix only matches if RUNNER_TEMP is the path EDB built with.
# Check rather than assume: pg_config reports --libdir, and the dylibs have
# to be findable from there. A trailing slash is normalised away on both
# sides: RUNNER_TEMP can carry one, and pg_config does not.
libdir="$("$target/bin/pg_config" --libdir 2>/dev/null || true)"
libdir="${libdir%/}"
if [[ "$libdir" != "$target/lib" ]]; then
  echo "ERROR: the EDB archive's paths do not match where it was unpacked." >&2
  echo "       pg_config --libdir says: ${libdir:-<none>}" >&2
  echo "       unpacked to:            $target/lib" >&2
  echo "       The archive carries the paths of the machine that built it, so" >&2
  echo "       RUNNER_TEMP must be /Users/runner/work/_temp for them to line up." >&2
  exit 1
fi

pg_pc="$target/lib/pkgconfig/libpq.pc"
if [[ -f "$pg_pc" ]]; then
  pc_path="$(dirname "$pg_pc"):$pc_path"
fi

# The archive's own binaries find their dylibs by themselves: each one
# carries an rpath of @loader_path/../lib, and the dylibs in lib/ carry
# @loader_path, so the tree is self-locating once it is unpacked whole.
#
# DYLD_LIBRARY_PATH is deliberately NOT set. It would shadow the system's
# libraries for every process in the job -- the archive ships its own
# libiconv, and git then fails to start with "Symbol not found: _iconv".
# The binaries we build get their own rpath instead (see FSQL_OPENSSL_*
# and RPATH below).

# The OpenSSL the extension builds against.
#
# The archive's PostgreSQL was built against the OpenSSL 1.1 it ships in
# include/openssl and lib/, and its own PGXS makefile points at the build
# directory of the machine that made it -- a path that does not exist on a
# runner. So the headers are on no include path at all, and the extension's
# own <openssl/evp.h> is not found.
#
# The archive's OpenSSL is the right one to use: it is the version the
# server itself was built against, so the extension and the server agree.
# FSQL_OPENSSL_CPPFLAGS/_LDFLAGS are the extension Makefile's own escape
# hatch for a non-system OpenSSL, and PG_CPPFLAGS/SHLIB_LINK are its own
# variables, so they are not shadowed by PGXS.
#
# Where the built binaries look for those libraries is PG_RPATH_DIR: the
# runner's copy for a gate, and the EDB install layout for a release (the
# artifact has to find them on the user's machine, not in the runner's temp
# directory).
rpath_dir="${PG_RPATH_DIR:-$target/lib}"
rpath_flags=(-Wl,-rpath,"$rpath_dir")
export FSQL_OPENSSL_CPPFLAGS="-I$target/include"
export FSQL_OPENSSL_LDFLAGS="-L$target/lib ${rpath_flags[*]}"
echo "FSQL_OPENSSL_CPPFLAGS=$FSQL_OPENSSL_CPPFLAGS" >> "$GITHUB_ENV"
echo "FSQL_OPENSSL_LDFLAGS=$FSQL_OPENSSL_LDFLAGS" >> "$GITHUB_ENV"

# The MCP server links the same libpq, so it needs the same rpath.
export RPATH="${rpath_flags[*]}"
echo "RPATH=$RPATH" >> "$GITHUB_ENV"

echo "PG_BINDIR=$target/bin" >> "$GITHUB_ENV"
echo "PKG_CONFIG_PATH=$pc_path" >> "$GITHUB_ENV"
echo "$target/bin" >> "$GITHUB_PATH"
echo "install_pg_macos: PostgreSQL $PG_MAJOR from the EDB archive ($target)"
