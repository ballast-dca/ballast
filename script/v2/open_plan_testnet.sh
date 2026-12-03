#!/usr/bin/env bash
# Open a test plan on the Base Sepolia PlanHub and watch the brain serve it from the PlanCreated event.
#   ACCOUNT=steady bash script/v2/open_plan_testnet.sh
# Plan: 10 tUSDC base every 2 hours, cap 100 per 30 days, Accumulate. The test USDC stays in the wallet: each buy
# is pulled when due and the tBTC lands back in the wallet. The hub holds nothing.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$PATH:$HOME/.foundry/bin"
export FOUNDRY_PROFILE=v2
# shellcheck disable=SC1091
source "${ENV:-script/v2/testnet-planhub.env}"

ACCOUNT=${ACCOUNT:-steady}
SIGN=(--account "$ACCOUNT" --password-file "$HOME/.foundry/$ACCOUNT.pass")
RPC=${BASE_SEPOLIA_RPC:-https://base-sepolia-rpc.publicnode.com}
ME=$(cast wallet address "${SIGN[@]}")
FUNDS=100000000                                       # 100 tUSDC kept in the wallet

cast send "$TUSDC" "mint(address,uint256)" "$ME" $FUNDS --rpc-url "$RPC" "${SIGN[@]}" > /dev/null
cast send "$TUSDC" "approve(address,uint256)" "$HUB" $FUNDS --rpc-url "$RPC" "${SIGN[@]}" > /dev/null
START=$(cast block-number --rpc-url "$RPC")
T0=$(date +%s)
cast send "$HUB" "createPlan(uint32,(uint128,uint64,uint128,uint8,uint16,uint16,uint16),address)" \
  1 "(10000000,7200,100000000,1,5,300,30)" 0x0000000000000000000000000000000000000000 \
  --rpc-url "$RPC" "${SIGN[@]}" > /dev/null
ID=$(cast call "$HUB" "planCount()(uint256)" --rpc-url "$RPC")
echo "plan $ID created; waiting for the brain's first buy..."

BOUGHT=$(cast keccak "Bought(uint256,uint256,uint256,uint256,uint256,uint256)")
for _ in $(seq 1 60); do
  LOGS=$(cast logs --from-block "$START" --address "$HUB" "$BOUGHT" --rpc-url "$RPC" 2>/dev/null || true)
  if grep -q transactionHash <<< "$LOGS"; then
    echo "first buy after $(( $(date +%s) - T0 )) s"
    grep -E "transactionHash|data" <<< "$LOGS" | head -2
    echo "wallet tBTC: $(cast call "$TBTC" "balanceOf(address)(uint256)" "$ME" --rpc-url "$RPC")"
    echo "hub holds: $(cast call "$TUSDC" "balanceOf(address)(uint256)" "$HUB" --rpc-url "$RPC") tUSDC," \
      "$(cast call "$TBTC" "balanceOf(address)(uint256)" "$HUB" --rpc-url "$RPC") tBTC"
    exit 0
  fi
  python -c "import time; time.sleep(5)"
done
echo "no buy within 5 minutes: check the brain with get_rc_health and the hub's Skipped events"
exit 1
