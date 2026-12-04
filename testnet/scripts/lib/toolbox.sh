# shellcheck shell=bash
# Helper tools from a pinned container image. Source this file (lib/env.sh
# does); callers define fail().
#
# The host needs only Docker, Compose v2, Bash and the base system utilities.
# jq, curl, sqlite3, GNU tar, ssh-keygen and socat run from TOOLBOX_IMAGE,
# built from toolbox/Dockerfile, so their versions do not depend on the host:
#
#   jqx / tb CMD...      quick tools (JSON, metadata downloads) in one helper
#                        container per script run, started by toolbox_start
#   toolbox_run ... --   long or data-heavy steps (snapshot download and
#                        extraction, validators) in their own container, with
#                        only the paths they need mounted
#
# Host paths are mounted at the same paths, so file arguments work unchanged.
# Containers run as the invoking user, with all capabilities dropped and
# without the Docker socket. Inside the image (DOGEOS_IN_TOOLBOX=1, which the
# tests also set) every tool runs directly.

# Releases pin the published image by digest (name:tag@sha256:...), like the
# node images in docker-compose.yml; .github/workflows/toolbox-image.yml
# publishes it. Keep the Compose service "toolbox" in step.
# DOGEOS_TOOLBOX_IMAGE is a process-environment override, not an .env setting.
TOOLBOX_IMAGE="${DOGEOS_TOOLBOX_IMAGE:-ghcr.io/dogeos69/rpc-toolbox:0.1.0@sha256:922fb8a79337826795fa420bae02e3c8992975893d3e3243bbb8b1d364ef4a30}"
# This network directory; mounted read-only at the same path in every container.
TOOLBOX_PACKAGE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TOOLBOX_CONTEXT="$TOOLBOX_PACKAGE/toolbox"
TOOLBOX_HARDENING=(--cap-drop ALL --security-opt no-new-privileges --init)

if ! declare -F fail >/dev/null; then
  fail() { echo "ERROR: $*" >&2; exit 1; }
fi

in_toolbox() {
  [ "${DOGEOS_IN_TOOLBOX:-}" = 1 ]
}

# Temporary files go to a private directory that the helper container also
# sees. Child scripts inherit it (and the helper) through the environment.
if ! in_toolbox && [ -z "${DOGEOS_TOOLBOX_TMP:-}" ]; then
  DOGEOS_TOOLBOX_TMP="$(mktemp -d)"
  DOGEOS_TOOLBOX_OWNER=$$
  export DOGEOS_TOOLBOX_TMP TMPDIR="$DOGEOS_TOOLBOX_TMP"
  trap toolbox_cleanup EXIT
fi

# toolbox_cleanup: remove the temporary directory this script created. Scripts
# that set their own EXIT trap call it from there. The helper container stops
# by itself when the script exits.
toolbox_cleanup() {
  if [ "${DOGEOS_TOOLBOX_OWNER:-}" = "$$" ] && [ -n "${DOGEOS_TOOLBOX_TMP:-}" ]; then
    rm -rf "$DOGEOS_TOOLBOX_TMP"
  fi
}

# toolbox_image: make TOOLBOX_IMAGE available: already present, pulled, or,
# for a tag not yet published (no digest), built from toolbox/Dockerfile.
toolbox_image() {
  in_toolbox && return 0
  [ -z "${TOOLBOX_IMAGE_READY:-}" ] || return 0
  if ! docker image inspect "$TOOLBOX_IMAGE" >/dev/null 2>&1 &&
     ! docker pull -q "$TOOLBOX_IMAGE" >/dev/null 2>&1; then
    # A digest pins the published image; a local build cannot match it.
    case "$TOOLBOX_IMAGE" in
      *@sha256:*) fail "cannot pull the toolbox image $TOOLBOX_IMAGE; check network access to the registry" ;;
    esac
    [ -f "$TOOLBOX_CONTEXT/Dockerfile" ] ||
      fail "cannot pull the toolbox image $TOOLBOX_IMAGE, and $TOOLBOX_CONTEXT/Dockerfile is missing"
    echo "Building the toolbox image $TOOLBOX_IMAGE from $TOOLBOX_CONTEXT (it could not be pulled)..." >&2
    docker build -q -t "$TOOLBOX_IMAGE" "$TOOLBOX_CONTEXT" >/dev/null ||
      fail "cannot build the toolbox image; check Docker and network access"
  fi
  TOOLBOX_IMAGE_READY=1
}

toolbox_user() {
  printf '%s:%s' "$(id -u)" "$(id -g)"
}

# toolbox_check_mount_path <path>: Docker --mount parses CSV options, so reject
# paths containing commas or newlines instead of letting them alter mount flags.
toolbox_check_mount_path() {
  case "$1" in
    *,*|*$'\n'*) fail "cannot bind-mount path containing commas or newlines: $1" ;;
  esac
}

# toolbox_append_proxy_env <array-name>: forward set proxy variables by name
# (so credentials in proxy URLs never appear in docker argv).
toolbox_append_proxy_env() {
  local -n _target="$1"
  local var
  for var in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
    if [ -n "${!var+x}" ]; then
      _target+=(-e "$var")
    fi
  done
}

# toolbox_check: fail fast when the helper container started by toolbox_start
# is no longer running (for example after a dockerd restart).
toolbox_check() {
  in_toolbox && return 0
  [ -n "${DOGEOS_TOOLBOX_CONTAINER:-}" ] || return 0
  docker exec "$DOGEOS_TOOLBOX_CONTAINER" true >/dev/null 2>&1 ||
    fail "the toolbox helper container ($DOGEOS_TOOLBOX_CONTAINER) is no longer running"
}

# toolbox_start: start this script's helper container (no-op inside the image,
# or when a parent script already started one). The container exits when the
# script does: its main process reads a pipe that only this shell holds open.
# Call it from the main shell, before the first jqx or tb.
toolbox_start() {
  in_toolbox && return 0
  [ -z "${DOGEOS_TOOLBOX_CONTAINER:-}" ] || return 0
  toolbox_image
  toolbox_check_mount_path "$TOOLBOX_PACKAGE"
  toolbox_check_mount_path "$DOGEOS_TOOLBOX_TMP"
  local name="dogeos-toolbox-$$-$RANDOM" _ proxy_args=()
  toolbox_append_proxy_env proxy_args
  # The descriptor stays open, unused, for the life of the script.
  # shellcheck disable=SC2034
  exec {TOOLBOX_KEEPALIVE}> >(exec docker run --rm -i --name "$name" --network host \
    --user "$(toolbox_user)" "${TOOLBOX_HARDENING[@]}" "${proxy_args[@]}" \
    --mount "type=bind,source=$TOOLBOX_PACKAGE,target=$TOOLBOX_PACKAGE,readonly" \
    --mount "type=bind,source=$DOGEOS_TOOLBOX_TMP,target=$DOGEOS_TOOLBOX_TMP" \
    "$TOOLBOX_IMAGE" cat >/dev/null 2>&1)
  for _ in $(seq 1 100); do
    if docker exec "$name" true >/dev/null 2>&1; then
      export DOGEOS_TOOLBOX_CONTAINER="$name"
      return 0
    fi
    sleep 0.2
  done
  fail "the toolbox helper container did not start (image $TOOLBOX_IMAGE)"
}

# tb [--stdin] CMD...: run a tool in the helper container. Standard input is
# passed only with --stdin, so a tool never consumes input meant for the
# calling shell. Without a helper (e.g. in a subshell before toolbox_start),
# a one-off container is used.
tb() {
  local stdin=false
  if [ "${1:-}" = --stdin ]; then stdin=true; shift; fi
  if in_toolbox; then
    if [ "$stdin" = true ]; then "$@"; else "$@" </dev/null; fi
    return
  fi
  if [ -n "${DOGEOS_TOOLBOX_CONTAINER:-}" ]; then
    if [ "$stdin" = true ]; then
      docker exec -i "$DOGEOS_TOOLBOX_CONTAINER" "$@"
    else
      docker exec "$DOGEOS_TOOLBOX_CONTAINER" "$@" </dev/null
    fi
    return
  fi
  if [ "$stdin" = true ]; then
    toolbox_run --stdin --network host -- "$@"
  else
    toolbox_run --network host -- "$@" </dev/null
  fi
}

# jqx ARGS...: jq. Reads standard input unless -n/--null-input is given.
jqx() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --null-input|-n*|-[!-]*n*) tb jq "$@"; return ;;
      --) break ;;
    esac
  done
  tb --stdin jq "$@"
}

# toolbox_run [--stdin] [--root] [--network MODE] [--mount PATH[:ro]]... -- CMD...
# Run one command in its own container. Each --mount bind-mounts a host path
# at the same path (read-write unless :ro). The network defaults to none.
toolbox_run() {
  local stdin=false user network=none args=() spec path
  user="$(toolbox_user)"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --stdin) stdin=true; shift ;;
      --root) user=0:0; shift ;;
      --network) network="$2"; shift 2 ;;
      --mount)
        spec="$2"; shift 2
        path="${spec%:ro}"
        toolbox_check_mount_path "$path"
        if [ "$path" != "$spec" ]; then
          args+=(--mount "type=bind,source=$path,target=$path,readonly")
        else
          args+=(--mount "type=bind,source=$path,target=$path")
        fi
        ;;
      --volume) args+=(--mount "type=volume,$2"); shift 2 ;;
      --) shift; break ;;
      *) fail "toolbox_run: unknown option $1" ;;
    esac
  done
  if in_toolbox; then
    "$@"
    return
  fi
  toolbox_image
  toolbox_check_mount_path "$TOOLBOX_PACKAGE"
  if [ "$stdin" = true ]; then args+=(-i); fi
  if [ "$network" != none ]; then
    toolbox_append_proxy_env args
  fi
  if [ -n "${DOGEOS_TOOLBOX_TMP:-}" ]; then
    toolbox_check_mount_path "$DOGEOS_TOOLBOX_TMP"
    args+=(-e "TMPDIR=$DOGEOS_TOOLBOX_TMP"
      --mount "type=bind,source=$DOGEOS_TOOLBOX_TMP,target=$DOGEOS_TOOLBOX_TMP")
  fi
  docker run --rm --network "$network" --user "$user" "${TOOLBOX_HARDENING[@]}" \
    --mount "type=bind,source=$TOOLBOX_PACKAGE,target=$TOOLBOX_PACKAGE,readonly" \
    "${args[@]}" "$TOOLBOX_IMAGE" "$@"
}

# toolbox_reexec NETWORK SCRIPT ARGS...: on the host, run SCRIPT again inside
# the toolbox image and exit with its status; inside the image, return.
# Arguments naming an existing path (a regular file, or anything with a "/")
# are made absolute and mounted read-only; standard input is passed through.
toolbox_reexec() {
  in_toolbox && return 0
  local network="$1" script arg mounts=() args=() absolute
  script="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"
  shift 2
  for arg in "$@"; do
    if [[ "$arg" != -* ]] && { [ -f "$arg" ] || { [[ "$arg" == */* ]] && [ -e "$arg" ]; }; }; then
      absolute="$(cd "$(dirname "$arg")" && pwd -P)/$(basename "$arg")"
      mounts+=(--mount "$absolute:ro")
      args+=("$absolute")
    else
      args+=("$arg")
    fi
  done
  local status=0
  toolbox_run --stdin --network "$network" "${mounts[@]}" -- bash "$script" "${args[@]}" || status=$?
  exit "$status"
}
