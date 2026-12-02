#!/usr/bin/env bash
# Open a test vault on the Base Sepolia hub and watch the brain serve it from the VaultCreated event.
#   ACCOUNT=steady bash script/v2/open_vault_testnet.sh
# Plan: 10 tUSDC base every 2 hours (the shortest interval, so each cron round buys again), Accumulate.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$PATH:$HOME/.foundry/bin"
export FOUNDRY_PROFILE=v2                               # optimizer on: VaultHub must fit the 24 KB limit
# shellcheck disable=SC1091
source script/v2/testnet.env

ACCOUNT=${ACCOUNT:-steady}
SIGN=(--account "$ACCOUNT" --password-file "$HOME/.foundry/$ACCOUNT.pass")
RPC=${BASE_SEPOLIA_RPC:-https://base-sepolia-rpc.publicnode.com}
ME=$(cast wallet address "${SIGN[@]}")
DEPOSIT=100000000                                     # 100 tUSDC

cast send "$TUSDC" "mint(address,uint256)" "$ME" $DEPOSIT --rpc-url "$RPC" "${SIGN[@]}" > /dev/null
cast send "$TUSDC" "approve(address,uint256)" "$HUB" $DEPOSIT --rpc-url "$RPC" "${SIGN[@]}" > /dev/null
START=$(cast block-number --rpc-url "$RPC")
T0=$(date +%s)
cast send "$HUB" "createVault(uint32,(uint128,uint64,uint128,uint8,uint16,uint16,uint16),uint256,address)" \
  1 "(10000000,7200,0,1,5,300,30)" $DEPOSIT 0x0000000000000000000000000000000000000000 \
  --rpc-url "$RPC" "${SIGN[@]}" > /dev/null
ID=$(cast call "$HUB" "vaultCount()(uint256)" --rpc-url "$RPC")
echo "vault $ID created; waiting for the brain's first buy..."

BOUGHT=$(cast keccak "Bought(uint256,uint256,uint256,uint256,uint256,uint256)")
for _ in $(seq 1 60); do
  LOGS=$(cast logs --from-block "$START" --address "$HUB" "$BOUGHT" --rpc-url "$RPC" 2>/dev/null || true)
  if grep -q transactionHash <<< "$LOGS"; then
    echo "first buy after $(( $(date +%s) - T0 )) s"
    grep -E "transactionHash|data" <<< "$LOGS" | head -2
    cast call "$HUB" "getVault(uint256)" "$ID" --rpc-url "$RPC" > /dev/null && echo "vault $ID funded and bought"
    exit 0
  fi
  python -c "import time; time.sleep(5)"
done
echo "no buy within 5 minutes: check the brain with get_rc_health and the hub's Skipped events"
exit 1
