# asteroid-toaster: a Toaster (Yocto web UI) server with one Toaster project
# per AsteroidOS watch, built the same way prepare-build.sh would.
#
#   podman build -t asteroid-toaster .
#   mkdir -p ~/asteroid-toaster
#   podman run -d --name asteroid-toaster --userns keep-id -p 0.0.0.0:8000:8000 \
#       -v ~/asteroid-toaster:/asteroid:z asteroid-toaster
#   podman logs -f asteroid-toaster          # wait for "Toaster is ready"
#   # 0.0.0.0 because Toaster listens on IPv4 only; also publishing on IPv6
#   # makes http://localhost fail with a reset when it resolves to ::1.
#   xdg-open http://localhost:8000
#
#   # queue image builds from the command line (they run one at a time):
#   podman exec asteroid-toaster asteroid-toaster queue dory sturgeon
#   podman exec asteroid-toaster asteroid-toaster queue          # every watch
#
# The volume at /asteroid holds the asteroid checkout, src/ (layers),
# build-<machine>/ (one build dir per watch), downloads/, sstate-cache/ and
# toaster.sqlite.  If /asteroid is empty the asteroid repo is cloned into it;
# an existing checkout used with prepare-build.sh also works (its build/ is
# left alone).

FROM ubuntu:noble

ARG ASTEROID_REPO=https://github.com/AsteroidOS/asteroid.git
ARG ASTEROID_BRANCH=2.0

# Host tar version to pin, or empty to keep Ubuntu's current one.
# Ubuntu's tar security update for CVE-2025-45582 (1.35+dfsg-3ubuntu0.2 and
# later) extracts through the openat2() syscall. The pseudo in walnascar
# (AsteroidOS 2.0) predates openat2 support, so every do_package fails with
# "got *at() syscall for unknown directory". The original noble build doesn't
# use openat2. Set TAR_VERSION= for master (wrynose), whose pseudo handles it.
ARG TAR_VERSION=1.35+dfsg-3build1

ENV DEBIAN_FRONTEND=noninteractive

# Same host packages as AsteroidOS' own Dockerfile, plus what Toaster and this
# wrapper need (pip for Django, curl, ps/kill, tini as init).
RUN apt-get update && apt-get upgrade -y && apt-get install -y \
        git build-essential cpio diffstat gawk file chrpath texinfo python3 \
        python3-packaging python3-setuptools wget shared-mime-info zstd \
        liblz4-tool locales \
        ca-certificates curl python3-pip procps tini \
    && if [ -n "$TAR_VERSION" ]; then \
           apt-get install -y --allow-downgrades "tar=$TAR_VERSION" && apt-mark hold tar; \
       fi \
    && rm -rf /var/lib/apt/lists/* \
    && localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8

ENV LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8

# Toaster's Python requirements, taken from the bitbake branch that
# prepare-build.sh pins, so Django matches what `toaster start` checks for.
RUN set -eu; \
    pb=$(curl -fsSL "$(echo "$ASTEROID_REPO" | sed -e 's|^https://github.com/|https://raw.githubusercontent.com/|' -e 's|\.git$||')/$ASTEROID_BRANCH/prepare-build.sh"); \
    bb_branch=$(printf '%s\n' "$pb" | sed -n 's|^ *"src/oe-core/bitbake  *[^ ]*  *\([^" ]*\).*|\1|p'); \
    echo "bitbake branch from prepare-build.sh: $bb_branch"; \
    curl -fsSL "https://raw.githubusercontent.com/openembedded/bitbake/$bb_branch/toaster-requirements.txt" -o /tmp/toaster-requirements.txt; \
    cat /tmp/toaster-requirements.txt; \
    pip3 install --no-cache-dir --break-system-packages -r /tmp/toaster-requirements.txt; \
    rm /tmp/toaster-requirements.txt

ENV ASTEROID_REPO=${ASTEROID_REPO} \
    ASTEROID_BRANCH=${ASTEROID_BRANCH} \
    ASTEROID_WORKDIR=/asteroid \
    TOASTER_PORT=8000 \
    IMAGE_TARGET=asteroid-image \
    PROJECT_PREFIX=asteroid-

# ---------------------------------------------------------------------------
# asteroid-toaster          main wrapper: start | update | queue | list | ...
# lib/projects.py           Toaster-side work, run through `manage.py shell`
#                           so it uses Toaster's ORM
# lib/asteroid_toaster_hook.py
#                           runtime fix-ups for Toaster's build controller,
#                           loaded through a .pth file so the bitbake checkout
#                           in src/ stays unmodified
# ---------------------------------------------------------------------------
COPY --chmod=755 asteroid-toaster /usr/local/bin/asteroid-toaster
COPY lib/projects.py lib/asteroid_toaster_hook.py /usr/local/lib/asteroid-toaster/
RUN site=$(python3 -c 'import site; print(site.getsitepackages()[0])') \
    && mkdir -p "$site" \
    && ln -s /usr/local/lib/asteroid-toaster/asteroid_toaster_hook.py "$site/" \
    && echo 'import asteroid_toaster_hook' > "$site/asteroid-toaster-hook.pth"

WORKDIR /asteroid
EXPOSE 8000
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/asteroid-toaster"]
CMD ["start"]
