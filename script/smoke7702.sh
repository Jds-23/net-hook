#!/usr/bin/env bash
# Vault smoke on the 7702 deployment (#18): deposit, fee-earning swap noise, rebalance, then a withdraw
# that charges a non-zero curator fee. Run after script/deploy7702.sh, from the deployer (= curator) EOA.
# Usage: script/smoke7702.sh [account]   (default account: netdeployer)
# Env:   RPC_URL (default https://sepolia.unichain.org), ROUNDS (default 40), UNLOCKED=1 on an anvil fork
#        (sends from EOA unlocked, warps time instead of sleeping). Addresses default to the current deployment.
# On a live chain it waits in real time: MIN_HOLD (3600 s) + ROUNDS·60 s + W (600 s), about 1 h 50 min.
# The drift guard (#24) is respected: every noise round returns the price to where it started, and the
# withdraw runs after a quiet window, so the live price is at P̂.
set -euo pipefail
cd "$(dirname "$0")/.."

ACCOUNT="${1:-netdeployer}"
RPC="${RPC_URL:-https://sepolia.unichain.org}"
ROUNDS="${ROUNDS:-40}"
EOA="${EOA:-0x7b8D2fFc2d9eAe55142Ac2c8b71845Ae4de0604c}"
HOOK="${HOOK:-0x0220956e1ef24B75d55d7f29Ab37E0fd1d0d9F80}"
VAULT="${VAULT:-0x6E2B0fEDf1e6dEfBe3A5d9eF170819dc71221f4e}"
T0=0x12546E8fAc640881f5E1bA783Dc0f46b69541D76
T1=0xFaAfD49aDE444981A23052b428e14fFe3e986328
LP_ROUTER=0x4B19b8933D13710F36E058b656862776a450186B
SWAP_ROUTER=0x7d7AC71d302c291C1b9c64f6156Ef87560911375
KEY="($T0,$T1,500,10,$HOOK)"
MIN_SQRT_P1=4295128740
MAX_SQRT_M1=1461446703485210103287273052203988822378723970341

[[ $(cast chain-id --rpc-url "$RPC") == 1301 ]] || { echo "RPC is not Unichain Sepolia (1301)"; exit 1; }

if [[ -n ${UNLOCKED:-} ]]; then
  cast rpc anvil_impersonateAccount "$EOA" --rpc-url "$RPC" >/dev/null
  SIGN=(--unlocked --from "$EOA")
  wait_s() { cast rpc evm_increaseTime "$1" --rpc-url "$RPC" >/dev/null; cast rpc evm_mine --rpc-url "$RPC" >/dev/null; }
else
  read -rsp "Keystore password for '$ACCOUNT': " pw; echo
  PWFILE=$(mktemp)
  trap 'rm -f "$PWFILE"' EXIT
  chmod 600 "$PWFILE"
  printf '%s' "$pw" > "$PWFILE"
  unset pw
  export ETH_PASSWORD="$PWFILE"
  [[ $(cast wallet address --account "$ACCOUNT") == "$EOA" ]] || { echo "keystore is not $EOA"; exit 1; }
  SIGN=(--account "$ACCOUNT")
  wait_s() { sleep "$1"; }
fi

[[ $(cast codesize "$VAULT" --rpc-url "$RPC") -gt 0 ]] || { echo "no code at VAULT $VAULT"; exit 1; }

send() { # send <label> <to> <sig|calldata> [args...]
  local label=$1; shift
  local r; r=$(cast send "${SIGN[@]}" --rpc-url "$RPC" --json "$@")
  [[ $(jq -r .status <<<"$r") == 0x1 ]] || { echo "FAILED: $label"; exit 1; }
  LAST_TX=$(jq -r .transactionHash <<<"$r")
  LAST_RECEIPT=$r
  echo "$label  tx $LAST_TX"
}
poke() { # 0-delta modify on the background position: touches the meter, closes a due window
  send "poke" "$LP_ROUTER" \
    "modifyLiquidity((address,address,uint24,int24,address),(int24,int24,int256,bytes32),bytes)" \
    "$KEY" "(-60000,60000,0,0x0000000000000000000000000000000000000000000000000000000000000000)" 0x >/dev/null
}
SWAP_SIG="swap((address,address,uint24,int24,address),(bool,int256,uint160),(bool,bool),bytes)"
# One round = one 7702 batch: sell 40 token0 exact-in, then buy exactly 40 token0 back (price returns).
SELL=$(cast calldata "$SWAP_SIG" "$KEY" "(true,-40000000000000000000,$MIN_SQRT_P1)" "(false,false)" 0x)
BUY=$(cast calldata "$SWAP_SIG" "$KEY" "(false,40000000000000000000,$MAX_SQRT_M1)" "(false,false)" 0x)
ROUND=$(cast calldata "execute((address,uint256,bytes)[])" "[($SWAP_ROUTER,0,$SELL),($SWAP_ROUTER,0,$BUY)]")

echo "== deposit =="
send "deposit 10/10" "$VAULT" "deposit(uint256,uint256,uint256)" 10000000000000000000 10000000000000000000 0
DEPOSIT_TX=$LAST_TX

echo "== hold $((3600)) s =="
wait_s 3600
echo "== noise: $ROUNDS rounds, 60 s apart =="
for ((i = 1; i <= ROUNDS; i++)); do
  send "round $i" "$EOA" "$ROUND" >/dev/null
  wait_s 60
done
echo "== quiet window (600 s), then poke =="
wait_s 600; poke; wait_s 1; poke

echo "== rebalance to [-1000, 1000) =="
send "rebalance" "$VAULT" "rebalance(int24,int24,(bool,int256,uint160))" -- -1000 1000 "(true,0,0)"
REBAL_TX=$LAST_TX

SHARES=$(cast call "$VAULT" "balanceOf(address)(uint256)" "$EOA" --rpc-url "$RPC" | awk '{print $1}')
HALF=$(python3 -c "print($SHARES // 2)")
ACCOUNTANT=$(cast call "$VAULT" "accountant()(address)" --rpc-url "$RPC")
echo "preview exit fee (half of $SHARES shares): $(cast call "$ACCOUNTANT" "previewExitFee(address,uint256)(uint256,int256,int256)" "$EOA" "$HALF" --rpc-url "$RPC" | tr '\n' ' ')"
echo "== withdraw half =="
send "withdraw" "$VAULT" "withdraw(uint256,address)" "$HALF" "$EOA"
WITHDRAW_TX=$LAST_TX
TOPIC=$(cast keccak "ExitFee(address,uint256,uint256,int256,int256)")
DATA=$(jq -r --arg v "$(tr A-F a-f <<<"$VAULT")" --arg t "$TOPIC" \
  '.logs[] | select((.address | ascii_downcase) == $v and .topics[0] == $t) | .data' <<<"$LAST_RECEIPT")
[[ -n $DATA ]] || { echo "no ExitFee log"; exit 1; }
FEE=$(cast decode-abi --input "x(uint256,uint256,int256,int256)" "$DATA" | tr '\n' ' ')
echo "ExitFee (fee0 fee1 excessOverHurdle pnlVsHodl): $FEE"
read -r F0 F1 _ <<<"$(sed 's/ \[[^]]*\]//g' <<<"$FEE")"
[[ $F0 != 0 || $F1 != 0 ]] || { echo "curator fee is zero"; exit 1; }
echo "== done: deposit $DEPOSIT_TX  rebalance $REBAL_TX  withdraw $WITHDRAW_TX =="
