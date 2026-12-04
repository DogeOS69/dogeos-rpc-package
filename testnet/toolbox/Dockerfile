# Helper tools for this package's scripts. The scripts on the host need only
# Docker, Compose v2 and Bash; they run jq, curl, sqlite3, GNU tar, ssh-keygen
# and socat from this image (see scripts/lib/toolbox.sh).
#
# Published as the image named in scripts/lib/toolbox.sh. When it cannot be
# pulled, the scripts build it from this file. The base image is pinned by
# digest; rebuild and republish to pick up Debian security updates.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates coreutils curl findutils gawk jq openssh-client \
      socat sqlite3 tar util-linux \
 && rm -rf /var/lib/apt/lists/*

# Tells the scripts that the tools are local.
ENV DOGEOS_IN_TOOLBOX=1 LC_ALL=C HOME=/tmp
# Scripts start the image with --user matching the invoking host user.
USER 65534:65534
WORKDIR /tmp
ENTRYPOINT []
CMD ["bash"]
