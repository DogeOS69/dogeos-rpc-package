#!/usr/bin/env bash
# Pinned snapshot groups and dependency-ordered startup.
#
# Usage (in this network directory):
#   ./scripts/snapshot-group.sh list [--env-file FILE] [--index-url URL]
#   ./scripts/snapshot-group.sh restore GROUP_ID|latest [--force] [--no-start] [--env-file FILE] [--index-url URL]
#   ./scripts/snapshot-group.sh start [--env-file FILE]
#   ./scripts/snapshot-group.sh validate MANIFEST.json
#   ./scripts/snapshot-group.sh validate-index GROUP-INDEX.json
#
# --index-url is the schema-2 group catalog URL (default: SNAPSHOT_GROUP_INDEX_URL
# or the published <network>/group-index.json). --force keeps existing data as
# a backup; --no-start leaves services stopped after a restore. Needs bash 4.4+,
# docker with Compose, flock and GNU coreutils; curl, jq and ssh-keygen run
# from the toolbox image (scripts/lib/toolbox.sh).
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C

COMPONENTS=(dogecoin l1-interface l2reth)
SG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
NETWORK=mainnet
INDEX_BASE="https://dogeos-rpc-snapshots.s3.us-west-2.amazonaws.com"
# The schema-2 group catalog has its own file. <network>/index.json stays the
# schema-1 component index read by restore-snapshot.sh, so both can coexist.
GROUP_INDEX_URL="$INDEX_BASE/$NETWORK/group-index.json"

# shellcheck source=lib/env.sh
. "$SG_ROOT/scripts/lib/env.sh"

declare -A CRASH_BASELINE=()
PENDING=""

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

permission_fail() {
  # A local path; command lines and URLs are never printed.
  fail "permission denied: $1. Run every script as the user that owns DATA_ROOT" \
    "(the user that created it and ran p2p-identity.sh init); see docs/p2p-identity.md"
}

service_of() {
  case "$1" in
    dogecoin) echo dogecoin-node ;;
    l1-interface) echo l1-interface ;;
    l2reth) echo l2reth-node ;;
    *) fail "unknown component: $1" ;;
  esac
}

# --- Metadata validation ------------------------------------------------------

# Shared jq definitions. Errors carry the operator-facing message.
JQ_LIB='
def req(c; m): if c then . else error(m) end;
def isint: type == "number" and (tojson | test("^-?[0-9]+$"));
def hexhash: type == "string" and test("^[0-9a-f]{64}$");
def ts:
  if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$") then
    (sub("\\.[0-9]+Z$"; "Z")) as $whole
    | ($whole | try fromdateiso8601 catch error("timestamps must be UTC with Z suffix")) as $epoch
    | if ($epoch | todateiso8601) == $whole then
        $epoch + ((capture("(?<f>\\.[0-9]+)Z$") | "0" + .f | tonumber) // 0)
      else error("timestamps must be UTC with Z suffix") end
  else error("timestamps must be UTC with Z suffix") end;
def groupid: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$");
def https_url: type == "string" and test("^https://[^/?#@:][^/?#@]*([/?#]|$)");
def archive_url: type == "string" and test("^https://[^/?#@:][^/?#@]*/[^?#]*\\.tar\\.gz(\\?[^#]*)?$");
def checkpoint:
  req(type == "object"; "checkpoint must be an object")
  | req(.height | isint and . >= 0; "invalid checkpoint height")
  | req(.hash | hexhash; "checkpoint hash must be 64 lowercase hex characters (no 0x)");
def component($name; $published):
  if . == null then . else
    req(type == "object"; "component must be an object")
    | . as $e
    | reduce ("id", "source_revision") as $k (.;
        req(($e | has($k) | not) or ($e[$k] | type == "string" and length > 0);
            $k + " must be a nonempty string when present"))
    | req((.captured_at | ts) <= $published; "capture must precede publication")
    | req(.compatible_images | type == "array" and length > 0 and all(.[]; type == "string" and length > 0);
          "compatible_images must be a nonempty list")
    | (.checkpoint | checkpoint) as $_
    | (if $name == "dogecoin" then [] elif $name == "l1-interface" then ["dogecoin"] else ["l1-interface"] end) as $up
    | req(.requires | type == "object" and (keys == $up); "invalid requires for " + $name)
    | ([.requires[] | checkpoint]) as $_
    | (if has("archive") then .archive else {} end) as $a
    | req($a | type == "object"; "archive must be an object")
    | req($a.url | archive_url; "archive must be an HTTPS .tar.gz URL without credentials")
    | req($a.sha256 | hexhash; "archive sha256 is required")
    | req($a.size_bytes | isint and . > 0; "positive archive.size_bytes required")
    | req($a.uncompressed_bytes | isint and . > 0; "positive archive.uncompressed_bytes required")
    | if $name == "l1-interface" then
        (if has("replay") then .replay else {} end) as $r
        | req($r | type == "object"; "replay must be an object")
        | req(($r.validated_up_to | isint and . >= 0) and ($r.discovered_up_to | isint and . >= 0);
              "replay progress is required")
        | req($r.validated_up_to <= $r.discovered_up_to; "invalid replay progress")
        | req($r.state_hash | hexhash; "replay state_hash is required")
      else . end
  end;
def manifest($network):
  req(type == "object"; "manifest must be an object")
  | req(.schema_version == 2; "group manifest requires schema_version 2")
  | req(.network == $network; "group network does not match this package")
  | req(.group_id | groupid; "invalid group_id")
  | (.published_at | ts) as $published
  | (if has("identity") then .identity else {} end) as $id
  | req($id | type == "object"; "identity must be an object")
  | req($id.genesis_sha256 | hexhash; "missing/invalid identity.genesis_sha256")
  | req($id.protocol_context_sha256 | hexhash; "missing/invalid identity.protocol_context_sha256")
  | req(.components | type == "object" and (keys == ["dogecoin", "l1-interface", "l2reth"]);
        "components must explicitly contain all three names; use null for missing snapshots")
  | reduce ("dogecoin", "l1-interface", "l2reth") as $n (.; (.components[$n] | component($n; $published)) as $_ | .)
  # Older upstream data is allowed; checkpoint gates handle catch-up. A known
  # hash conflict at the exact same height is never a catch-up problem.
  | reduce (.components[] | select(. != null) | .requires | to_entries[]) as $r (.;
      .components[$r.key] as $o
      | if $o != null and $o.checkpoint.height == $r.value.height
        then req($o.checkpoint.hash == $r.value.hash; "conflicting group checkpoint hashes") else . end);
def catalog($network):
  req(type == "object"; "index must be an object")
  | req(.schema_version != 1;
        "this is a schema-1 component index, which has no groups; restore its components with " +
        "scripts/restore-snapshot.sh, or use the schema-2 group catalog (group-index.json)")
  | req(.schema_version == 2 and .network == $network; "expected a schema_version 2 group catalog for " + $network)
  | (.published_at | ts) as $_
  | req(.groups | type == "array"; "groups must be a list")
  | (reduce .groups[] as $i ({};
      req($i | type == "object" and (.id | type == "string"); "invalid group descriptor")
      | req(($i.id | groupid) and (has($i.id) | not); "invalid or duplicate group id")
      | .[$i.id] = true
      | ($i.published_at | ts) as $_
      | ($i | if has("manifest") then .manifest else {} end) as $m
      | req($m | type == "object"; "manifest descriptor must be an object")
      | req($m.url | https_url; "manifest URL must use HTTPS without credentials")
      | req($m.sha256 | hexhash; "manifest checksum is required"))) as $_
  | .;
def errtext: if type == "string" then . else tojson end;
'

# jq_lib <filter> [jq options...]: run a filter with the shared definitions on stdin.
jq_lib() {
  local filter="$1"
  shift
  jqx "$@" "$JQ_LIB $filter"
}

# validate_manifest <json>: fail unless it is a valid group manifest.
validate_manifest() {
  local message
  message="$(jq_lib 'try (manifest($network) | empty) catch errtext' -r --arg network "$NETWORK" <<<"$1")" ||
    fail "snapshot group manifest is not valid JSON"
  [ -z "$message" ] || fail "$message"
}

# validate_catalog <json>: fail unless it is a valid schema-2 group catalog.
validate_catalog() {
  local message
  message="$(jq_lib 'try (catalog($network) | empty) catch errtext' -r --arg network "$NETWORK" <<<"$1")" ||
    fail "snapshot group catalog is not valid JSON"
  [ -z "$message" ] || fail "$message"
}

# jq_equal <json> <json>: whether both documents are equal as JSON values.
jq_equal() {
  jqx -n -e --argjson a "$1" --argjson b "$2" '$a == $b' >/dev/null
}

sha_file() {
  local digest
  digest="$(sha256sum "$1")"
  printf '%s' "${digest%% *}"
}

# atomic_json <path> <json>: write pretty JSON through a synced temporary file.
atomic_json() {
  local path="$1" directory temporary
  directory="$(dirname "$path")"
  mkdir -p "$directory" 2>/dev/null || permission_fail "$directory"
  temporary="$(mktemp "$directory/.tmp-XXXXXX" 2>/dev/null)" || permission_fail "$directory"
  jqx --indent 2 . <<<"$2" >"$temporary"
  sync "$temporary" 2>/dev/null || sync
  mv -f "$temporary" "$path"
}

# --- Catalog and manifests ----------------------------------------------------

# download_json <url> <path>: fetch metadata over HTTPS only.
download_json() {
  tb curl -fsSL --proto =https --proto-redir =https --max-filesize 20971520 --retry 3 -o "$2" "$1"
}

# fetch_catalog <url> <dir>: download, authenticate and validate the catalog;
# sets CATALOG_GROUPS (a JSON array).
fetch_catalog() {
  local url="$1" path="$2/group-index.json" index signers
  case "$url" in
    https://*) ;;
    *) fail "metadata URL must use HTTPS" ;;
  esac
  # The URL is not printed: a mirror URL may carry credentials.
  download_json "$url" "$path" ||
    fail "cannot download the snapshot group catalog (unreachable, or no groups published" \
      "yet). A node without snapshots starts with: ./scripts/snapshot-group.sh start;" \
      "schema-1 component snapshots are restored with scripts/restore-snapshot.sh"
  signers="$SG_ROOT/snapshots/allowed_signers"
  if [ -e "$signers" ]; then
    tb curl -fsSL --proto =https --proto-redir =https -o "$path.sig" "$url.sig" ||
      fail "cannot download the snapshot group catalog signature"
    tb --stdin ssh-keygen -Y verify -f "$signers" -I dogeos-snapshots -n dogeos-snapshot-index \
      -s "$path.sig" <"$path" || fail "snapshot group catalog signature verification failed"
  fi
  index="$(cat "$path")"
  validate_catalog "$index"
  CATALOG_GROUPS="$(jqx -c '.groups' <<<"$index")"
}

# fetch_manifest <descriptor-json> <path>: download a manifest pinned by the
# catalog checksum; sets FETCHED_GROUP.
fetch_manifest() {
  local selected="$1" path="$2" expected group
  download_json "$(jqx -r '.manifest.url' <<<"$selected")" "$path" ||
    fail "cannot download the manifest of group $(jqx -r '.id' <<<"$selected")"
  expected="$(jqx -r '.manifest.sha256' <<<"$selected")"
  [ "$(sha_file "$path")" = "$expected" ] || fail "group manifest checksum mismatch"
  group="$(cat "$path")"
  validate_manifest "$group"
  jqx -e --argjson s "$selected" '.group_id == $s.id and .published_at == $s.published_at' \
    >/dev/null <<<"$group" || fail "group descriptor does not match manifest"
  FETCHED_GROUP="$(jqx -c . <<<"$group")"
}

# print_group <group-json> <with-stack>: describe a group for list.
print_group() {
  local group="$1" with_stack="$2" problem
  echo
  jqx -r '"\(.group_id)  published=\(.published_at)"' <<<"$group"
  if [ -z "$with_stack" ]; then
    echo "  Compatibility: NOT CHECKED (create .env, then run list again)"
  else
    problem="$(preflight_error "$group")"
    if [ -n "$problem" ]; then
      echo "  Compatibility: INCOMPATIBLE - $problem"
    else
      echo "  Compatibility: MATCH (release identity, images and upstream configuration)"
    fi
  fi
  jqx -r '
    def commas: tostring | if length <= 3 then . else (.[:-3] | commas) + "," + .[-3:] end;
    def size: if . < 1048576 then (commas + " B")
      else ((. / 1073741824 * 1000 | round) as $m
            | "\($m / 1000 | floor).\(($m % 1000) | tostring | ("00" + .)[-3:]) GiB") end;
    . as $g
    | ["dogecoin", "l1-interface", "l2reth"] as $names
    | ($names | map($g.components[.] | select(. != null) | .archive)) as $archives
    | ($names[] as $n | $g.components[$n] as $e
       | if $e == null then "  \($n): absent; keep eligible local data or initialize/sync"
         else "  \($n): height=\($e.checkpoint.height) captured=\($e.captured_at)",
              "    download=\($e.archive.size_bytes | size) extracted=\($e.archive.uncompressed_bytes | size)",
              "    compatible images: \($e.compatible_images | join(", "))",
              ($e.requires | to_entries[] | "    requires \(.key): height=\(.value.height) hash=\(.value.hash)")
         end),
      "  Total: download=\($archives | map(.size_bytes) | add // 0 | size) extracted=\($archives | map(.uncompressed_bytes) | add // 0 | size)"
  ' <<<"$group"
}

# list_groups <index-url> <dir> <with-stack>: list every published group.
# Listing only reads configuration and metadata; it never creates a data
# directory, locks the stack, stops containers or downloads archives.
list_groups() {
  local url="$1" directory="$2" with_stack="$3" item i=0 manifests=()
  fetch_catalog "$url" "$directory"
  while IFS= read -r item; do
    i=$((i + 1))
    fetch_manifest "$item" "$directory/group-$i.json"
    manifests+=("$FETCHED_GROUP")
  done < <(jq_lib 'to_entries | sort_by([-(.value.published_at | ts), .key]) | .[].value' -c <<<"$CATALOG_GROUPS")
  if [ "${#manifests[@]}" -eq 0 ]; then
    echo "No snapshot groups published; use start for a node without snapshots."
    return
  fi
  for item in "${manifests[@]}"; do
    print_group "$item" "$with_stack"
  done
  echo
  echo "Heights belong to each component's chain (L1 Interface uses its synthetic chain)."
  echo "MATCH does not check existing data, free disk space or live node readiness; restore checks still apply."
}

# select_group <index-url> <group-id|latest> <dir>: sets FETCHED_GROUP.
select_group() {
  local url="$1" group_id="$2" directory="$3" selected
  fetch_catalog "$url" "$directory"
  selected="$(jq_lib 'map(select($id == "latest" or .id == $id)) | to_entries
      | sort_by([-(.value.published_at | ts), .key]) | first | .value // empty' \
    -c --arg id "$group_id" <<<"$CATALOG_GROUPS")"
  [ -n "$selected" ] || fail "no such group; use start for a node without snapshots"
  fetch_manifest "$selected" "$directory/group.json"
}

# --- Stack ----------------------------------------------------------------------

# url_host <url>: the hostname of a URL, without userinfo or port.
url_host() {
  local rest="${1#*://}" netloc
  [ "$rest" != "$1" ] || return 0
  netloc="${rest%%[/?#]*}"
  netloc="${netloc##*@}"
  case "$netloc" in
    \[*) netloc="${netloc#[}"; printf '%s' "${netloc%%]*}" ;;
    *) printf '%s' "${netloc%%:*}" | tr 'A-Z' 'a-z' ;;
  esac
}

# stack_init [env-file]: read and check the resolved Compose configuration.
stack_init() {
  local repo resolved
  SG_ENV_FILE="$(realpath -m "${1:-$SG_ROOT/.env}")"
  SG_COMPOSE=(docker compose -f "$SG_ROOT/docker-compose.yml" --project-directory "$SG_ROOT" --env-file "$SG_ENV_FILE")
  SG_CONFIG="$("${SG_COMPOSE[@]}" config --format json)" ||
    fail "docker compose cannot read the configuration for $SG_ENV_FILE"
  bash "$SG_ROOT/scripts/validate-l1-snapshot.sh" config --network "$NETWORK" <<<"$SG_CONFIG" >/dev/null ||
    exit 1
  resolved="$(jqx -r '[(.services["l2reth-node"].volumes // [])[] | select(.target == "/l2reth" and .type == "bind")]
    | first | .source // ""' <<<"$SG_CONFIG")"
  [ -n "$resolved" ] || fail "l2reth-node must bind-mount its data at /l2reth"
  SG_DATA="$(realpath -m "$(dirname "$resolved")")"
  repo="$(realpath -m "$SG_ROOT/..")"
  case "$SG_DATA" in
    /|"$(realpath -m /tmp)"|"$(realpath -m /var/tmp)"|"$repo"|"$repo"/*|/path/to/*|[!/]*)
      fail "DATA_ROOT resolves to $SG_DATA, which is a placeholder, a temporary directory or inside" \
        "the repository. Set DATA_ROOT in .env to an absolute path outside the repository; a relative" \
        "path resolves against this network directory. See CHANGELOG.md for existing nodes" ;;
  esac
  SG_STATE="$SG_DATA/.snapshot-group-state.json"
  local env_json
  env_json="$(jqx -c '.services["l1-interface"].environment // {}' <<<"$SG_CONFIG")"
  l1env() { jqx -r --arg k "$1" '.[$k] // ""' <<<"$env_json"; }
  SG_EXTERNAL_DOGE_DEDICATED="$(l1env DOGEOS_RPC_PACKAGE_EXTERNAL_DOGECOIN_RPC_URL)"
  SG_EXTERNAL_DOGE="${SG_EXTERNAL_DOGE_DEDICATED:-$(l1env DOGEOS_L1_INTERFACE_DOGECOIN_RPC__URL)}"
  if [ "$(url_host "$SG_EXTERNAL_DOGE")" = dogecoin-node ]; then
    SG_EXTERNAL_DOGE=""
  fi
  if [ -n "$SG_EXTERNAL_DOGE_DEDICATED" ]; then
    SG_DOGE_USER="$(l1env DOGEOS_RPC_PACKAGE_EXTERNAL_DOGECOIN_RPC_USER)"
    SG_DOGE_PASSWORD="$(l1env DOGEOS_RPC_PACKAGE_EXTERNAL_DOGECOIN_RPC_PASSWORD)"
  else
    SG_DOGE_USER="$(l1env DOGEOS_L1_INTERFACE_DOGECOIN_RPC__USER)"
    SG_DOGE_PASSWORD="$(l1env DOGEOS_L1_INTERFACE_DOGECOIN_RPC__PASS)"
  fi
  SG_L1_PROTOCOL_CONTEXT="$(jqx -r '.DOGEOS_L1_INTERFACE_REPLAY_READ__PROTOCOL_CONTEXT_JSON // "/app/protocol_context.json"' <<<"$env_json")"
  [ "$(l1env L1_INTERFACE_SKIP_DOGE_SYNC)" != true ] || fail "L1 historical sync bypass is forbidden"
  SG_DOGE_VOLUME="$(dogecoin_volume <<<"$SG_CONFIG")"
  local l2_endpoint l2_ready
  l2_endpoint="$(jqx -r '.services["l2reth-node"].environment.L2RETH_L1_ENDPOINT // "http://l1-interface:8545"' <<<"$SG_CONFIG")"
  [ "$l2_endpoint" = "http://l1-interface:8545" ] ||
    fail "staged startup requires L2Reth to use the bundled L1 Interface"
  l2_ready="$(jqx -r '.services["l2reth-node"].environment.L2RETH_L1_READY_URL // "http://l1-interface:9090/api/v1/health/ready"' <<<"$SG_CONFIG")"
  [ "$l2_ready" = "http://l1-interface:9090/api/v1/health/ready" ] ||
    fail "readiness must target the bundled L1 Interface"
}

# dogecoin_volume: Docker volume name holding Dogecoin data, or "" for a
# bind-mounted directory. Reads the configuration JSON on stdin.
dogecoin_volume() {
  local result
  result="$(jqx -r '
    ([(.services["dogecoin-node"].volumes // [])[] | select(.target == "/data")] | first) as $m
    | if $m == null then "!" elif $m.type != "volume" then ""
      else ((.volumes // {})[$m.source].name // $m.source) end')"
  [ "$result" != "!" ] || fail "dogecoin-node must mount its data at /data"
  printf '%s' "$result"
}

compose() {
  "${SG_COMPOSE[@]}" "$@" || fail "docker compose $* failed"
}

volume_exists() {
  docker volume inspect "$1" >/dev/null 2>&1
}

# doge_volume_stale: whether the existing dogecoin-node container mounts
# another /data volume than configured.
doge_volume_stale() {
  local ids mounts
  [ -n "$SG_DOGE_VOLUME" ] || return 1
  ids="$("${SG_COMPOSE[@]}" ps -a -q dogecoin-node)" || fail "docker compose ps failed"
  ids="${ids%%$'\n'*}"
  [ -n "$ids" ] || return 1
  mounts="$(docker inspect --format '{{json .Mounts}}' "$ids")" || fail "docker inspect failed"
  ! jqx -e --arg v "$SG_DOGE_VOLUME" \
    'any((. // [])[]; .Type == "volume" and .Destination == "/data" and .Name == $v)' >/dev/null <<<"$mounts"
}

# container_state <service>: print "<restart-count> <status>" of the service's
# container. Diagnostic only: any Docker failure prints nothing.
container_state() {
  local ids fields
  ids="$(timeout 15 "${SG_COMPOSE[@]}" ps -a -q "$1" 2>/dev/null)" || return 0
  ids="${ids%%$'\n'*}"
  [ -n "$ids" ] || return 0
  fields="$(timeout 15 docker inspect --format '{{.RestartCount}} {{.State.Status}}' "$ids" 2>/dev/null)" || return 0
  [[ "$fields" =~ ^[0-9]+\ [a-z]+$ ]] && printf '%s' "$fields"
  return 0
}

# release_identity: print the package's identity checksums as JSON, or print
# an error message and return 1.
release_identity() {
  local genesis protocol
  genesis="$(jqx -r '[(.services["l2reth-node"].volumes // [])[]
    | select(.target == "/l2reth/genesis/genesis.json" and .type == "bind")] | first | .source // ""' <<<"$SG_CONFIG")"
  [ -n "$genesis" ] && [ -f "$genesis" ] || { echo "missing release identity file: /l2reth/genesis/genesis.json"; return 1; }
  protocol="$(jqx -r --arg t "$SG_L1_PROTOCOL_CONTEXT" '[(.services["l1-interface"].volumes // [])[]
    | select(.target == $t and .type == "bind")] | first | .source // ""' <<<"$SG_CONFIG")"
  [ -n "$protocol" ] && [ -f "$protocol" ] || { echo "missing release identity file: $SG_L1_PROTOCOL_CONTEXT"; return 1; }
  jqx -nc --arg g "$(sha_file "$genesis")" --arg p "$(sha_file "$protocol")" \
    '{genesis_sha256: $g, protocol_context_sha256: $p}'
}

# preflight_error <group-json>: print why the group does not match this
# package, or nothing.
preflight_error() {
  local group="$1" identity component image
  if ! identity="$(release_identity)"; then
    printf '%s' "$identity"
    return
  fi
  if ! jqx -e --argjson id "$identity" '.identity == $id' >/dev/null <<<"$group"; then
    echo "group genesis/protocol identity does not match package"
    return
  fi
  for component in "${COMPONENTS[@]}"; do
    jqx -e --arg c "$component" '.components[$c] != null' >/dev/null <<<"$group" || continue
    image="$(jqx -r --arg s "$(service_of "$component")" '.services[$s].image // ""' <<<"$SG_CONFIG")"
    if ! jqx -e --arg c "$component" --arg i "$image" 'any(.components[$c].compatible_images[]; . == $i)' \
        >/dev/null <<<"$group"; then
      echo "group component image incompatible: $component"
      return
    fi
  done
  if [ -n "$SG_EXTERNAL_DOGE" ] && jqx -e '.components.dogecoin != null' >/dev/null <<<"$group"; then
    echo "cannot restore bundled Dogecoin while L1 is configured to use an external node"
  fi
}

preflight() {
  local problem
  problem="$(preflight_error "$1")"
  [ -z "$problem" ] || fail "$problem"
}

# endpoint <container-port> [service]: the host URL of a published port, or
# return 1 when it is not published.
endpoint() {
  local target="$1" service="${2:-l1-interface}" match host published
  match="$(jqx -r --arg s "$service" --argjson t "$target" '
    [(.services[$s].ports // [])[] | select((.target | tonumber) == $t)] | first
    | if . == null then empty else [(.host_ip // ""), (.published | tostring)] | @tsv end' <<<"$SG_CONFIG")"
  [ -n "$match" ] || return 1
  host="${match%%$'\t'*}"
  published="${match#*$'\t'}"
  case "$host" in
    ""|0.0.0.0|::) host=127.0.0.1 ;;
    *:*) host="[$host]" ;;
  esac
  printf 'http://%s:%s' "$host" "$published"
}

# --- RPC ----------------------------------------------------------------------

urldecode() {
  local value="${1//+/%2B}"
  value="${value//\\/\\\\}"
  printf '%b' "${value//%/\\x}"
}

# http_json <url> [payload] [user] [password]: print the JSON body of an HTTP
# 200 reply; return 1 for any other outcome. Redirects are not followed and
# credentials never appear on a command line: curl reads the Authorization
# header from a config on standard input.
http_json() {
  local url="$1" payload="${2:-}" user="${3:-}" password="${4:-}" body code status=0 rest netloc args
  rest="${url#*://}"
  netloc="${rest%%[/?#]*}"
  if [[ "$netloc" == *@* ]]; then
    local userinfo="${netloc%@*}"
    user="$(urldecode "${userinfo%%:*}")"
    password=""
    [[ "$userinfo" != *:* ]] || password="$(urldecode "${userinfo#*:}")"
    url="${url%%://*}://${netloc##*@}${rest:${#netloc}}"
  fi
  args=(-s -o /dev/stdout -w '\n%{http_code}' --max-time 10 -H 'Content-Type: application/json')
  [ -z "$payload" ] || args+=(--data-binary "$payload")
  if [ -n "$user" ] || [ -n "$password" ]; then
    body="$(printf 'header = "Authorization: Basic %s"\n' \
      "$(printf '%s:%s' "$user" "$password" | base64 | tr -d '\n')" |
      tb --stdin curl -K - "${args[@]}" "$url" 2>/dev/null)" || status=$?
  else
    body="$(tb curl "${args[@]}" "$url" 2>/dev/null)" || status=$?
  fi
  [ "$status" -eq 0 ] || return 1
  code="${body##*$'\n'}"
  body="${body%$'\n'*}"
  [ "$code" = 200 ] || return 1
  jqx -e . >/dev/null 2>&1 <<<"$body" || return 1
  printf '%s' "$body"
}

# rpc <url> <method> [params-json] [user] [password]: print the JSON result.
rpc() {
  local payload reply
  payload="$(jqx -nc --arg m "$2" --argjson p "${3:-[]}" '{jsonrpc: "2.0", id: 1, method: $m, params: $p}')"
  reply="$(http_json "$1" "$payload" "${4:-}" "${5:-}")" || return 1
  jqx -e 'type == "object" and ((.error // null) | . == null or . == false) and .result != null' \
    >/dev/null 2>&1 <<<"$reply" || return 1
  jqx -c '.result' <<<"$reply"
}

# doge <method> [params...]: print a Dogecoin RPC result as JSON.
doge() {
  local method="$1" out
  shift
  if [ -n "$SG_EXTERNAL_DOGE" ]; then
    rpc "$SG_EXTERNAL_DOGE" "$method" "$(jqx -nc '$ARGS.positional | map(tonumber? // .)' --args "$@")" \
      "$SG_DOGE_USER" "$SG_DOGE_PASSWORD"
    return
  fi
  out="$(timeout 15 "${SG_COMPOSE[@]}" exec -T dogecoin-node /dogecoin/bin/dogecoin-cli \
    -conf=/run/dogeos/dogecoin.conf -datadir=/data "$method" "$@" </dev/null 2>/dev/null)" || return 1
  out="$(printf '%s' "$out" | tr -d '\r')"
  # dogecoin-cli prints block hashes without JSON quotes.
  if [[ "$out" =~ ^[[:space:]]*[0-9a-fA-F]{64}[[:space:]]*$ ]] || ! jqx -e . >/dev/null 2>&1 <<<"$out"; then
    jqx -Rn --arg s "$out" '$s | gsub("^\\s+|\\s+$"; "")'
  else
    jqx -c . <<<"$out"
  fi
}

# --- Startup --------------------------------------------------------------------

memory_setting() {
  case "$1" in
    dogecoin-node) echo DOGECOIN_MEM_LIMIT ;;
    l1-interface) echo L1_INTERFACE_MEM_LIMIT ;;
    l2reth-node) echo L2RETH_MEM_LIMIT ;;
  esac
}

# crash_init <service>: remember the restart count before waiting on it.
crash_init() {
  local state
  state="$(container_state "$1")"
  CRASH_BASELINE[$1]="${state%% *}"
  [ -n "${CRASH_BASELINE[$1]}" ] || CRASH_BASELINE[$1]=0
}

# crash_note <service>: explain a crash-looping service container. Its RPC
# only looks unavailable, so the wait would otherwise seem merely slow.
crash_note() {
  local service="$1" state restarts status baseline note
  state="$(container_state "$service")"
  [ -n "$state" ] || return 0
  restarts="${state%% *}"
  status="${state#* }"
  baseline="${CRASH_BASELINE[$service]:-0}"
  if [ "$restarts" -le "$baseline" ] && { [ "$status" = running ] || [ "$status" = created ]; }; then
    return 0
  fi
  if [ "$restarts" -gt "$baseline" ]; then
    status+=", restarted $((restarts - baseline)) time(s) during this wait"
  fi
  note="WARNING: the $service container is $status. Read docker compose logs $service for the reason"
  note+=" and check its exits (docs/operations.md#restart-monitoring). Exit code 137 is usually an"
  note+=" out-of-memory kill: see $(memory_setting "$service") in .env."
  if [ "$service" = l1-interface ]; then
    # Seen after a restore: it exits every 30 seconds until Dogecoin receives new blocks.
    note+=" L1 Interface also restarts while Dogecoin is not yet ahead of the height it had indexed,"
    note+=" and recovers by itself (docs/operations.md#troubleshooting)."
  fi
  printf '%s' "$note"
}

pause() {
  sleep 5
}

# wait_for <label> <ready-function> [service]: retry until ready returns 0.
# A ready function returns 1 with PENDING set while waiting, and calls fail
# for a condition that waiting cannot fix.
wait_for() {
  local label="$1" action="$2" service="${3:-}" note
  echo "Waiting for $label"
  while :; do
    toolbox_check
    PENDING=""
    if "$action"; then
      return 0
    fi
    echo "  ${PENDING:-not ready}; retrying in 5 seconds"
    if [ -n "$service" ]; then
      note="$(crash_note "$service")"
      [ -z "$note" ] || echo "  $note"
    fi
    pause
  done
}

# requirements <group-json-or-empty> <upstream>: the checkpoints the upstream
# must serve, as a JSON array.
requirements() {
  jqx -c --arg u "$2" '((. // {}).components // {}) as $c
    | [($c[$u] // empty | .checkpoint), ($c[] | select(. != null) | .requires[$u] // empty)]' <<<"${1:-null}"
}

# check_points <points-json> <height> <hash-function>
check_points() {
  local points="$1" height="$2" getter="$3" points_fd h hash actual
  exec {points_fd}< <(jqx -r '.[] | [.height, .hash] | @tsv' <<<"$points")
  while IFS=$'\t' read -r -u "$points_fd" h hash; do
    [ -n "$h" ] || continue
    if [ "$height" -lt "$h" ]; then
      exec {points_fd}<&-
      PENDING="upstream has not reached required height $h"
      return 1
    fi
    actual="$("$getter" "$h")" || actual=""
    if [ -z "$actual" ]; then
      exec {points_fd}<&-
      PENDING="required checkpoint is not served yet"
      return 1
    fi
    actual="$(printf '%s' "${actual#0x}" | tr 'A-F' 'a-f')"
    if [ "$actual" != "$hash" ]; then
      exec {points_fd}<&-
      fail "checkpoint hash mismatch at height $h; downstream remains stopped"
    fi
  done
  exec {points_fd}<&-
  return 0
}

hex_quantity() {
  local value
  value="$(jqx -r 'if type == "string" then . else "" end' <<<"$1")"
  [[ "$value" =~ ^0x[0-9a-fA-F]{1,15}$ ]] || return 1
  echo $((16#${value#0x}))
}

doge_hash() {
  local reply
  reply="$(doge getblockhash "$1")" || return 1
  jqx -r 'if type == "string" then . else empty end' <<<"$reply"
}

doge_ready() {
  local info expected blocks
  if ! info="$(doge getblockchaininfo)"; then
    PENDING="Dogecoin RPC unavailable or warming up"
    return 1
  fi
  expected=main
  [ "$NETWORK" != testnet ] || expected="test"
  [ "$(jqx -r '.chain // ""' <<<"$info")" = "$expected" ] || fail "Dogecoin RPC is on the wrong network"
  [ "$(jqx -r '.pruned' <<<"$info")" = false ] || fail "Dogecoin must be unpruned"
  if ! jqx -e '.initialblockdownload == false and ((.blocks // -1) >= (.headers // 0))' >/dev/null <<<"$info"; then
    PENDING="Dogecoin initial synchronization is incomplete"
    return 1
  fi
  blocks="$(jqx -r '.blocks' <<<"$info")"
  check_points "$(requirements "$START_GROUP" dogecoin)" "$blocks" doge_hash
}

l1_hash() {
  local block
  block="$(rpc "$L1_RPC" eth_getBlockByNumber "[\"$(printf '0x%x' "$1")\", false]")" || return 1
  jqx -r '(. // {}).hash // empty' <<<"$block"
}

l1_ready() {
  local reply height
  if ! reply="$(http_json "$L1_HEALTH/health")"; then
    PENDING="RPC/health unavailable"
    return 1
  fi
  if [ "$(jqx -r '.historical_sync // ""' <<<"$reply")" != completed ]; then
    PENDING="L1 historical indexing is incomplete"
    return 1
  fi
  if ! reply="$(http_json "$L1_HEALTH/api/v1/health/ready")"; then
    PENDING="RPC/health unavailable"
    return 1
  fi
  if ! jqx -e '.ready == true' >/dev/null <<<"$reply"; then
    PENDING="L1 replay is not ready"
    return 1
  fi
  if ! reply="$(rpc "$L1_RPC" eth_blockNumber)" || ! height="$(hex_quantity "$reply")"; then
    PENDING="RPC result unavailable: eth_blockNumber"
    return 1
  fi
  check_points "$(requirements "$START_GROUP" l1-interface)" "$height" l1_hash
}

l2_ready() {
  local reply height block actual
  if ! reply="$(rpc "$L2_RPC" eth_blockNumber)" || ! height="$(hex_quantity "$reply")"; then
    PENDING="RPC result unavailable: eth_blockNumber"
    return 1
  fi
  if [ "$height" -lt "$L2_POINT_HEIGHT" ]; then
    # Retained or reset data may legitimately be syncing towards the
    # checkpoint; a hash can only be compared once the block exists.
    echo "L2Reth checkpoint not verified: head $height is below checkpoint height $L2_POINT_HEIGHT"
    return 0
  fi
  if ! block="$(rpc "$L2_RPC" eth_getBlockByNumber "[\"$(printf '0x%x' "$L2_POINT_HEIGHT")\", false]")"; then
    PENDING="RPC result unavailable: eth_getBlockByNumber"
    return 1
  fi
  actual="$(jqx -r '(. // {}).hash // ""' <<<"$block")"
  actual="$(printf '%s' "${actual#0x}" | tr 'A-F' 'a-f')"
  if [ "$actual" != "$L2_POINT_HASH" ]; then
    compose stop l2reth-node
    fail "L2Reth checkpoint hash mismatch at height $L2_POINT_HEIGHT; l2reth-node was stopped"
  fi
  echo "L2Reth checkpoint verified at height $L2_POINT_HEIGHT"
}

# check_l2_checkpoint <group-json-or-empty>: compare the L2 checkpoint hash
# once L2Reth serves RPC. Nothing can read it from the stopped database, so
# this runs after the start and stops the node again when it serves another chain.
check_l2_checkpoint() {
  local point
  point="$(jqx -r '((. // {}).components // {}).l2reth // empty | .checkpoint | [.height, .hash] | @tsv' <<<"${1:-null}")"
  [ -n "$point" ] || return 0
  L2_POINT_HEIGHT="${point%%$'\t'*}"
  L2_POINT_HASH="${point#*$'\t'}"
  if ! L2_RPC="$(endpoint 8545 l2reth-node)"; then
    echo "L2Reth checkpoint not verified: its HTTP RPC port is not published to this host."
    return 0
  fi
  crash_init l2reth-node
  wait_for "L2Reth RPC and checkpoint" l2_ready l2reth-node
}

# start [group-json]: dependency-ordered startup with checkpoint gates.
start() {
  local group="${1:-}" state doge_service=""
  if [ -z "$group" ] && [ -e "$SG_STATE" ]; then
    state="$(cat "$SG_STATE")"
    jqx -e '.status == "complete"' >/dev/null <<<"$state" ||
      fail "interrupted group restore; finish the restore before starting"
    group="$(jqx -c '.effective_manifest' <<<"$state")"
    validate_manifest "$group"
  fi
  START_GROUP="$group"
  # Image and release-identity compatibility is checked once, when a group is
  # restored. Package upgrades later change images and genesis fork settings;
  # saved checkpoints remain lower bounds for the same chains, and the hash
  # checks below still stop on upstream data from another chain.
  # Prevent existing downstream containers from running while an upstream
  # restored from older data catches up. This is an explicit maintenance start.
  compose stop l2reth-node l1-interface
  if [ -z "$SG_EXTERNAL_DOGE" ]; then
    # The service still names the same volume key after a restore into a
    # new volume, so Compose could keep the container on the old volume.
    if doge_volume_stale; then
      compose up -d --force-recreate dogecoin-node
    else
      compose up -d dogecoin-node
    fi
    crash_init dogecoin-node
    doge_service=dogecoin-node
  fi
  wait_for "Dogecoin sync and checkpoints" doge_ready "$doge_service"
  if jqx -e '.services | has("l1-interface-init-fetch-sqlite")' >/dev/null <<<"$SG_CONFIG"; then
    compose up -d --force-recreate l1-interface-init-fetch-sqlite
  fi
  compose up -d l1-interface
  crash_init l1-interface
  L1_HEALTH="$(endpoint 9090)" || fail "L1 port must be published for host startup checks: 9090"
  L1_RPC="$(endpoint 8545)" || fail "L1 port must be published for host startup checks: 8545"
  wait_for "L1 historical sync, replay readiness and checkpoints" l1_ready l1-interface
  compose up -d --no-deps l2reth-node
  check_l2_checkpoint "$group"
  echo "L2Reth started; verify L2 sync before serving RPC traffic."
}

# --- Restore --------------------------------------------------------------------

# has_data <component-dir>: whether it holds data. Docker creates
# l2reth/genesis/ as the mountpoint for the package genesis file; that alone
# is not chain data (p2p-identity.sh applies the same rule).
has_data() {
  local found
  if [ ! -d "$1" ]; then
    [ -e "$1" ] || [ -L "$1" ]
    return
  fi
  [ -r "$1" ] && [ -x "$1" ] || permission_fail "$1"
  if [ "$(basename "$1")" = l2reth ]; then
    found="$(find -H "$1" -mindepth 1 -maxdepth 1 ! -name genesis -print -quit 2>/dev/null)" ||
      permission_fail "$1"
  else
    found="$(find -H "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ||
      permission_fail "$1"
  fi
  [ -n "$found" ]
}

# component_restore <component> <entry-json> <force>: run the component worker
# with the already validated pinned entry, including compressed/extracted
# sizes for its disk-space checks.
component_restore() {
  local component="$1" entry="$2" force="$3" url sha variable
  url="$(jqx -r '.archive.url' <<<"$entry")"
  sha="$(jqx -r '.archive.sha256' <<<"$entry")"
  (
    # Raw legacy overrides must never change a pinned selection.
    while IFS= read -r variable; do
      case "$variable" in
        L2RETH_SNAPSHOT_*|SNAPSHOT_*) unset "$variable" ;;
      esac
    done < <(compgen -e)
    export DOGEOS_GROUP_RESTORE=1 DOGEOS_GROUP_ENTRY="$entry"
    cmd=(bash "$SG_ROOT/scripts/restore-snapshot.sh" --no-start --snapshot-url "$url" --sha256 "$sha")
    [ -z "$force" ] || cmd+=(--force)
    "${cmd[@]}" "$component" "$SG_ENV_FILE"
  )
}

# restore <group-json> <force> <no-start>
restore() {
  local group="$1" force="$2" no_start="$3" effective previous='{}' old completed receipt state status
  local i component entry upstream old_entry group_id
  preflight "$group"
  effective="$group"
  group_id="$(jqx -r '.group_id' <<<"$group")"
  if [ -e "$SG_STATE" ]; then
    previous="$(jqx -c . <"$SG_STATE")" || fail "cannot read $SG_STATE"
  fi
  status="$(jqx -r '.status // ""' <<<"$previous")"
  # Missing snapshots retain local data and any recorded lower-bound requirements. Never
  # silently borrow an archive from another group or erase retained data.
  if [ "$status" = restoring ]; then
    jq_equal "$(jqx -c '.selected_manifest' <<<"$previous")" "$group" ||
      fail "interrupted restore: retry the same immutable group with --force"
    old="$(jqx -c '.retained_manifest // {}' <<<"$previous")"
    completed="$(jqx -c '.applied // []' <<<"$previous")"
  else
    old="$(jqx -c '.effective_manifest // {}' <<<"$previous")"
    completed='[]'
  fi
  receipt="$SG_DATA/.snapshot-groups/$group_id.json"
  if [ -e "$receipt" ]; then
    jq_equal "$(jqx -c . <"$receipt")" "$group" || fail "group id was republished with different contents"
  fi
  jqx -e --argjson g "$group" 'type == "array" and all(.[]; type == "string"
      and (. as $c | ["dogecoin", "l1-interface", "l2reth"] | index($c)) != null and $g.components[.] != null)' \
    >/dev/null <<<"$completed" || fail "invalid restore journal"
  is_completed() { jqx -e --arg c "$1" 'index($c) != null' >/dev/null <<<"$completed"; }
  has_entry() { jqx -e --arg c "$1" '.components[$c] != null' >/dev/null <<<"$group"; }
  # Preflight replacements before stopping services or marking a restore pending.
  # A Dogecoin Docker volume is never replaced, with or without --force.
  if [ -n "$SG_DOGE_VOLUME" ] && has_entry dogecoin && ! is_completed dogecoin && volume_exists "$SG_DOGE_VOLUME"; then
    fail "Docker volume $SG_DOGE_VOLUME already exists and is never replaced; set a new, unused" \
      "DOGECOIN_VOLUME_NAME in $SG_ENV_FILE, or choose a group without Dogecoin"
  fi
  if [ -z "$force" ]; then
    for component in "${COMPONENTS[@]}"; do
      if has_entry "$component" && ! is_completed "$component" && has_data "$SG_DATA/$component"; then
        fail "$component data exists; use --force to preserve it as a backup"
      fi
    done
  fi
  for i in "${!COMPONENTS[@]}"; do
    component="${COMPONENTS[$i]}"
    ! has_entry "$component" || continue
    # A saved snapshot receipt is only a lower bound once a retained node
    # has run. Never assume it captures the current downstream dependency.
    if [ "$component" != dogecoin ] && has_data "$SG_DATA/$component"; then
      for upstream in "${COMPONENTS[@]:0:$i}"; do
        if has_entry "$upstream"; then
          fail "cannot replace upstream while retaining live $component data with unknown current" \
            "dependencies; include its snapshot in the group"
        fi
      done
    fi
    old_entry="$(jqx -c --arg c "$component" '(.components // {})[$c] // empty' <<<"$old")"
    if [ -n "$old_entry" ]; then
      # Retained data has been running with the current package, so its
      # recorded images and identity may predate an upgrade. Only its
      # checkpoints carry over, as lower bounds.
      effective="$(jq_lib '.components[$c] = $e
          | if ($old.published_at | ts) > (.published_at | ts) then .published_at = $old.published_at else . end' \
        -c --arg c "$component" --argjson e "$old_entry" --argjson old "$old" <<<"$effective")" ||
        fail "invalid retained snapshot metadata"
    fi
    echo "$component: no snapshot in this group; retain known data or initialize and sync"
  done
  # Preserved entries may be older than this group's publication. Do not use
  # the selection timestamp to pretend they belong to the new capture run.
  validate_manifest "$effective"
  atomic_json "$receipt" "$group"
  state="$(jqx -nc --argjson g "$group" --argjson e "$effective" --argjson o "$old" --argjson a "$completed" \
    '{status: "restoring", selected_manifest: $g, effective_manifest: $e, retained_manifest: $o, applied: $a}')"
  atomic_json "$SG_STATE" "$state"
  compose stop l2reth-node l1-interface dogecoin-node
  for component in "${COMPONENTS[@]}"; do
    has_entry "$component" || continue
    if is_completed "$component"; then
      echo "$component: already restored by this interrupted group; keeping its data"
      continue
    fi
    entry="$(jqx -c --arg c "$component" '.components[$c]' <<<"$group")"
    component_restore "$component" "$entry" "$force" ||
      fail "$component restore failed; services remain stopped. Fix the cause and rerun:" \
        "./scripts/snapshot-group.sh restore $group_id --force"
    state="$(jqx -c --arg c "$component" '.applied += [$c]' <<<"$state")"
    atomic_json "$SG_STATE" "$state"
  done
  state="$(jqx -c '.status = "complete"' <<<"$state")"
  atomic_json "$SG_STATE" "$state"
  echo "Group restored: $group_id"
  if [ -z "$no_start" ]; then
    start "$effective"
  else
    echo "Services remain stopped. Run: ./scripts/snapshot-group.sh start"
  fi
}

# resolve_restore_group <group-id> <index-url> <dir>: sets FETCHED_GROUP. An
# interrupted restore resumes with the exact manifest it authenticated, even
# if the remote catalog changed.
resolve_restore_group() {
  local group_id="$1" index_url="$2" directory="$3" state pinned
  if [ -e "$SG_STATE" ]; then
    state="$(cat "$SG_STATE")"
    if jqx -e '.status == "restoring"' >/dev/null <<<"$state"; then
      pinned="$(jqx -c '.selected_manifest' <<<"$state")"
      [ "$group_id" = "$(jqx -r '.group_id' <<<"$pinned")" ] ||
        fail "interrupted restore: retry pinned group $(jqx -r '.group_id' <<<"$pinned")"
      validate_manifest "$pinned"
      FETCHED_GROUP="$pinned"
      return
    fi
  fi
  select_group "$index_url" "$group_id" "$directory"
}

# --- Command line ---------------------------------------------------------------

sg_usage() {
  sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

sg_main() {
  local action="" group="" index_url="${SNAPSHOT_GROUP_INDEX_URL:-$GROUP_INDEX_URL}" env_file="" force="" no_start=""
  local positional=() document with_stack="" lock_fd lock_path
  while [ $# -gt 0 ]; do
    case "$1" in
      --index-url) [ $# -ge 2 ] || fail "--index-url needs a value"; index_url="$2"; shift ;;
      --index-url=*) index_url="${1#*=}" ;;
      --env-file) [ $# -ge 2 ] || fail "--env-file needs a value"; env_file="$2"; shift ;;
      --env-file=*) env_file="${1#*=}" ;;
      --force) force=1 ;;
      --no-start) no_start=1 ;;
      -h|--help) sg_usage; exit 0 ;;
      -*) sg_usage >&2; exit 2 ;;
      *) positional+=("$1") ;;
    esac
    shift
  done
  [ "${#positional[@]}" -ge 1 ] && [ "${#positional[@]}" -le 2 ] || { sg_usage >&2; exit 2; }
  action="${positional[0]}"
  group="${positional[1]:-}"
  toolbox_start
  case "$action" in
    validate|validate-index)
      [ -n "$group" ] || fail "validate requires a manifest filename"
      document="$(cat "$group")" || fail "cannot read $group"
      if [ "$action" = validate ]; then validate_manifest "$document"; else validate_catalog "$document"; fi
      echo "Snapshot metadata valid"
      return ;;
    list)
      if [ -n "$env_file" ] || [ -e "$SG_ROOT/.env" ]; then
        stack_init "$env_file"
        with_stack=1
      fi
      SG_TMP="$(mktemp -d)"
      trap 'rm -rf "$SG_TMP"; toolbox_cleanup' EXIT
      list_groups "$index_url" "$SG_TMP" "$with_stack"
      return ;;
    start|restore) ;;
    *) sg_usage >&2; exit 2 ;;
  esac
  stack_init "$env_file"
  # p2p-identity.sh prints the reason when the key is not usable.
  bash "$SG_ROOT/scripts/p2p-identity.sh" check --env-file "$SG_ENV_FILE" || exit 1
  mkdir -p "$SG_DATA" 2>/dev/null || permission_fail "$SG_DATA"
  # Serializes group restores and staged starts. Single-component restore
  # refuses to modify data managed by a group.
  lock_path="$SG_DATA/.snapshot-group.lock"
  { exec {lock_fd}>>"$lock_path"; } 2>/dev/null || permission_fail "$lock_path"
  flock -n "$lock_fd" ||
    fail "another snapshot-group.sh restore or start is running for this DATA_ROOT (lock: $lock_path); wait for it to finish"
  if [ "$action" = start ]; then
    start
  else
    [ -n "$group" ] || fail "restore requires an explicit group id or latest"
    SG_TMP="$(mktemp -d)"
    trap 'rm -rf "$SG_TMP"; toolbox_cleanup' EXIT
    resolve_restore_group "$group" "$index_url" "$SG_TMP"
    restore "$FETCHED_GROUP" "$force" "$no_start"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  trap 'echo "Interrupted; downstream services are not automatically started." >&2; exit 130' INT
  sg_main "$@"
fi
