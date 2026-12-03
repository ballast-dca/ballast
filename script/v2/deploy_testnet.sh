#!/usr/bin/env bash
# Ballast v2 end to end on testnets: BallastBrainV2 on Reactive Lasna, PlanHub on Base Sepolia with test
# tokens, an oracle-priced test pool and the live Chainlink BTC/USD feed on Base Sepolia.
#   ACCOUNT=steady bash script/v2/deploy_testnet.sh
# Needs about 1.7 lREACT on Lasna (0.017 ETH via the Reactive faucet) and 0.002 Base Sepolia ETH in ACCOUNT.
# Writes script/v2/testnet-planhub.env (the custodial VaultHub deployment of Dec 3 stays in testnet.env).
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$PATH:$HOME/.foundry/bin"
export FOUNDRY_PROFILE=v2                               # optimizer on: the hub must fit the 24 KB limit

ACCOUNT=${ACCOUNT:-steady}
SIGN=(--account "$ACCOUNT" --password-file "$HOME/.foundry/$ACCOUNT.pass")
BASE_RPC=${BASE_SEPOLIA_RPC:-https://base-sepolia-rpc.publicnode.com}
LASNA_RPC=${LASNA_RPC:-https://lasna-rpc.rnk.dev/}
BASE_ID=84532
FEED=0x0FB99723Aee6f420beAD13e6bBB79b7E6F034298        # Chainlink BTC/USD proxy on Base Sepolia (the hub reads it)
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585       # Reactive callback proxy on Base Sepolia
SYSTEM=0x8888888888888888888888888888888888888888
BRAIN_FUND=${BRAIN_FUND:-0.1ether}                      # lREACT kept by the brain (pays debt via pay())
BRAIN_RESERVE=${BRAIN_RESERVE:-1.2ether}                # lREACT reserves: about 3 days at 0.38/day
HUB_RESERVE=${HUB_RESERVE:-0.001ether}                  # Base Sepolia ETH for callback fees

addr() { grep -oE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
# Flags go before the contract: --constructor-args takes every argument after it.
base() { forge create --broadcast --rpc-url "$BASE_RPC" "${SIGN[@]}" "$@" | addr; }

forge build

# Set BRAIN to reuse a brain already deployed (for example after a failed run).
[ -n "${BRAIN:-}" ] || BRAIN=$(forge create src/v2/BallastBrainV2.sol:BallastBrainV2 --broadcast --rpc-url "$LASNA_RPC" \
  --chain-id 5318007 "${SIGN[@]}" --value "$BRAIN_FUND" \
  --constructor-args $BASE_ID 0x0000000000000000000000000000000000000000 | addr)
echo "BallastBrainV2 (Lasna): $BRAIN"

# Set TUSDC, TBTC and POOL to reuse the test tokens and pool of an earlier run (a hub upgrade needs only a new hub
# and brain: a brain is wired to one hub for life).
USDC=${TUSDC:-$(base script/v2/TestnetMocks.sol:TestToken --constructor-args "Ballast Test USDC" tUSDC 6)}
TBTC=${TBTC:-$(base script/v2/TestnetMocks.sol:TestToken --constructor-args "Ballast Test BTC" tBTC 8)}
POOL=${POOL:-$(base script/v2/TestnetMocks.sol:OraclePool --constructor-args "$USDC" "$TBTC" true $FEED)}
HUB=$(base src/v2/PlanHub.sol:PlanHub --constructor-args $PROXY "$USDC")
echo "tUSDC $USDC  tBTC $TBTC  pool $POOL  PlanHub $HUB (Base Sepolia)"

cast send "$HUB" "listAsset(address,address,address,address,uint8,bool,uint16)" \
  "$TBTC" "$POOL" $FEED "$BRAIN" 8 true 100 --rpc-url "$BASE_RPC" "${SIGN[@]}" > /dev/null
cast send $PROXY "depositTo(address)" "$HUB" --value "$HUB_RESERVE" --rpc-url "$BASE_RPC" "${SIGN[@]}" > /dev/null

cast send "$BRAIN" "wire(address,uint32,uint256)" "$HUB" 1 0 --rpc-url "$LASNA_RPC" "${SIGN[@]}" > /dev/null
SEED=$(python script/seed.py --v2 | tee /dev/stderr | grep SEED_ARGS | cut -d= -f2)
# shellcheck disable=SC2086
cast send "$BRAIN" "seed(uint256,uint256,uint256,uint256,uint256)" $SEED \
  --rpc-url "$LASNA_RPC" "${SIGN[@]}" > /dev/null
cast send $SYSTEM "depositTo(address)" "$BRAIN" --value "$BRAIN_RESERVE" --rpc-url "$LASNA_RPC" "${SIGN[@]}" > /dev/null

cat > "${OUT_ENV:-script/v2/testnet-planhub.env}" <<EOF
BRAIN=$BRAIN
HUB=$HUB
TUSDC=$USDC
TBTC=$TBTC
POOL=$POOL
EOF
echo "linked, seeded, funded; saved ${OUT_ENV:-script/v2/testnet-planhub.env}"
echo "Open a plan: bash script/v2/open_plan_testnet.sh   (mints test USDC, approves, creates; the brain buys within seconds)"
