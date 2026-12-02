#!/usr/bin/env bash
# Step-by-step LP demo (script/Demo.s.sol): your own token pair and pool, a vault run by a curator,
# a simulated market, then a withdraw that shows your fees and the curator's cut.
# Usage: script/demo.sh [--broadcast] [NAME]
#        Without --broadcast it runs on a local anvil fork of RPC_URL (anvil test keys, time is warped).
#        With --broadcast it sends real txs to RPC_URL and waits in real time (about 3 min).
# Env:   PRIVATE_KEY (you, the LP) and CURATOR_PRIVATE_KEY (curator and trader), required with --broadcast,
#        DEMO_HOOK (default: the 30/30/60 NetHook on Unichain Sepolia), RPC_URL (default https://sepolia.unichain.org),
#        PORT (fork port, default 8547), YES=1 to skip the pauses.
set -euo pipefail
cd "$(dirname "$0")/.."

LIVE="" NAME=""
for arg in "$@"; do
  case $arg in
    --broadcast) LIVE=1 ;;
    -*) echo "unknown flag $arg"; exit 1 ;;
    *) NAME=$arg ;;
  esac
done

B=$'\e[1m' D=$'\e[2m' G=$'\e[32m' C=$'\e[36m' Y=$'\e[33m' M=$'\e[35m' X=$'\e[31m' R=$'\e[0m' EL=$'\e[K'
TTY=1
[[ -t 1 ]] || { TTY=""; B='' D='' G='' C='' Y='' M='' X='' R='' EL=''; }

UPSTREAM="${RPC_URL:-https://sepolia.unichain.org}"
export DEMO_HOOK="${DEMO_HOOK:-0xfAbB22D16e426bD5eD882f9eFA9F00EF15a29f80}"
LOG=$(mktemp)
ANVIL_PID=""
trap 'rc=$?; rm -f "$LOG"; [[ -z $ANVIL_PID ]] || kill "$ANVIL_PID" 2>/dev/null; [[ -z $TTY ]] || printf "\e[?25h"; exit $rc' EXIT

spin() { # spin <title> <command...>: run the command with a spinner, output in $LOG
  local title=$1; shift
  "$@" >"$LOG" 2>&1 &
  local pid=$! i=0 rc=0
  local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  if [[ -n $TTY ]]; then
    printf '\e[?25l'
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s...%s' "$C" "${frames[i++ % 10]}" "$R" "$title" "$EL"
      sleep 0.08
    done
    printf '\r%s\e[?25h' "$EL"
  fi
  wait "$pid" || rc=$?
  return $rc
}

ok() { printf '  %s✔%s %s%s%s%s\n' "$G" "$R" "$B" "$1" "$R" "${2:+  $D$2$R}"; }
note() { printf '      %s%s%s\n' "$D" "$1" "$R"; }
fail() { printf '  %s✘ %s%s\n' "$X" "$1" "$R"; tail -40 "$LOG"; exit 1; }
header() { printf '\n%s%s%s\n' "$B$M" "$1" "$R"; }
pause() { [[ -n ${YES:-} ]] || read -rp "$(printf '\n  %spress Enter to %s...%s ' "$D" "$1" "$R")" _; }

wait_s() { # wait_s <seconds> <reason>
  local s=$1
  ((s > 0)) || return 0
  if [[ -z $LIVE ]]; then
    cast rpc evm_increaseTime "$s" --rpc-url "$RPC" >/dev/null
    cast rpc evm_mine --rpc-url "$RPC" >/dev/null
    printf '  %s⏩ %s (+%ss, warped)%s\n' "$D" "$2" "$s" "$R"
    return
  fi
  for ((i = s; i > 0; i--)); do
    [[ -z $TTY ]] || printf '\r  %s⏳ %s  %ss%s%s' "$Y" "$2" "$i" "$R" "$EL"
    sleep 1
  done
  printf '\r  %s⏳ %s  done%s%s\n' "$D" "$2" "$R" "$EL"
}

forge_phase() { forge script script/Demo.s.sol --sig "$1" "${@:2}" --rpc-url "$RPC" --broadcast --slow --gas-estimate-multiplier 200 ${LIVE:---start-fresh}; }

phase() { # phase <title> <sig> [args...]: sets LOGS, NTX, LAST_HASH
  local title=$1 sig=$2; shift 2
  spin "$title" forge_phase "$sig" "$@" || fail "$title failed"
  local file="broadcast/Demo.s.sol/$CHAIN/${sig%%(*}-latest.json"
  [[ -f $file ]] || fail "no broadcast file $file"
  local bad
  bad=$(jq -r '[.receipts[] | select(.status != "0x1") | .transactionHash] | join(" ")' "$file")
  [[ -z $bad ]] || fail "reverted: $bad"
  LOGS=$(sed -n '/== Logs ==/,/^$/p' "$LOG" | sed '1d;/^$/d;s/^ *//')
  NTX=$(jq '.transactions | length' "$file")
  LAST_HASH=$(jq -r '.transactions[-1].hash' "$file")
}

txs() { [[ $1 == 1 ]] && echo "1 tx" || echo "$1 txs"; }

link() { [[ -n $EXPLORER ]] && echo "$EXPLORER$1" || echo "$1"; }

if [[ -n $LIVE ]]; then
  RPC=$UPSTREAM
  [[ -n ${PRIVATE_KEY:-} && -n ${CURATOR_PRIVATE_KEY:-} ]] || {
    echo "--broadcast needs PRIVATE_KEY (LP) and CURATOR_PRIVATE_KEY"
    exit 1
  }
  export DEMO_STATE="${DEMO_STATE:-broadcast/demo/state.json}"
else
  PORT="${PORT:-8547}"
  RPC="http://127.0.0.1:$PORT"
  ! cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 || { echo "port $PORT is busy: set PORT"; exit 1; }
  PRIVATE_KEY="${PRIVATE_KEY:-0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d}"
  CURATOR_PRIVATE_KEY="${CURATOR_PRIVATE_KEY:-0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a}"
  export DEMO_STATE="${DEMO_STATE:-broadcast/demo/fork-state.json}"
fi
export PRIVATE_KEY CURATOR_PRIVATE_KEY
export DEMO_RESULT="${DEMO_STATE%.json}-result.json"
mkdir -p "$(dirname "$DEMO_STATE")"
rm -f "$DEMO_RESULT"

if [[ -z $NAME ]]; then read -rp "$(printf '%sWhat should we call you?%s (max 5 letters/digits) ' "$B" "$R")" NAME; fi
NAME=$(tr a-z A-Z <<<"$NAME")
[[ $NAME =~ ^[A-Z0-9]{1,5}$ ]] || { echo "name must be 1-5 letters or digits"; exit 1; }

header "👋 Hello $NAME"
if [[ -z $LIVE ]]; then
  start_fork() {
    anvil --fork-url "$UPSTREAM" --port "$PORT" --silent &
    echo $! >"$LOG.pid"
    for _ in $(seq 60); do cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && return 0; sleep 0.5; done
    return 1
  }
  start_fork >/dev/null 2>&1 &
  wait $! || { echo "anvil fork did not start"; exit 1; }
  ANVIL_PID=$(cat "$LOG.pid"); rm -f "$LOG.pid"
  ok "Local fork ready" "fork of $UPSTREAM, nothing is sent on-chain. Pass --broadcast to run live."
else
  ok "Live on chain $(cast chain-id --rpc-url "$RPC")" "$RPC"
fi
CHAIN=$(cast chain-id --rpc-url "$RPC")
[[ -n $LIVE && $CHAIN == 1301 ]] && EXPLORER=https://sepolia.uniscan.xyz/tx/ || EXPLORER=""
LP=$(cast wallet address --private-key "$PRIVATE_KEY")
CURATOR=$(cast wallet address --private-key "$CURATOR_PRIVATE_KEY")
W=$(cast call "$DEMO_HOOK" "WINDOW_HIGH_FEE()(uint32)" --rpc-url "$RPC")
MIN_HOLD=$(cast call "$DEMO_HOOK" "minHold(uint256)(uint256)" "$W" --rpc-url "$RPC" | awk '{print $1}')
for a in "you:$LP" "curator:$CURATOR"; do
  bal=$(cast balance "${a#*:}" --ether --rpc-url "$RPC")
  [[ $bal != 0 && $bal != 0.000000000000000000 ]] || { echo "  ${a%%:*} (${a#*:}) has no ETH"; exit 1; }
  note "$(printf '%-8s %s  %.4f ETH' "${a%%:*}" "${a#*:}" "$bal")"
done
note "hook $DEMO_HOOK  (price window ${W}s, minimum hold ${MIN_HOLD}s)"
pause "create your pool"

header "1 · Preparing your pool"
phase "Deploying $NAME tokens, pool and vault" "prepare(string)" "$NAME"
ok "Your pool is ready" "$(txs "$NTX")"
grep -E '^(deployed|created pool)' <<<"$LOGS" | while read -r l; do note "$l"; done
pause "add your liquidity"

header "2 · Adding your liquidity"
phase "Depositing into the vault" "deposit()"
DEPOSIT_HASH=$LAST_HASH
ENTRY=$(cast block latest -f timestamp --rpc-url "$RPC")
ok "Deposited" "$(txs "$NTX")"
while read -r l; do note "$l"; done <<<"$LOGS"
pause "start the market simulation"

header "3 · Market simulation"
note "a trader sells and buys back each round (fees for the vault); the curator rebalances once"
for i in 1 2 3 4 5 6 7 8; do
  phase "Round $i/8: trader swapping" "round(uint256)" "$i"
  ticks=$(sed -n 's/^tick //p' <<<"$LOGS" | sed 's/ -> / → /g')
  fees=$(sed -n 's/.*vault fees \([0-9.]*\).*LVR \([0-9.]*\).*/fees \1 · LVR \2/p' <<<"$LOGS")
  ok "Round $i/8" "tick $ticks   $fees"
  if ((i == 4)); then
    phase "Curator rebalancing" "rebalance()"
    ok "Curator rebalanced" "range narrowed to [-960, 960)"
  fi
  ((i == 8)) || wait_s 8 "market pause"
done
NOW=$(cast block latest -f timestamp --rpc-url "$RPC")
wait_s $((ENTRY + MIN_HOLD + 1 - NOW)) "minimum hold (${MIN_HOLD}s)"
wait_s $((W + 1)) "quiet window so the mean price settles"
phase "Closing the price window" "poke()"
wait_s 2 "next block"
phase "Closing the price window" "poke()"
ok "Price window closed" "$(sed -n 's/^meter poked, //p' <<<"$LOGS")"
pause "withdraw and see your fees"

header "4 · Payout"
phase "Withdrawing your liquidity" "payout()"
WITHDRAW_HASH=$LAST_HASH
ok "Withdrawn" "$(txs "$NTX")"

r() { jq -r ".$1" "$DEMO_RESULT"; }
S0=$(r sym0) S1=$(r sym1)
WIDTH=67
line() { local s=""; for ((k = 0; k < WIDTH; k++)); do s+="─"; done; printf '  %s%s%s%s%s\n' "$C" "$1" "$s" "$2" "$R"; }
row() { printf '  %s│%s  %-28s %s%-35s%s %s│%s\n' "$C" "$R" "$1" "${3:-}" "$2" "$R" "$C" "$R"; }
title() { printf '  %s│%s  %s%-64s%s %s│%s\n' "$C" "$R" "$B" "$1" "$R" "$C" "$R"; }
blank() { row "" ""; }

echo
line "╭" "╮"
title "$NAME, here is how your liquidity did"
line "├" "┤"
row "You deposited" "$(r deposited0) $S0 + $(r deposited1) $S1"
row "You withdrew" "$(r received0) $S0 + $(r received1) $S1"
blank
row "Fees earned by the vault" "+$(r vaultFees)" "$G"
row "LVR (lost to arbitrage)" "-$(r vaultLvr)" "$X"
row "Rebalance cost" "-$(r rebalanceCost)" "$X"
row "Vault net" "$(r netVault)"
row "Full-range benchmark net" "$(r netBenchmark)" "$D"
row "Excess over the benchmark" "$(r excess)" "$B"
blank
row "Curator cut ($(r perfPct)% of excess)" "$(r cut0) $S0 + $(r cut1) $S1" "$Y"
row "Your profit after the cut" "+$(r profitAfterCut)" "$B$G"
line "╰" "╯"
note "values in $S0 at the pool's mean price (about 1 $S1 per $S0)"

header "Your transactions"
printf '  %-10s %s\n' "deposit" "$(link "$DEPOSIT_HASH")"
printf '  %-10s %s\n' "withdraw" "$(link "$WITHDRAW_HASH")"
echo
