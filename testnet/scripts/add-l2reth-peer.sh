#!/usr/bin/env bash
set -Eeuo pipefail

DEFAULT_ENODE='enode://90b1d52f52cfd40d9431594601393da6dd083d3ea133d2cecb0e9788371c753f6893512033a8854cd0f11a15df014d6d63007d3381c442d124994becef5fdf04@dogeos-testnet-cluster-b-reth-0-5c7f5d78956842a9.elb.us-west-2.amazonaws.com:30303'

usage() {
  cat <<'EOF'
Hot-add or replace a trusted peer on a running dogeos-rpc-package Reth node.

The script does not restart the container and does not modify the database. It
uses Reth's local IPC admin API, resolves the enode hostname to a reachable IPv4
address, removes any old endpoint with the same node ID, adds the new endpoint,
and waits briefly for a P2P connection.

Usage (in the testnet directory, as a user that may run docker):
  ./scripts/add-l2reth-peer.sh [ENODE]

The current l2-reth-bootnode-0 public enode is used when ENODE is omitted. You can
also set NEW_ENODE instead of passing an argument.

Optional environment variables:
  L2RETH_CONTAINER       Docker container name or ID (default: this
                         directory's l2reth-node container, from docker compose)
  PEER_CONNECT_TIMEOUT   TCP probe timeout in seconds (default: 3)
  PEER_VERIFY_TIMEOUT    P2P verification timeout in seconds (default: 30)

Needs only Docker and Bash on the host: the IPC client (socat) and jq run in
the toolbox image, which mounts the node's IPC socket volume (/run/reth).
EOF
}

fail() {
  echo "ERROR: $1" >&2
  exit "${2:-1}"
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if (( $# > 1 )); then
  usage >&2
  exit 2
fi

NETWORK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=testnet/scripts/lib/toolbox.sh
. "$NETWORK_DIR/scripts/lib/toolbox.sh"

# The node's IPC socket, as the toolbox container sees it.
IPC_DIR=/run/reth
host_ipc="$IPC_DIR/reth.ipc"
requested_enode="${1:-${NEW_ENODE:-$DEFAULT_ENODE}}"
connect_timeout="${PEER_CONNECT_TIMEOUT:-3}"
verify_timeout="${PEER_VERIFY_TIMEOUT:-30}"

if ! in_toolbox; then
  command -v docker >/dev/null 2>&1 || fail "docker is required"

  # Compose names the container <project>-l2reth-node-1; ask Compose for it.
  container="${L2RETH_CONTAINER:-$(docker compose --project-directory "$NETWORK_DIR" ps -q l2reth-node 2>/dev/null || true)}"
  [ -n "$container" ] || fail "no running l2reth-node container for $NETWORK_DIR; set L2RETH_CONTAINER"

  if [[ "$requested_enode" =~ [[:space:]] ]]; then
    echo "ERROR: the enode contains whitespace or an embedded line break" >&2
    printf 'Value: %q\n' "$requested_enode" >&2
    exit 2
  fi

  running="$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || true)"
  [[ "$running" == "true" ]] || fail "container '$container' does not exist or is not running"

  ipc_volume="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "'"$IPC_DIR"'"}}{{.Name}}{{end}}{{end}}' "$container")"
  [ -n "$ipc_volume" ] ||
    fail "container '$container' has no IPC volume at $IPC_DIR; recreate it with this package's
compose file first: docker compose up -d l2reth-node"

  echo "Container:       $container"
  echo "IPC volume:      $ipc_volume"
  # The rest runs in the toolbox image as root, the owner of the socket that
  # Reth creates; the container has no capabilities and no other host access.
  status=0
  toolbox_run --root --network host --volume "source=$ipc_volume,target=$IPC_DIR" -- \
    env PEER_CONNECT_TIMEOUT="$connect_timeout" PEER_VERIFY_TIMEOUT="$verify_timeout" \
    bash "$NETWORK_DIR/scripts/add-l2reth-peer.sh" "$requested_enode" || status=$?
  exit "$status"
fi

[[ -S "$host_ipc" ]] || fail "Reth IPC socket not found at $host_ipc; is l2reth-node running this package's entrypoint?"
echo "Requested enode: $requested_enode"

# Parse enode://<128-hex node ID>@<host>:<port>[?discport=...].
enode_pattern='^enode://([^@/?#]*)@(\[[^]/?#]*\]|[^]:/?#[]*)(:([^/?#]*))?([/?#].*)?$'
if [[ "$requested_enode" != enode://* ]]; then
  fail "peer URL must use the enode:// scheme" 2
fi
[[ "$requested_enode" =~ $enode_pattern ]] || fail "enode must contain a hostname/IP and port" 2
node_id="${BASH_REMATCH[1]}"
host="${BASH_REMATCH[2]}"
port="${BASH_REMATCH[4]}"
[[ "$node_id" =~ ^[0-9a-fA-F]{128}$ ]] ||
  fail "enode node ID must contain exactly 128 hexadecimal characters" 2
host="${host#[}"
host="${host%]}"
[ -n "$host" ] && [ -n "$port" ] || fail "enode must contain a hostname/IP and port" 2
[[ "$port" =~ ^[0-9]+$ ]] && [ "$((10#$port))" -le 65535 ] ||
  fail "invalid enode endpoint: port out of range 0-65535" 2
port="$((10#$port))"

mapfile -t addresses < <(getent ahostsv4 "$host" 2>/dev/null | awk '$2 == "STREAM" && !seen[$1]++ { print $1 }')
[ "${#addresses[@]}" -gt 0 ] || fail "cannot resolve $host"
echo "Resolved IPv4:   $(IFS=,; printf '%s' "${addresses[*]}" | sed 's/,/, /g')"

selected_ip=""
errors=""
for ip in "${addresses[@]}"; do
  if timeout "$connect_timeout" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$ip" "$port" 2>/dev/null; then
    selected_ip="$ip"
    break
  fi
  errors+=$'\n'"  $ip:$port: connection failed or timed out"
done
[ -n "$selected_ip" ] || fail "none of the resolved P2P endpoints is reachable:$errors"

# Reth versions differ in their support for DNS names in admin_* peer methods.
# Use the verified NLB frontend IP for the runtime IPC update.
runtime_enode="enode://$node_id@$selected_ip:$port"
echo "Reachable IP:    $selected_ip:$port"
echo "Runtime enode:   $runtime_enode"

request_id=0

# ipc_rpc <method> <params-json>: print the JSON-RPC response object. Reth
# answers each IPC request with one newline-terminated JSON document.
ipc_rpc() {
  local method="$1" params="$2" payload response="" line deadline
  request_id=$((request_id + 1))
  payload="$(jq -nc --arg method "$method" --argjson params "$params" --argjson id "$request_id" \
    '{jsonrpc: "2.0", id: $id, method: $method, params: $params}')"
  coproc IPC { exec socat -t 15 - "UNIX-CONNECT:$host_ipc" 2>/dev/null; }
  printf '%s\n' "$payload" >&"${IPC[1]}"
  deadline=$((SECONDS + 15))
  while [ "$SECONDS" -lt "$deadline" ] && [ "${#response}" -lt 16777216 ]; do
    IFS= read -r -t 15 line <&"${IPC[0]}" || break
    response+="$line"
    if jq -e 'type == "object"' >/dev/null 2>&1 <<<"$response"; then
      kill "$IPC_PID" 2>/dev/null || true
      wait "$IPC_PID" 2>/dev/null || true
      printf '%s\n' "$response"
      return 0
    fi
  done
  kill "$IPC_PID" 2>/dev/null || true
  wait "$IPC_PID" 2>/dev/null || true
  fail "IPC returned no complete JSON response for $method"
}

# call <method> <params-json> [required]
call() {
  local response
  response="$(ipc_rpc "$1" "$2")" || exit 1
  if jq -e 'has("error")' >/dev/null <<<"$response"; then
    if [ -n "${3:-}" ]; then
      echo "ERROR: $1: $(jq -c '.error' <<<"$response")"
      exit 1
    fi
    echo "WARNING: $1: $(jq -c '.error' <<<"$response")"
  else
    echo "$1: $(jq -c '.result' <<<"$response")"
  fi
}

params="$(jq -nc --arg enode "$runtime_enode" '[$enode]')"
# Removal is keyed by node identity, so the reachable replacement endpoint can
# remove an older DNS/IP entry carrying the same public key.
call admin_removePeer "$params"
call admin_removeTrustedPeer "$params"
call admin_addPeer "$params" required
call admin_addTrustedPeer "$params" required

deadline=$((SECONDS + ${verify_timeout%.*}))
while :; do
  peers_response="$(ipc_rpc admin_peers '[]')" || exit 1
  if jq -e 'has("error")' >/dev/null <<<"$peers_response"; then
    fail "admin_peers failed: $(jq -c '.error' <<<"$peers_response")"
  fi
  matching="$(jq --arg id "$(printf '%s' "$node_id" | tr 'A-F' 'a-f')" \
    '[(.result // [])[] | select((.enode // "" | tostring | ascii_downcase) | contains($id))]' <<<"$peers_response")"
  if [ "$(jq 'length' <<<"$matching")" -gt 0 ]; then
    echo "Connected peer:"
    printf '%s\n' "$matching"
    echo "SUCCESS: the Reth node is connected to the replacement peer"
    break
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    peer_count="$(ipc_rpc net_peerCount '[]')" || exit 1
    echo "Current net_peerCount response: $(jq -c . <<<"$peer_count")"
    fail "the peer was injected but did not connect before the verification timeout; check client logs for genesis/network/handshake errors" 3
  fi
  sleep 2
done

cat <<'EOF'

NOTE: this is a runtime update. A container restart restores the peers in
config/l2reth.env, which package updates maintain.
EOF
