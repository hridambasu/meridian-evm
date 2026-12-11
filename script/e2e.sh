#!/usr/bin/env bash
# End-to-end smoke test of the local demo:
#   fresh anvil -> deploy -> seed -> price shock -> keeper liquidates -> allocator runs.
# Fails if any step errors or if an unhealthy position survives the keeper pass.
set -euo pipefail

cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"

PORT="${PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
DEPLOYMENT="deployments/local.json"
BORROWER_B="0x90F79bf6EB2c4f870365E785982E1f101E93b906" # anvil account #3, opened by Seed.s.sol
MARKET_TUPLE="(address,address,address,address,uint256)"

anvil --port "$PORT" --silent &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 50); do
  cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
  sleep 0.2
done

step() { printf '\n==> %s\n' "$*"; }
addr() { node -e "process.stdout.write(require('./${DEPLOYMENT}')['$1'])"; }
health() {
  local market="($(addr usdc),$(addr "$1"),$(addr "$2"),$(addr adaptiveIrm),860000000000000000)"
  cast call --rpc-url "$RPC" "$(addr meridian)" \
    "healthFactor(${MARKET_TUPLE},address)(uint256)" "$market" "$BORROWER_B" | awk '{print $1}'
}
assert_healthy() {
  local hf
  hf="$(health "$1" "$2")"
  echo "borrower B $1 health factor: $hf"
  if ! node -e "process.exit(BigInt('$hf') >= 10n ** 18n ? 0 : 1)"; then
    echo "expected the $1 position to be healthy after the keeper pass" >&2
    exit 1
  fi
}

step "deploy"
make --no-print-directory deploy RPC="$RPC"

step "seed"
make --no-print-directory seed RPC="$RPC"

step "status"
make --no-print-directory status RPC="$RPC"

step "crash ETH and BTC by 8%"
make --no-print-directory crash RPC="$RPC" PCT=8
echo "borrower B weth health factor: $(health weth ethOracle)"
echo "borrower B wbtc health factor: $(health wbtc btcOracle)"

step "liquidation keeper (single pass)"
(cd keeper && RPC_URL="$RPC" npm run -s liquidator -- --once) | tee /tmp/meridian-keeper.log
grep -q "✔ liquidated" /tmp/meridian-keeper.log || { echo "keeper did not liquidate anything" >&2; exit 1; }
assert_healthy weth ethOracle
assert_healthy wbtc btcOracle

step "allocator (single pass)"
(cd keeper && RPC_URL="$RPC" npm run -s allocator -- --once)

step "final status"
make --no-print-directory status RPC="$RPC"

echo
echo "e2e: OK"
