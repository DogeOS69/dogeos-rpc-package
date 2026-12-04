#!/usr/bin/env bash
# Check that this host can run the package's scripts.
#
# Usage (in this network directory):
#   ./scripts/doctor.sh [--no-image]
#
# The host needs Docker Engine with Compose v2, Bash 4.4+ and the base system
# utilities every mainstream Linux distribution ships (GNU coreutils,
# util-linux, findutils, grep, sed, awk). Python, jq, curl, sqlite3, socat and
# GNU tar are not needed on the host: the scripts run them from the toolbox
# image, which this check pulls (or builds) and tests unless --no-image is given.
# Linux is the production target; macOS works for development only.
set -uo pipefail
export LC_ALL=C

NETWORK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CHECK_IMAGE=true
case "${1:-}" in
  --no-image) CHECK_IMAGE=false ;;
  -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  '') ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

problems=0
ok() { printf '  OK       %s\n' "$*"; }
missing() { printf '  MISSING  %s\n' "$*"; problems=$((problems + 1)); }
note() { printf '  NOTE     %s\n' "$*"; }

echo "Host"
case "$(uname -s)" in
  Linux) ok "Linux $(uname -r)" ;;
  Darwin) note "macOS: supported for development only; run production nodes on Linux" ;;
  *) note "$(uname -s): untested; run production nodes on Linux" ;;
esac
if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 4 ]; }; then
  ok "bash $BASH_VERSION"
else
  missing "bash 4.4 or newer (found $BASH_VERSION)"
fi

echo "Docker"
docker_ready=false
if ! command -v docker >/dev/null 2>&1; then
  missing "docker: install Docker Engine (https://docs.docker.com/engine/install/)"
elif ! docker info >/dev/null 2>&1; then
  missing "Docker daemon: not reachable; start it, or run as a user allowed to use Docker"
else
  ok "Docker Engine $(docker version --format '{{.Server.Version}}' 2>/dev/null)"
  if version="$(docker compose version --short 2>/dev/null)"; then
    ok "Docker Compose $version"
    docker_ready=true
  else
    missing "Docker Compose v2 plugin (the 'docker compose' command)"
  fi
fi

echo "Base utilities"
for tool in awk sed grep find mktemp od tr base64 id seq sync timeout date sha256sum flock; do
  if command -v "$tool" >/dev/null 2>&1; then
    :
  else
    missing "$tool"
  fi
done
# GNU options the scripts rely on.
readlink -m / >/dev/null 2>&1 || missing "GNU readlink (readlink -m)"
realpath -m / >/dev/null 2>&1 || missing "GNU realpath (realpath -m)"
stat -c %s / >/dev/null 2>&1 || missing "GNU stat (stat -c)"
df -PB1 / >/dev/null 2>&1 || missing "GNU df (df -B1)"
[ "$problems" -gt 0 ] || ok "coreutils, util-linux (flock), findutils, grep, sed, awk"

echo "Toolbox image"
if [ "$CHECK_IMAGE" = false ]; then
  note "skipped (--no-image)"
elif [ "$docker_ready" = false ]; then
  missing "toolbox image: needs Docker first"
else
  fail() { echo "  MISSING  $*"; exit 1; }
  # shellcheck source=testnet/scripts/lib/toolbox.sh
  . "$NETWORK_DIR/scripts/lib/toolbox.sh"
  if (toolbox_image) && versions="$(toolbox_run -- bash -c \
      'printf "%s, " "$(jq --version)" "curl $(curl --version | sed -n "1s/^curl \([^ ]*\).*/\1/p")" \
         "sqlite3 $(sqlite3 --version | cut -d" " -f1)" "$(tar --version | head -n 1)" \
         "$(socat -V | sed -n "s/^socat version \([^ ]*\).*/socat \1/p")"' 2>/dev/null)"; then
    ok "$TOOLBOX_IMAGE (${versions%, })"
  else
    missing "toolbox image $TOOLBOX_IMAGE: cannot pull, build or run it"
  fi
fi

echo
if [ "$problems" -eq 0 ]; then
  echo "This host can run the $(basename "$NETWORK_DIR") scripts."
else
  echo "$problems problem(s) found; fix them and rerun ./scripts/doctor.sh."
  exit 1
fi
