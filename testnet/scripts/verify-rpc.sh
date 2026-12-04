#!/usr/bin/env bash
# Read-only L2 RPC comparison against a same-network reference.
#
# Usage (in this network directory):
#   ./scripts/verify-rpc.sh [--local-url URL] [--reference-url URL] [--max-lag N]
#                           [--samples N] [--interval SECONDS] [--block-number N]
#
# Defaults: --local-url http://127.0.0.1:8545, the published reference RPC,
# --max-lag 5 (maximum absolute head difference), --samples 3 and --interval 30.
# --block-number is an optional known block to compare, in decimal. Runs in the
# toolbox image (curl, jq) with host networking.
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C

VR_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=lib/env.sh
. "$VR_ROOT/scripts/lib/env.sh"

DEFAULT_REFERENCE="https://rpc.testnet.dogeos.com"

# Operator-facing failures never contain a provider URL or response body.
check_fail() {
  echo "FAIL: $*" >&2
  exit 1
}

fail() {
  check_fail "$@"
}

# vr_rpc <url> <label> <method> [params-json]: print the JSON result.
vr_rpc() {
  local url="$1" label="$2" method="$3" params="${4:-[]}" body code status reply
  local prefix="$label $method"
  [[ "$url" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/?#@:]?[^/?#]*[^/?#@:]+ ]] ||
    check_fail "$label: configure an HTTP(S) RPC URL"
  body="$(mktemp)"
  status=0
  code="$(jqx -nc --arg method "$method" --argjson params "$params" \
      '{jsonrpc: "2.0", id: 1, method: $method, params: $params}' |
    curl -s -o "$body" -w '%{http_code}' --max-time 15 -H 'Content-Type: application/json' \
      --data-binary @- "$url" 2>/dev/null)" || status=$?
  reply="$(cat "$body" 2>/dev/null || true)"
  rm -f "$body"
  if [ "$status" -ne 0 ] || [ -z "$code" ] || [ "$code" = 000 ]; then
    check_fail "$prefix: connection, timeout or invalid JSON; check endpoint availability"
  fi
  case "$code" in
    2??) ;;
    *) check_fail "$prefix: HTTP $code; check provider access/rate limits" ;;
  esac
  jqx -e . >/dev/null 2>&1 <<<"$reply" ||
    check_fail "$prefix: connection, timeout or invalid JSON; check endpoint availability"
  jqx -e 'type == "object" and ((.error // null) | . == null or . == false) and (.result != null)' \
    >/dev/null 2>&1 <<<"$reply" ||
    check_fail "$prefix: JSON-RPC error or missing result; check method support"
  jqx -c '.result' <<<"$reply"
}

# vr_quantity <json-value> <label>: print a hexadecimal RPC quantity as decimal.
vr_quantity() {
  local value
  value="$(jqx -r 'if type == "string" then . else "" end' <<<"$1")"
  [[ "$value" =~ ^0x[0-9a-fA-F]+$ ]] && [ "${#value}" -le 17 ] ||
    check_fail "$2: expected a hexadecimal RPC quantity"
  echo $((16#${value#0x}))
}

# vr_sample <local> <reference> <expected-chain-id> <max-lag> [block-number]:
# set VR_LOCAL_HEIGHT and VR_REFERENCE_HEIGHT.
vr_sample() {
  local local_url="$1" reference_url="$2" expected="$3" max_lag="$4" block_number="${5:-}"
  local label url reply chain heights=() lag height block value hashes=()
  for label in local reference; do
    if [ "$label" = local ]; then url="$local_url"; else url="$reference_url"; fi
    reply="$(vr_rpc "$url" "$label" eth_chainId)" || exit 1
    chain="$(vr_quantity "$reply" "$label chain ID")" || exit 1
    [ "$chain" = "$expected" ] || check_fail "$label: chain ID $chain, expected $expected; check network/URL"
    reply="$(vr_rpc "$url" "$label" eth_syncing)" || exit 1
    [ "$reply" = false ] || check_fail "$label: reports syncing; wait for catch-up or use a healthy reference"
    reply="$(vr_rpc "$url" "$label" eth_blockNumber)" || exit 1
    heights+=("$(vr_quantity "$reply" "$label height")") || exit 1
  done
  lag=$((heights[1] - heights[0]))
  echo "local=${heights[0]} reference=${heights[1]} reference-minus-local=$lag blocks"
  if [ "${lag#-}" -gt "$max_lag" ]; then
    check_fail "head difference exceeds $max_lag blocks; wait for local catch-up or check a lagging reference"
  fi
  local lowest=$((heights[0] < heights[1] ? heights[0] : heights[1]))
  if [ -n "$block_number" ]; then
    height=$((10#$block_number))
  else
    height=$((lowest - 20 > 0 ? lowest - 20 : 0))
  fi
  [ "$height" -ge 0 ] && [ "$height" -le "$lowest" ] ||
    check_fail "selected block is outside the shared history; choose a lower block"
  for label in local reference; do
    if [ "$label" = local ]; then url="$local_url"; else url="$reference_url"; fi
    block="$(vr_rpc "$url" "$label" eth_getBlockByNumber "[\"$(printf '0x%x' "$height")\", false]")" || exit 1
    value="$(jqx -r 'if type == "object" and (.hash | type) == "string" then .hash else "" end' <<<"$block")"
    [[ "$value" =~ ^0x[0-9a-fA-F]{64}$ ]] || check_fail "$label: missing/invalid block hash at $height"
    hashes+=("$(printf '%s' "$value" | tr 'A-F' 'a-f')")
  done
  [ "${hashes[0]}" = "${hashes[1]}" ] ||
    check_fail "block hash mismatch at $height; keep node out of service and investigate reorg/network/reference"
  echo "PASS sample: chain ID, sync status, head difference and block $height hash match"
  VR_LOCAL_HEIGHT="${heights[0]}"
  VR_REFERENCE_HEIGHT="${heights[1]}"
}

vr_main() {
  local local_url="http://127.0.0.1:8545" reference_url="$DEFAULT_REFERENCE" max_lag=5 samples=3
  local interval=30 block_number="" expected i first="" last=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --local-url|--reference-url|--max-lag|--samples|--interval|--block-number)
        [ $# -ge 2 ] || check_fail "$1 needs a value"
        case "$1" in
          --local-url) local_url="$2" ;;
          --reference-url) reference_url="$2" ;;
          --max-lag) max_lag="$2" ;;
          --samples) samples="$2" ;;
          --interval) interval="$2" ;;
          --block-number) block_number="$2" ;;
        esac
        shift ;;
      -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
      *) check_fail "unknown argument: $1" ;;
    esac
    shift
  done
  [ -n "$reference_url" ] ||
    check_fail "mainnet reference RPC is not published; supply --reference-url after release"
  [[ "$max_lag" =~ ^[0-9]+$ ]] && [[ "$samples" =~ ^[0-9]+$ ]] && [ "$((10#$samples))" -ge 1 ] &&
    [[ "$interval" =~ ^([0-9]+(\.[0-9]*)?|\.[0-9]+)$ ]] ||
    check_fail "max-lag/interval must be nonnegative and samples must be positive"
  max_lag=$((10#$max_lag))
  samples=$((10#$samples))
  [ -z "$block_number" ] || [[ "$block_number" =~ ^[0-9]+$ ]] ||
    check_fail "block-number must be a nonnegative decimal integer"
  [ -z "$block_number" ] || block_number=$((10#$block_number))
  expected="$(jqx -r '.config.chainId | if type == "number" then . else error("missing") end' \
    <"$VR_ROOT/config/l2reth-genesis.json" 2>/dev/null)" ||
    check_fail "package genesis is missing or invalid; complete release configuration first"
  for ((i = 0; i < samples; i++)); do
    [ "$i" -eq 0 ] || sleep "$interval"
    vr_sample "$local_url" "$reference_url" "$expected" "$max_lag" "$block_number"
    last="$VR_LOCAL_HEIGHT $VR_REFERENCE_HEIGHT"
    : "${first:=$last}"
  done
  if [ "$samples" -gt 1 ]; then
    if [ "${last% *}" -le "${first% *}" ] || [ "${last#* }" -le "${first#* }" ]; then
      check_fail "head advancement was not observed on both nodes; extend the observation window and check reference/network activity"
    fi
  fi
  echo "PASS: $samples sample(s). This checks observed sync, not finality or ongoing availability."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  trap 'echo "Interrupted; verification did not complete." >&2; exit 130' INT
  # Host networking, so local URLs such as http://127.0.0.1:8545 work.
  toolbox_reexec host "${BASH_SOURCE[0]}" "$@"
  vr_main "$@"
fi
