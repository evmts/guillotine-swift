#!/usr/bin/env bash
# Run any build/test/EEST/bench command for guillotine-swift on Cloudflare Containers (cfbox).
# Zero local disk usage: Swift 6.4.3 toolchain, C crypto deps, EEST fixtures, and .build stay on Cloudflare/R2.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFBOX="$HOME/.vibe-orch/bin/cfbox"

NEED_EEST="${NEED_EEST:-0}"
NEED_BENCH="${NEED_BENCH:-0}"
NEED_HILLCLIMB="${NEED_HILLCLIMB:-0}"
USE_BUILD_CACHE="${USE_BUILD_CACHE:-0}"
SAVE_BUILD_CACHE="${SAVE_BUILD_CACHE:-0}"
CMD="${*:-bash -c 'echo Provide a command to run inside /work'}"

SWIFT_URL=$("$CFBOX" sign --hours 24 cache/guillotine-swift-toolchain.tzst)
DEPS_URL=$("$CFBOX" sign --hours 24 cache/guillotine-cc-deps.tzst)
EEST_URL=$("$CFBOX" sign --hours 24 cache/guillotine-eest-v21.0.3.tzst)
W45_URL=$("$CFBOX" sign --hours 24 cache/evm2-turbo-workloads-45.tzst)
GUIL_URL=$("$CFBOX" sign --hours 24 cache/evm2-turbo-guillotine-bins.tzst)
HC_URL=$("$CFBOX" sign --hours 24 cache/evm-hillclimb-suite.tzst)
BUILD_URL=$("$CFBOX" sign --hours 24 cache/guillotine-swift-build.tzst)

"$CFBOX" run --cpu 4 --r2 \
  --env "SWIFT_URL=$SWIFT_URL" \
  --env "DEPS_URL=$DEPS_URL" \
  --env "EEST_URL=$EEST_URL" \
  --env "W45_URL=$W45_URL" \
  --env "GUIL_URL=$GUIL_URL" \
  --env "HC_URL=$HC_URL" \
  --env "BUILD_URL=$BUILD_URL" \
  --env "NEED_EEST=$NEED_EEST" \
  --env "NEED_BENCH=$NEED_BENCH" \
  --env "NEED_HILLCLIMB=$NEED_HILLCLIMB" \
  --env "USE_BUILD_CACHE=$USE_BUILD_CACHE" \
  --env "SAVE_BUILD_CACHE=$SAVE_BUILD_CACHE" \
  --env "USER_CMD=$CMD" \
  "$REPO_ROOT" -- bash -euo pipefail -c '
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq binutils libc6-dev libcurl4-openssl-dev libedit2 libgcc-12-dev libgmp-dev libpython3-dev libsqlite3-0 libssl-dev libstdc++-12-dev libxml2-dev libncurses6 pkg-config tzdata zstd > /dev/null
mkdir -p /opt /tmp/eest /tmp/bins /tmp/hillclimb
curl -fsS "$SWIFT_URL" | zstd -dcq | tar -xf - -C /opt &
P0=$!
curl -fsS "$DEPS_URL" | zstd -dcq | tar -xf - -C /opt &
P1=$!
P2=""; P3=""; P4=""; P5=""; P6=""
if [[ "$NEED_EEST" == "1" ]]; then
  curl -fsS "$EEST_URL" | zstd -dcq | tar -xf - -C /tmp/eest &
  P2=$!
fi
if [[ "$NEED_BENCH" == "1" ]]; then
  curl -fsS "$W45_URL" | zstd -dcq | tar -xf - -C /tmp &
  P3=$!
  curl -fsS "$GUIL_URL" | zstd -dcq | tar -xf - -C /tmp/bins &
  P4=$!
fi
if [[ "$NEED_HILLCLIMB" == "1" ]]; then
  (curl -fsS "$HC_URL" | zstd -dcq | tar -xf - -C /tmp/hillclimb || true) &
  P5=$!
fi
if [[ "$USE_BUILD_CACHE" == "1" ]]; then
  (curl -fsS "$BUILD_URL" 2>/dev/null | zstd -dcq | tar -xf - -C /work || true) &
  P6=$!
fi
for pid in "$P0" "$P1" "$P2" "$P3" "$P4" "$P5" "$P6"; do
  if [[ -n "$pid" ]]; then wait "$pid"; fi
done
export PATH="/opt/swift/usr/bin:$PATH"
export EVM_DEPS=/opt/evm-deps
export EEST_DIR=/tmp/eest/fixtures/state_tests
cd /work
bash -euo pipefail -c "$USER_CMD"
if [[ "$SAVE_BUILD_CACHE" == "1" && -d /work/.build ]]; then
  tar -cf - -C /work .build | zstd -1 -T4 -q -o /tmp/build.tzst
  node /work/scripts/r2_put.mjs /tmp/build.tzst "$BUILD_URL"
  rm -f /tmp/build.tzst
fi
'
