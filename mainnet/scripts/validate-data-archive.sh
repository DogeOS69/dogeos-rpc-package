#!/usr/bin/env bash
# Validate Dogecoin/L2Reth tar member types, paths and required data trees.
#
# Usage: ./scripts/validate-data-archive.sh ARCHIVE --component dogecoin|l2reth --network mainnet|testnet
#
# Reads the member list only; nothing is extracted. On the host it runs in the
# toolbox image (GNU tar); the archive is mounted read-only.
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C

VDA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/toolbox.sh
. "$VDA_DIR/lib/toolbox.sh"
# shellcheck source=lib/tar-members.sh
. "$VDA_DIR/lib/tar-members.sh"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

# validate_data_archive <archive> <component> <network>
validate_data_archive() {
  local archive="$1" component="$2" network="$3" members message
  members="$(mktemp)"
  tar_members "$archive" "$members"
  message="$(awk -F '\t' -v component="$component" -v network="$network" '
    function bad(text) { print text; failed = 1; exit }
    function endswith(s, suffix) { return length(s) >= length(suffix) && substr(s, length(s) - length(suffix) + 1) == suffix }
    {
      type = $1
      name = substr($0, index($0, "\t") + 1)
      sub(/\/+$/, "", name)
      if (type == "?") bad("cannot parse the archive listing: " name)
      # Escape-quoted names contain a backslash for any control character.
      if (index(name, "\\")) bad("unsafe archive path: " name)
      n = 0
      count = split(name, raw, "/")
      for (i = 1; i <= count; i++) if (raw[i] != "" && raw[i] != ".") part[++n] = raw[i]
      traversal = 0
      for (i = 1; i <= n; i++) if (part[i] == "..") traversal = 1
      if (substr(name, 1, 1) == "/" || traversal || n == 0 || part[1] != component)
        bad("unsafe archive path: " name)
      # Members must name the component root literally ("l2reth/...", not
      # "./l2reth/..." or "l2reth//db"), as tar extracts them.
      normalized = part[1]
      for (i = 2; i <= n; i++) normalized = normalized "/" part[i]
      if (normalized != name) bad("archive paths must be normalized: " name)
      if (type != "-" && type != "d") bad("links and special files are forbidden: " name)
      if (normalized in seen) bad("duplicate archive member: " name)
      seen[normalized] = 1
      if (n == 1 && type != "d") bad("archive root must be a directory")
      if (component == "l2reth") {
        if (n >= 2 && (part[2] == "jwt.hex" || part[2] == "reth.toml" || part[2] == "genesis" ||
            part[2] == "lost+found" || part[2] == "protocol_context.json" || part[2] == "known-peers.json"))
          bad("forbidden L2Reth tree: " name)
        if (n == 3 && part[2] == "db" && (part[3] == "lock" || part[3] == "mdbx.lck"))
          bad("database lock file: " name)
        if (n >= 2 && (endswith(part[n], "-wal") || endswith(part[n], "-shm") || endswith(part[n], "-journal")))
          bad("SQLite sidecar file: " name)
        # RocksDB info logs record the source host; numbered *.log WAL files are data.
        if (n == 3 && part[2] == "rocksdb" && (part[3] == "LOG" || part[3] == "LOCK" || index(part[3], "LOG.old.") == 1))
          bad("RocksDB info log or lock file: " name)
        for (i = 2; i <= n; i++)
          if (part[i] == "nodekey" || part[i] == "discovery-secret" || part[i] == "p2p-secret-key" ||
              part[i] == "l2reth-p2p.key" || part[i] == "l2reth-identity" || index(part[i], "keystore") == 1)
            bad("node key/keystore: " name)
      } else {
        for (i = 2; i <= n; i++)
          if (part[i] == "wallet.dat" || part[i] == "wallets" || part[i] == ".cookie" || part[i] == "peers.dat" ||
              part[i] == "banlist.dat" || part[i] == ".lock" || endswith(part[i], ".conf"))
            bad("forbidden Dogecoin data: " name)
      }
      prefix = part[1]
      directories[prefix] = 1
      for (i = 2; i < n; i++) { prefix = prefix "/" part[i]; directories[prefix] = 1 }
      if (type == "d") directories[normalized] = 1
      else files[normalized] = 1
    }
    END {
      if (failed) exit
      if (component == "l2reth") {
        required[1] = "l2reth/db/mdbx.dat"; required[2] = "l2reth/db/scroll.db"; total = 2
        if (!("l2reth/static_files" in directories)) { print "static_files must be a directory"; exit }
        if (!("l2reth/rocksdb" in directories)) { print "rocksdb must be a directory"; exit }
      } else {
        chain = "dogecoin/" (network == "testnet" ? "testnet3/" : "")
        required[1] = chain "blocks/index/CURRENT"; required[2] = chain "chainstate/CURRENT"; total = 2
      }
      missing = ""
      for (i = 1; i <= total; i++)
        if (!(required[i] in files)) missing = missing (missing == "" ? "" : ", ") required[i]
      if (missing != "") print "missing required regular data files: " missing
    }' "$members")"
  rm -f "$members"
  [ -z "$message" ] || fail "$message"
}

vda_main() {
  local archive="" component="" network=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --component) [ $# -ge 2 ] || fail "--component needs a value"; component="$2"; shift ;;
      --component=*) component="${1#*=}" ;;
      --network) [ $# -ge 2 ] || fail "--network needs a value"; network="$2"; shift ;;
      --network=*) network="${1#*=}" ;;
      -h|--help) sed -n '2,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
      -*) fail "unknown option: $1" ;;
      *) [ -z "$archive" ] || fail "only one archive may be given"; archive="$1" ;;
    esac
    shift
  done
  [ -n "$archive" ] || fail "an archive path is required"
  case "$component" in dogecoin|l2reth) ;; *) fail "--component must be dogecoin or l2reth" ;; esac
  case "$network" in mainnet|testnet) ;; *) fail "--network must be mainnet or testnet" ;; esac
  [ -f "$archive" ] || fail "archive not found: $archive"
  validate_data_archive "$archive" "$component" "$network"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  toolbox_reexec none "${BASH_SOURCE[0]}" "$@"
  vda_main "$@"
fi
