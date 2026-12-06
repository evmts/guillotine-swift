#!/usr/bin/env bash
# Build native macOS (Apple Silicon / Darwin ARM64) static crypto deps for guillotine-swift:
# libblst.a, libsecp256k1.a, libmcl.a (MCL_FP_BIT=384, MCL_FR_BIT=256), libyyjson.a, and trusted_setup.txt.
# Installs into ${EVM_DEPS:-$HOME/.cache/guillotine-swift/evm-deps-macos} (outside the repo).
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "scripts/build_macos_deps.sh is macOS-only (detected $(uname -s))." >&2
  exit 1
fi

PREFIX="${EVM_DEPS:-$HOME/.cache/guillotine-swift/evm-deps-macos}"
BUILD_TMP="$(mktemp -d /tmp/guillotine-swift-macos-deps.XXXXXX)"
trap 'rm -rf "$BUILD_TMP"' EXIT

mkdir -p "$PREFIX/include" "$PREFIX/lib"

# Require Homebrew gmp + openssl@3
BREW_PREFIX="/opt/homebrew"
[[ -d "$BREW_PREFIX" ]] || BREW_PREFIX="/usr/local"
for pkg in gmp openssl@3; do
  if [[ ! -d "$BREW_PREFIX/opt/$pkg" ]]; then
    echo "Missing Homebrew package '$pkg'. Install with: brew install $pkg" >&2
    exit 1
  fi
done

NCPU="$(sysctl -n hw.ncpu)"

# 1. blst
if [[ ! -f "$PREFIX/lib/libblst.a" ]]; then
  echo "==> Building libblst.a (macOS $(uname -m))"
  BLST_SRC=""
  if [[ -d "/Users/williamcory/Guillotine/lib/voltaire/lib/c-kzg-4844/blst" ]]; then
    cp -R "/Users/williamcory/Guillotine/lib/voltaire/lib/c-kzg-4844/blst" "$BUILD_TMP/blst"
    BLST_SRC="$BUILD_TMP/blst"
  else
    git clone --depth 1 https://github.com/supranational/blst.git "$BUILD_TMP/blst"
    BLST_SRC="$BUILD_TMP/blst"
  fi
  (cd "$BLST_SRC" && ./build.sh -O3)
  cp "$BLST_SRC/libblst.a" "$PREFIX/lib/libblst.a"
  cp "$BLST_SRC/bindings/blst.h" "$BLST_SRC/bindings/blst_aux.h" "$PREFIX/include/"
fi

# 2. secp256k1 (upstream bitcoin-core/secp256k1 with recovery module)
if [[ ! -f "$PREFIX/lib/libsecp256k1.a" ]]; then
  echo "==> Building libsecp256k1.a (macOS $(uname -m))"
  curl -fsSL https://github.com/bitcoin-core/secp256k1/archive/refs/tags/v0.6.0.tar.gz \
    | tar -xz -C "$BUILD_TMP"
  SECP_SRC="$(echo "$BUILD_TMP"/secp256k1-*)"
  cc -O3 -mcpu=native -fPIC \
    -DENABLE_MODULE_RECOVERY=1 \
    -DECMULT_WINDOW_SIZE=15 \
    -DECMULT_GEN_PREC_BITS=4 \
    -I"$SECP_SRC" -I"$SECP_SRC/src" -I"$SECP_SRC/include" \
    -c "$SECP_SRC/src/secp256k1.c" -o "$BUILD_TMP/secp256k1.o"
  cc -O3 -mcpu=native -fPIC \
    -DENABLE_MODULE_RECOVERY=1 \
    -I"$SECP_SRC" -I"$SECP_SRC/src" -I"$SECP_SRC/include" \
    -c "$SECP_SRC/src/precomputed_ecmult.c" -o "$BUILD_TMP/precomputed_ecmult.o"
  cc -O3 -mcpu=native -fPIC \
    -DENABLE_MODULE_RECOVERY=1 \
    -I"$SECP_SRC" -I"$SECP_SRC/src" -I"$SECP_SRC/include" \
    -c "$SECP_SRC/src/precomputed_ecmult_gen.c" -o "$BUILD_TMP/precomputed_ecmult_gen.o"
  ar rcs "$PREFIX/lib/libsecp256k1.a" \
    "$BUILD_TMP/secp256k1.o" "$BUILD_TMP/precomputed_ecmult.o" "$BUILD_TMP/precomputed_ecmult_gen.o"
  cp "$SECP_SRC/include/"*.h "$PREFIX/include/"
fi

# 3. mcl (BN254 with MCL_FP_BIT=384, MCL_FR_BIT=256)
if [[ ! -f "$PREFIX/lib/libmcl.a" ]]; then
  echo "==> Building libmcl.a (macOS $(uname -m))"
  curl -fsSL https://github.com/herumi/mcl/archive/refs/heads/master.tar.gz \
    | tar -xz -C "$BUILD_TMP"
  MCL_SRC="$(echo "$BUILD_TMP"/mcl-*)"
  (
    cd "$MCL_SRC"
    make -j"$NCPU" lib/libmcl.a \
      MCL_FP_BIT=384 MCL_FR_BIT=256 \
      CFLAGS_USER="-O3 -mcpu=native -DMCL_FP_BIT=384 -DMCL_FR_BIT=256"
  )
  cp "$MCL_SRC/lib/libmcl.a" "$PREFIX/lib/libmcl.a"
  rm -rf "$PREFIX/include/mcl" "$PREFIX/include/cybozu"
  cp -R "$MCL_SRC/include/mcl" "$MCL_SRC/include/cybozu" "$PREFIX/include/"
fi

# 4. yyjson
if [[ ! -f "$PREFIX/lib/libyyjson.a" ]]; then
  echo "==> Building libyyjson.a (macOS $(uname -m))"
  curl -fsSL https://github.com/ibireme/yyjson/archive/refs/heads/master.tar.gz \
    | tar -xz -C "$BUILD_TMP"
  YY_SRC="$(echo "$BUILD_TMP"/yyjson-*)"
  cc -O3 -mcpu=native -fPIC -I"$YY_SRC/src" -c "$YY_SRC/src/yyjson.c" -o "$BUILD_TMP/yyjson.o"
  ar rcs "$PREFIX/lib/libyyjson.a" "$BUILD_TMP/yyjson.o"
  cp "$YY_SRC/src/yyjson.h" "$PREFIX/include/"
fi

# 5. KZG trusted_setup.txt
if [[ ! -f "$PREFIX/trusted_setup.txt" ]]; then
  echo "==> Installing EIP-4844 KZG trusted_setup.txt"
  if [[ -f "/Users/williamcory/Guillotine/lib/voltaire/lib/c-kzg-4844/src/trusted_setup.txt" ]]; then
    cp "/Users/williamcory/Guillotine/lib/voltaire/lib/c-kzg-4844/src/trusted_setup.txt" "$PREFIX/trusted_setup.txt"
  else
    curl -fsSL https://raw.githubusercontent.com/ethereum/c-kzg-4844/main/src/trusted_setup.txt \
      -o "$PREFIX/trusted_setup.txt"
  fi
fi

echo "==> macOS deps ready at $PREFIX"
ls -lh "$PREFIX/lib/"
