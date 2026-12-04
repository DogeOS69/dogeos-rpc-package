#!/usr/bin/env bash
# Initialize, migrate or check the persistent L2Reth P2P private-key file.
#
# Usage (in this network directory):
#   ./scripts/p2p-identity.sh init [--env-file FILE] [--import-key FILE]
#   ./scripts/p2p-identity.sh check [--env-file FILE]
#
# The private key is never printed. Needs bash, docker with Compose, flock and
# GNU coreutils; jq runs from the toolbox image (scripts/lib/toolbox.sh).
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C

P2P_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=lib/env.sh
. "$P2P_ROOT/scripts/lib/env.sh"

KEY_TARGET="/run/dogeos/l2reth-p2p.key"
# secp256k1 group order, lowercase hex. Keys are compared as 64-digit strings.
ORDER="fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141"
ZERO="0000000000000000000000000000000000000000000000000000000000000000"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

permission_fail() {
  # A local path, never key material.
  fail "permission denied: $1. Run every script as the user that owns DATA_ROOT" \
    "(the user that created it and ran p2p-identity.sh init); see docs/p2p-identity.md"
}

# prepare_data_root <dir>: create DATA_ROOT and the Dogecoin, L2Reth and L1 Interface
# data directories as the invoking user. Otherwise Docker creates them as root
# at first start, and later script runs (restore, journal, lock) would need
# root. Existing directories are left as they are.
prepare_data_root() {
  local root="$1" dir owner
  mkdir -p "$root" 2>/dev/null || permission_fail "$root"
  if [ ! -w "$root" ] || [ ! -x "$root" ]; then
    owner="$(stat -c %U "$root" 2>/dev/null || echo another user)"
    fail "DATA_ROOT $root belongs to $owner and is not writable by $(id -un)." \
      "Run the scripts as $owner, or give the directory to this user once:" \
      "sudo chown $(id -un): $root"
  fi
  for dir in dogecoin l2reth l1-interface; do
    [ -e "$root/$dir" ] || [ -L "$root/$dir" ] || mkdir "$root/$dir" 2>/dev/null ||
      permission_fail "$root/$dir"
  done
}

# is_within <path> <base>: whether path is base or below it.
is_within() {
  [ "$1" = "$2" ] || case "$1" in "${2%/}"/*) true ;; *) false ;; esac
}

# p2p_settings: read the resolved Compose configuration on stdin and set
# KEY_PATH and L2_DATA_PATH (both absolute, normalized).
p2p_settings() {
  local config fields data key_type key_ro key_create key_source flag
  config="$(cat)"
  fields="$(printf '%s' "$config" | jqx -r --arg target "$KEY_TARGET" '
    .services["l2reth-node"] as $s
    | ($s.volumes // []) as $m
    | ([$m[] | select(.target == "/l2reth" and .type == "bind")] | first | .source // "") as $data
    | ([$m[] | select(.target == $target)] | first) as $key
    | [$data, ($key.type // ""), (($key.read_only // false) | tostring),
       (($key.bind.create_host_path // false) | tostring), ($key.source // ""),
       ($s.environment.L2RETH_EXTRA_ARGS // "")] | @json')" ||
    fail "cannot read the l2reth-node configuration"
  data="$(jqx -r '.[0]' <<<"$fields")"
  key_type="$(jqx -r '.[1]' <<<"$fields")"
  key_ro="$(jqx -r '.[2]' <<<"$fields")"
  key_create="$(jqx -r '.[3]' <<<"$fields")"
  key_source="$(jqx -r '.[4]' <<<"$fields")"
  P2P_EXTRA_ARGS="$(jqx -r '.[5]' <<<"$fields")"
  [ -n "$data" ] || fail "l2reth-node must bind-mount its data at /l2reth"
  # Compose JSON omits create_host_path when false (but emits true for short mounts).
  [ "$key_type" = bind ] && [ "$key_ro" = true ] && [ "$key_create" = false ] ||
    fail "P2P key must use the package's read-only file mount (create_host_path: false)"
  case "$key_source" in
    /*) ;;
    *) fail "P2P key path must be absolute and not a symlink" ;;
  esac
  [ ! -L "$key_source" ] || fail "P2P key path must be absolute and not a symlink"
  L2_DATA_PATH="$(realpath -m "$data")"
  KEY_PATH="$(realpath -m "$key_source")"
  local repo
  repo="$(realpath -m "$P2P_ROOT/..")"
  if is_within "$KEY_PATH" "$repo" || case "$KEY_PATH" in /path/to/*) true ;; *) false ;; esac; then
    fail "P2P key path $KEY_PATH is a placeholder or inside the repository. Set DATA_ROOT (or" \
      "L2RETH_P2P_KEY_FILE) in .env to an absolute path outside the repository; a relative" \
      "path resolves against this network directory. See CHANGELOG.md for existing nodes"
  fi
  # Reset/restore replaces these trees. Never put the identity in one of them.
  local name parent
  parent="$(dirname "$L2_DATA_PATH")"
  for name in l2reth l1-interface dogecoin .snapshot-cache; do
    ! is_within "$KEY_PATH" "$parent/$name" ||
      fail "P2P key must be outside chain data and snapshot cache directories"
  done
  for flag in $P2P_EXTRA_ARGS; do
    case "${flag%%=*}" in
      --p2p-secret-key*|--nat|--port|--discovery.port|--instance|--with-unused-ports)
        fail "remove P2P identity/NAT/port overrides from L2RETH_EXTRA_ARGS; use the dedicated settings" ;;
    esac
  done
}

# read_key <path> [import]: print the normalized lowercase key. A key in place
# must be exactly 64 hex characters with mode 0600/0400; an imported key may
# carry surrounding whitespace and a 0x prefix.
read_key() {
  local path="$1" importing="${2:-}" size mode raw
  [ ! -L "$path" ] && [ -f "$path" ] ||
    fail "P2P key is missing/not a regular file; run p2p-identity.sh init first"
  size="$(stat -c %s "$path")" || fail "cannot read the P2P key file"
  [ "$size" -le 128 ] || fail "invalid P2P key file"
  if [ -z "$importing" ]; then
    mode="$(stat -c %a "$path")"
    [ "$mode" = 600 ] || [ "$mode" = 400 ] || fail "P2P key permissions must be 0600 (or 0400)"
  fi
  [ -r "$path" ] || permission_fail "$path"
  if [ -n "$importing" ]; then
    raw="$(tr -d '\000' <"$path")"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    raw="${raw#0x}"
  else
    # Command substitution drops trailing newlines; the size check catches them.
    [ "$size" -eq 64 ] ||
      fail "P2P key must contain exactly 64 hex characters without a prefix/newline; import existing keys with init --import-key"
    raw="$(cat "$path")"
  fi
  [[ "$raw" =~ ^[0-9a-fA-F]{64}$ ]] ||
    fail "P2P key must contain exactly 64 hex characters without a prefix/newline; import existing keys with init --import-key"
  raw="$(printf '%s' "$raw" | tr 'A-F' 'a-f')"
  [ "$raw" != "$ZERO" ] && [[ "$raw" < "$ORDER" ]] || fail "P2P key is not a valid secp256k1 scalar"
  printf '%s' "$raw"
}

# random_key: a uniformly random scalar in [1, ORDER - 1].
random_key() {
  local raw
  while :; do
    raw="$(od -An -vtx1 -N32 /dev/urandom | tr -d ' \n')"
    if [ "${#raw}" -eq 64 ] && [ "$raw" != "$ZERO" ] && [[ "$raw" < "$ORDER" ]]; then
      printf '%s' "$raw"
      return
    fi
  done
}

# has_chain_data <l2-data-dir>: whether it holds anything but the genesis mountpoint.
has_chain_data() {
  local found
  [ -d "$1" ] || return 1
  [ -r "$1" ] && [ -x "$1" ] || permission_fail "$1"
  found="$(find -H "$1" -mindepth 1 -maxdepth 1 ! -name genesis -print -quit 2>/dev/null)" ||
    permission_fail "$1"
  [ -n "$found" ]
}

# initialize <key-path> <l2-data-dir> [import-file]: create or keep the key;
# prints what happened. Never overwrites an existing key.
initialize() {
  local path="$1" data="$2" import_key="${3:-}" parent raw note legacy temporary lock_fd
  parent="$(dirname "$path")"
  mkdir -p "$(dirname "$parent")" 2>/dev/null || permission_fail "$(dirname "$parent")"
  [ -d "$parent" ] || mkdir -m 700 "$parent" 2>/dev/null || permission_fail "$parent"
  { exec {lock_fd}>>"$parent/.p2p-identity.lock"; } 2>/dev/null || permission_fail "$parent"
  flock "$lock_fd"
  if [ -e "$path" ] || [ -L "$path" ]; then
    raw="$(read_key "$path")" || exit 1
    if [ -n "$import_key" ]; then
      local imported
      imported="$(read_key "$import_key" import)" || exit 1
      [ "$raw" = "$imported" ] || fail "existing P2P identity differs; refusing to overwrite it"
    fi
    echo "Existing identity retained"
    return
  fi
  legacy="$data/discovery-secret"
  if [ -n "$import_key" ]; then
    raw="$(read_key "$import_key" import)" || exit 1
    note="Imported identity"
  else
    if [ -e "$data" ] || [ -L "$data" ]; then
      [ -d "$data" ] || fail "L2 data path is not a directory: $data"
      [ -r "$data" ] && [ -x "$data" ] || permission_fail "$data"
    fi
    if [ -e "$legacy" ] || [ -L "$legacy" ]; then
      raw="$(read_key "$legacy" import)" || exit 1
      note="Copied existing Reth identity; original retained"
    else
      ! has_chain_data "$data" ||
        fail "existing L2 data has no discovery-secret; locate the original key and use init --import-key (no automatic rotation)"
      raw="$(random_key)"
      note="Generated new identity"
    fi
  fi
  temporary="$(mktemp "$parent/.p2p-key-XXXXXX" 2>/dev/null)" || permission_fail "$parent"
  if ! { chmod 600 "$temporary" && printf '%s' "$raw" >"$temporary"; }; then
    rm -f "$temporary"
    fail "cannot write the P2P key file in $parent"
  fi
  sync "$temporary" 2>/dev/null || sync
  # Atomic no-clobber publication.
  if ! ln "$temporary" "$path" 2>/dev/null; then
    rm -f "$temporary"
    fail "cannot publish the P2P key at $path (it may have been created concurrently)"
  fi
  rm -f "$temporary"
  echo "$note"
}

p2p_usage() {
  sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

p2p_main() {
  local action="" env_file="" import_key="" config
  while [ $# -gt 0 ]; do
    case "$1" in
      init|check) [ -z "$action" ] || fail "only one action may be given"; action="$1" ;;
      --env-file) [ $# -ge 2 ] || fail "--env-file needs a value"; env_file="$2"; shift ;;
      --env-file=*) env_file="${1#*=}" ;;
      --import-key) [ $# -ge 2 ] || fail "--import-key needs a value"; import_key="$2"; shift ;;
      --import-key=*) import_key="${1#*=}" ;;
      -h|--help) p2p_usage; exit 0 ;;
      *) p2p_usage >&2; exit 2 ;;
    esac
    shift
  done
  [ -n "$action" ] || { p2p_usage >&2; exit 2; }
  [ -z "$import_key" ] || [ "$action" = init ] || fail "--import-key is only valid with init"
  env_file="$(realpath -m "${env_file:-$P2P_ROOT/.env}")"
  config="$(docker compose -f "$P2P_ROOT/docker-compose.yml" --project-directory "$P2P_ROOT" \
    --env-file "$env_file" config --format json)" ||
    fail "docker compose cannot read the configuration for $env_file"
  toolbox_start
  p2p_settings <<<"$config"
  if [ "$action" = init ]; then
    local note
    prepare_data_root "$(dirname "$L2_DATA_PATH")"
    note="$(initialize "$KEY_PATH" "$L2_DATA_PATH" "$import_key")" || exit 1
    echo "$note; private key is not displayed"
    echo "Back up the private key securely. See docs/p2p-identity.md for native node information and allowlisting."
    if [ "$(id -u)" = 0 ]; then
      echo "NOTE: running as root, so DATA_ROOT and the key belong to root. Run the other scripts as root too," \
        "or chown DATA_ROOT and the key to the user that runs them (see docs/p2p-identity.md)."
    fi
  else
    read_key "$KEY_PATH" >/dev/null || exit 1
    echo "Persistent P2P identity valid"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  p2p_main "$@"
fi
