#!/usr/bin/env bash
# 7702-batched Net deployment on Unichain Sepolia (see script/Deploy7702.s.sol).
# Usage: script/deploy7702.sh [account]   (default account: netdeployer)
# Env:   RPC_URL (default https://sepolia.unichain.org), SKIP_SMOKE=1 to skip the register/deregister smoke tx.
#        WINDOW_LOW / WINDOW_HIGH / MIN_HOLD_FLOOR (default 600/3600/3600) pass through to the forge dry run;
#        non-default values give a separate demo deployment (own salts), e.g. WINDOW_LOW=30 WINDOW_HIGH=30 MIN_HOLD_FLOOR=60.
#        ADMIN (default the EOA) can call NetHook.setFeeWindow (demo only).
#        HOOK, TOKEN0, TOKEN1, LP_ROUTER, SWAP_ROUTER (all or none) pin an existing deployment: only the
#        vault side (impls, factory, vault, deposit) is deployed, and a live pool is not re-initialised.
#        KEYSTORE_PWD, if set and non-empty, is used instead of the password prompt (never echoed, unset after use).
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(cast chain-id --rpc-url "${RPC_URL:-https://sepolia.unichain.org}") == 1301 ]] || { echo "RPC is not Unichain Sepolia (1301)"; exit 1; }

ACCOUNT="${1:-netdeployer}"
RPC="${RPC_URL:-https://sepolia.unichain.org}"
FACTORY=0x4e59b44847b379578588920cA78FbF26c0B4956C
OUT=broadcast/7702

# cast reads ETH_PASSWORD as a password *file* path, so hand it a 0600 temp file, removed on exit.
if [[ -n ${KEYSTORE_PWD:-} ]]; then
  pw=$KEYSTORE_PWD
else
  read -rsp "Keystore password for '$ACCOUNT': " pw; echo
fi
unset KEYSTORE_PWD
PWFILE=$(mktemp)
trap 'rm -f "$PWFILE"' EXIT
chmod 600 "$PWFILE"
printf '%s' "$pw" > "$PWFILE"
unset pw
export ETH_PASSWORD="$PWFILE"
EOA=$(cast wallet address --account "$ACCOUNT")
echo "EOA: $EOA  balance: $(cast balance "$EOA" --ether --rpc-url "$RPC") ETH"

echo "== dry run (fork) =="
LOG=$(EOA=$EOA forge script script/Deploy7702.s.sol --rpc-url "$RPC" 2>&1) || { echo "$LOG" | tail -30; exit 1; }
echo "$LOG" | sed -n '/== Logs ==/,/^$/p'
addr() { echo "$LOG" | awk -v k="$1" '$1 == k && NF == 2 { print $2; exit }'; }
EXECUTOR=$(addr executor)
HOOK=$(addr NetHook)
VAULT=$(addr NetVault)

send() { # send <label> <to> <calldata file> [extra cast args...]
  local label=$1 to=$2 file=$3; shift 3
  echo "== $label =="
  local r; r=$(cast send "$to" "$(cat "$file")" --account "$ACCOUNT" --rpc-url "$RPC" --json "$@")
  local status hash; status=$(jq -r .status <<<"$r"); hash=$(jq -r .transactionHash <<<"$r")
  echo "tx $hash  status $status  gas $(cast to-dec "$(jq -r .gasUsed <<<"$r")")"
  [[ $status == 0x1 ]] || { echo "FAILED: $label"; exit 1; }
}

if [[ $(cast codesize "$EXECUTOR" --rpc-url "$RPC") == 0 ]]; then
  send "1/4 deploy BatchExecutor" $FACTORY $OUT/executor.hex
else
  echo "== 1/4 BatchExecutor already at $EXECUTOR, skipping =="
fi

# Reads right after a tx can be stale on public RPCs: retry before declaring failure.
retry() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do "$@" && return 0; sleep 2; done; return 1; }
delegated() { [[ $(cast code "$EOA" --rpc-url "$RPC" | tr A-F a-f) == "0xef0100$(tr A-F a-f <<<"${EXECUTOR#0x}")" ]]; }
has_code() { [[ $(cast codesize "$1" --rpc-url "$RPC") != 0 ]]; }

if delegated && has_code "$HOOK"; then
  echo "== 2/4 EOA delegated and batch A on-chain, skipping =="
else
  # A redeploy from an EOA that is already delegated (#18) needs no new authorization.
  if delegated; then auth=(); else auth=(--auth "$EXECUTOR"); fi
  send "2/4 delegate EOA + batch A (hook, tokens, routers)" "$EOA" $OUT/batchA.hex ${auth[@]+"${auth[@]}"}
  retry delegated || { echo "EOA not delegated to $EXECUTOR"; exit 1; }
  retry has_code "$HOOK" || { echo "no hook code at $HOOK"; exit 1; }
fi

if has_code "$VAULT"; then
  echo "== 3/4 vault on-chain, skipping batch B =="
else
  send "3/4 batch B (vault, mint, approvals, pool init + liquidity unless live, deposit)" "$EOA" $OUT/batchB.hex
  retry has_code "$VAULT" || { echo "no vault code at $VAULT"; exit 1; }
fi
echo "vault shares: $(cast call "$VAULT" 'balanceOf(address)(uint256)' "$EOA" --rpc-url "$RPC")"
echo "accountant: $(cast call "$VAULT" 'accountant()(address)' --rpc-url "$RPC") (expected $(addr NetAccountant))"

if [[ -z ${SKIP_SMOKE:-} ]]; then
  send "4/4 smoke: registered add + remove" "$EOA" $OUT/smoke.hex
  sleep 3
  BLOCK=$(cast block-number --rpc-url "$RPC")
  N=$(cast logs --from-block $((BLOCK - 60)) --address "$HOOK" \
    'RangeDeregistered(bytes32,bytes32,int24,int24)' \
    --rpc-url "$RPC" --json | jq length)
  [[ $N -gt 0 ]] && echo "RangeDeregistered seen ($N)" || { echo "no RangeDeregistered log"; exit 1; }
fi

echo "== done. deploy block ~ $(cast block-number --rpc-url "$RPC") =="
echo "$LOG" | sed -n '/^  EOA /,/^  poolId/p'; echo "$LOG" | awk '/^  poolId/{getline; print}'
