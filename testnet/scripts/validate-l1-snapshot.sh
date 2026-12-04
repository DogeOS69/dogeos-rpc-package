#!/usr/bin/env bash
# Validate the package's fixed L1 data layout before activating a snapshot.
#
# Usage:
#   docker compose config --format json | ./scripts/validate-l1-snapshot.sh config --network NETWORK
#   ./scripts/validate-l1-snapshot.sh archive ARCHIVE --network NETWORK [--historical H]
#   ./scripts/validate-l1-snapshot.sh extracted DIR --network NETWORK [--historical H] [--replay JSON]
#
# H is none, required, or the expected SHA-256 of the historical artifact.
# This checks packaging and SQLite integrity, not protocol compatibility or
# completeness of replay references. Publishers must also perform a
# restore/start test with the compatible service image and its network
# configuration. On the host it runs in the toolbox image (GNU tar, jq,
# sqlite3); paths given are mounted read-only.
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C

VL1_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/env.sh
. "$VL1_DIR/lib/env.sh"
# shellcheck source=lib/tar-members.sh
. "$VL1_DIR/lib/tar-members.sh"

L1_DATABASES=(l1-interface.sqlite replay.sqlite replay.artifacts/eth_da_artifacts.sqlite)
L1_HISTORY="l1-interface-historical-artifact.sqlite"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

# l1_validate_config <network>: read the resolved Compose configuration on
# stdin; print the historical requirement (a SHA-256, "required" or "none").
l1_validate_config() {
  local network="$1" config fields history l2_source expected data_source init_source url
  config="$(cat)"
  fields="$(printf '%s' "$config" | jqx -c --arg history "$L1_HISTORY" '
    def mounts($s; $t): [(.services[$s].volumes // [])[] | select(.target == $t)];
    def nested($s): any((.services[$s].volumes // [])[]; .target | startswith("/data/"));
    (.services["l1-interface"].environment // {}) as $env
    | (.services["l1-interface-init-fetch-sqlite"]) as $init
    | {
        db_url: ($env.DOGEOS_L1_INTERFACE_DATABASE_URL // null),
        replay: ($env.DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH // null),
        history: ($env.DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH // ""),
        l2: mounts("l2reth-node"; "/l2reth"),
        data: mounts("l1-interface"; "/data"),
        nested: nested("l1-interface"),
        has_init: ($init != null),
        init_history: ($init.environment.DOGEOS_L1_INTERFACE_EVENT_PLANE_ARTIFACT_PATH // null),
        init_replay: ($init.environment.DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH // null),
        init_data: (if $init == null then [] else mounts("l1-interface-init-fetch-sqlite"; "/data") end),
        init_nested: (if $init == null then false else nested("l1-interface-init-fetch-sqlite") end),
        artifact_url: ($init.environment.ARTIFACT_URL // "")
      }')" || fail "cannot read the Compose configuration"
  field() { jqx -r "$1" <<<"$fields"; }
  [ "$(field '.db_url')" = "sqlite:///data/l1-interface.sqlite" ] ||
    fail "DOGEOS_L1_INTERFACE_DATABASE_URL must be sqlite:///data/l1-interface.sqlite; remove custom data paths"
  [ "$(field '.replay')" = "/data/replay.sqlite" ] ||
    fail "DOGEOS_L1_INTERFACE_REPLAY_READ__SQLITE_PATH must be /data/replay.sqlite; remove custom data paths"
  history="$(field '.history')"
  [ -z "$history" ] || [ "$history" = "/data/$L1_HISTORY" ] ||
    fail "historical artifact must use /data/$L1_HISTORY"
  [ "$network" != testnet ] || [ -n "$history" ] || fail "testnet requires its historical artifact"
  [ "$(field '.l2 | length')" = 1 ] && [ "$(field '.l2[0].type')" = bind ] ||
    fail "L2Reth must bind-mount DATA_ROOT/l2reth"
  l2_source="$(field '.l2[0].source')"
  [ "$(basename "$l2_source")" = l2reth ] || fail "L2Reth data directory must be named l2reth"
  expected="$(realpath -m "$(dirname "$l2_source")/l1-interface")"
  data_source="$(field '.data[0].source // ""')"
  [ "$(field '.data | length')" = 1 ] && [ "$(field '.data[0].type')" = bind ] &&
    [ "$(realpath -m "$data_source")" = "$expected" ] && [ "$(field '.data[0].read_only // false')" = false ] ||
    fail "L1 Interface must bind-mount DATA_ROOT/l1-interface read-write at /data"
  [ "$(field '.nested')" = false ] || fail "nested /data mounts would hide restored files"
  if [ "$network" = testnet ]; then
    [ "$(field '.has_init')" = true ] || fail "testnet requires the l1-interface-init-fetch-sqlite bootstrap service"
    [ "$(field '.init_history')" = "$history" ] || fail "bootstrap and L1 Interface historical paths differ"
    [ "$(field '.init_replay')" = "/data/replay.sqlite" ] || fail "bootstrap must write /data/replay.sqlite"
    init_source="$(field '.init_data[0].source // ""')"
    [ "$(field '.init_data | length')" = 1 ] && [ "$(field '.init_data[0].type')" = bind ] &&
      [ "$(realpath -m "$init_source")" = "$expected" ] && [ "$(field '.init_data[0].read_only // false')" = false ] ||
      fail "bootstrap must use the same DATA_ROOT/l1-interface mount"
    [ "$(field '.init_nested')" = false ] || fail "nested bootstrap /data mounts would hide restored files"
    url="$(field '.artifact_url')"
    url="${url%%\?*}"
    url="${url%%#*}"
    [[ "$url" =~ -([0-9a-fA-F]{64})\.sqlite$ ]] ||
      fail "bootstrap historical artifact URL must contain its SHA-256"
    printf '%s\n' "${BASH_REMATCH[1]}" | tr 'A-F' 'a-f'
    return
  fi
  if [ -n "$history" ]; then echo required; else echo none; fi
}

# l1_validate_archive <archive> <historical>
l1_validate_archive() {
  local archive="$1" historical="$2" members message
  members="$(mktemp)"
  tar_members "$archive" "$members"
  message="$(awk -F '\t' -v historical="$historical" -v history="$L1_HISTORY" '
    function bad(text) { print text; failed = 1; exit }
    function endswith(s, suffix) { return length(s) >= length(suffix) && substr(s, length(s) - length(suffix) + 1) == suffix }
    {
      type = $1
      name = substr($0, index($0, "\t") + 1)
      sub(/\/+$/, "", name)
      if (type == "?") bad("cannot parse the archive listing: " name)
      if (index(name, "\\")) bad("unsafe archive path: " name)
      n = 0
      count = split(name, raw, "/")
      for (i = 1; i <= count; i++) if (raw[i] != "" && raw[i] != ".") part[++n] = raw[i]
      traversal = 0
      for (i = 1; i <= n; i++) if (part[i] == "..") traversal = 1
      if (substr(name, 1, 1) == "/" || traversal) bad("unsafe archive path: " name)
      if (n == 0 || part[1] != "l1-interface") bad("unexpected archive root: " name)
      # Members must name the root literally ("l1-interface/...", not
      # "./l1-interface/..." or "l1-interface//x"), as tar extracts them.
      normalized = part[1]
      for (i = 2; i <= n; i++) normalized = normalized "/" part[i]
      if (normalized != name) bad("archive paths must be normalized: " name)
      if (type != "-" && type != "d") bad("links/special files are forbidden: " name)
      if (normalized in seen) bad("duplicate archive member: " name)
      seen[normalized] = 1
      if (n == 1) {
        if (type != "d") bad("l1-interface must be a directory")
        next
      }
      top = part[2]
      allowed = (top == "replay.artifacts") || (n == 2 && type == "-" &&
        (top == "l1-interface.sqlite" || top == "replay.sqlite" || top == history ||
         top == "replay.sqlite.bootstrap-source.json"))
      if (!allowed) bad("file outside the fixed L1 layout: " name)
      for (i = 2; i <= n; i++) {
        p = part[i]
        if (endswith(p, ".env") || endswith(p, ".conf") || endswith(p, ".toml") || endswith(p, "-wal") ||
            endswith(p, "-shm") || endswith(p, "-journal") || p == "nodekey" || p == "discovery-secret" ||
            p == "p2p-secret-key" || p == "l2reth-p2p.key" || p == "l2reth-identity" || p == "jwt.hex" ||
            p == "wallet.dat" || p == "wallets" || index(p, "keystore") == 1)
          bad("configuration, key, or uncheckpointed database file: " name)
      }
      relative = part[2]
      for (i = 3; i <= n; i++) relative = relative "/" part[i]
      prefix = part[2]
      for (i = 3; i <= n; i++) { directories[prefix] = 1; prefix = prefix "/" part[i] }
      if (type == "d") directories[relative] = 1
      else {
        if (relative == "replay.artifacts") bad("replay.artifacts must be a directory")
        files[relative] = 1
      }
    }
    END {
      if (failed) exit
      split("l1-interface.sqlite replay.sqlite replay.artifacts/eth_da_artifacts.sqlite", databases, " ")
      for (i = 1; i <= 3; i++) if (!(databases[i] in files)) { print "snapshot is missing " databases[i]; exit }
      if (!("replay.artifacts/eth_da_artifacts" in directories)) {
        print "snapshot is missing replay.artifacts/eth_da_artifacts/"; exit
      }
      # A checksum-pinned artifact may be omitted: the Compose bootstrap job
      # downloads and verifies it before L1 Interface starts.
      if (historical == "required" && !(history in files)) print "snapshot is missing " history
    }' "$members")"
  rm -f "$members"
  [ -z "$message" ] || fail "$message"
}

# sqlite_uri <path>: an immutable, read-only SQLite URI. Immutable mode never
# creates WAL/SHM files or migrates data.
sqlite_uri() {
  local path
  path="$(realpath "$1")"
  path="${path//%/%25}"
  path="${path//\?/%3f}"
  path="${path//#/%23}"
  printf 'file:%s?mode=ro&immutable=1' "$path"
}

require_sqlite3() {
  command -v sqlite3 >/dev/null 2>&1 ||
    fail "the sqlite3 command-line tool is required to validate L1 Interface data; install it (for example: apt-get install sqlite3)"
}

# l1_validate_replay <dir> <replay-json>: compare a group's replay metadata
# with the frozen replay database.
l1_validate_replay() {
  local root="$1" expected="$2" row message
  jqx -e 'type == "object"' >/dev/null <<<"$expected" 2>/dev/null || fail "replay metadata must be an object"
  if ! row="$(sqlite3 -readonly -json "$(sqlite_uri "$root/replay.sqlite")" \
      "SELECT validated_up_to, discovered_up_to, validated_tip_state_hash FROM replay_manifest WHERE id = 1" 2>&1)"; then
    fail "cannot read the replay manifest from replay.sqlite: ${row#Error: }"
  fi
  [ -n "$row" ] || fail "replay.sqlite has no replay manifest row"
  message="$(jqx -r --argjson expected "$expected" '
    def show: if type == "string" then . else tojson end;
    .[0] as $row
    | [["validated_up_to", $row.validated_up_to], ["discovered_up_to", $row.discovered_up_to],
       ["state_hash", $row.validated_tip_state_hash]]
    | map(.[0] as $key | (.[1] | if type == "string" then ascii_downcase else . end) as $actual
          | select($expected[$key] != $actual)
          | "replay \($key) does not match the group manifest: snapshot has \($actual | show), manifest has \($expected[$key] | show)")
    | first // empty' <<<"$row")" || fail "cannot read the replay manifest from replay.sqlite"
  [ -z "$message" ] || fail "$message"
}

# l1_validate_extracted <dir> <historical> [replay-json]
l1_validate_extracted() {
  local root="$1" historical="$2" replay="${3-}" name path header check digest
  for name in "${L1_DATABASES[@]}"; do
    [ -f "$root/$name" ] || fail "snapshot is missing $name"
  done
  [ -d "$root/replay.artifacts/eth_da_artifacts" ] || fail "missing DA artifact directory"
  if [ "$historical" = required ]; then
    [ -f "$root/$L1_HISTORY" ] || fail "snapshot is missing $L1_HISTORY"
  fi
  require_sqlite3
  while IFS= read -r -d '' path; do
    [ ! -L "$path" ] || fail "symlink in extracted data: $path"
    case "$path" in
      *-wal|*-shm|*-journal) fail "uncheckpointed SQLite: $path" ;;
    esac
    if [ -f "$path" ] && [ "${path##*.}" = sqlite ] && [ "$(basename "$path")" != .sqlite ]; then
      header="$(head -c 16 "$path" | od -An -vtx1 | tr -d ' \n')"
      # "SQLite format 3" followed by a NUL byte.
      [ "$header" = 53514c69746520666f726d6174203300 ] || fail "invalid SQLite header: $path"
      check="$(sqlite3 -readonly "$(sqlite_uri "$path")" "PRAGMA quick_check" 2>/dev/null)" || check=""
      [ "$check" = ok ] || fail "SQLite quick_check failed: $path"
    fi
  done < <(find -H "$root" -mindepth 1 -print0)
  if [ "$historical" != none ] && [ "$historical" != required ] && [ -f "$root/$L1_HISTORY" ]; then
    digest="$(sha256sum "$root/$L1_HISTORY")"
    [ "${digest%% *}" = "$historical" ] || fail "historical artifact does not match package bootstrap"
  fi
  if [ -n "$replay" ]; then
    l1_validate_replay "$root" "$replay"
  fi
}

vl1_main() {
  local mode="" path="" network="" historical=none replay="" have_replay=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --network) [ $# -ge 2 ] || fail "--network needs a value"; network="$2"; shift ;;
      --network=*) network="${1#*=}" ;;
      --historical) [ $# -ge 2 ] || fail "--historical needs a value"; historical="$2"; shift ;;
      --historical=*) historical="${1#*=}" ;;
      --replay) [ $# -ge 2 ] || fail "--replay needs a value"; replay="$2"; have_replay=1; shift ;;
      --replay=*) replay="${1#*=}"; have_replay=1 ;;
      -h|--help) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
      -*) fail "unknown option: $1" ;;
      *)
        if [ -z "$mode" ]; then mode="$1"
        elif [ -z "$path" ]; then path="$1"
        else fail "too many arguments"
        fi ;;
    esac
    shift
  done
  case "$network" in testnet|mainnet) ;; *) fail "--network must be testnet or mainnet" ;; esac
  case "$mode" in
    config) l1_validate_config "$network" ;;
    archive|extracted)
      [ -n "$path" ] || fail "a path is required"
      [ "$historical" = none ] || [ "$historical" = required ] || [[ "$historical" =~ ^[0-9a-f]{64}$ ]] ||
        fail "invalid historical checksum"
      if [ "$mode" = archive ]; then
        [ -f "$path" ] || fail "archive not found: $path"
        l1_validate_archive "$path" "$historical"
      else
        [ -d "$path" ] || fail "directory not found: $path"
        if [ -n "$have_replay" ]; then
          jqx -e . >/dev/null 2>&1 <<<"$replay" || fail "--replay must be JSON"
        fi
        l1_validate_extracted "$path" "$historical" "$replay"
      fi ;;
    *) fail "mode must be config, archive or extracted" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  toolbox_reexec none "${BASH_SOURCE[0]}" "$@"
  vl1_main "$@"
fi
