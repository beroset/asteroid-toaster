# syntax=docker/dockerfile:1.4
#
# asteroid-toaster: a Toaster (Yocto web UI) server with one Toaster project
# per AsteroidOS watch, built the same way prepare-build.sh would.
#
# Needs heredoc support in the builder: podman >= 4.8 / buildah >= 1.33,
# or docker with BuildKit.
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
# Main wrapper: start | update | queue | list | <any command>
# ---------------------------------------------------------------------------
COPY --chmod=755 <<'END_OF_WRAPPER' /usr/local/bin/asteroid-toaster
#!/usr/bin/env bash
# Run Toaster with one project per AsteroidOS watch.
#
# Commands:
#   start            (default) fetch layers, prepare one build dir per watch,
#                    start Toaster and import/refresh one project per watch
#   update           like `prepare-build.sh update`: pull the asteroid repo
#                    and every layer, then exit (restart the container after)
#   queue [m ...]    queue $IMAGE_TARGET builds (all selected watches if none
#                    given) in the running Toaster; use with `podman exec`
#   list             show the watches and their Toaster projects
#   clear            cancel every queued or unfinished build, stop any running
#                    bitbake and free Toaster's build slot (a clean slate)
#   anything else    is executed as-is (e.g. bash)
#
# Environment:
#   DEVICES          watches to set up, space or comma separated
#                    (default: every device listed in prepare-build.sh)
#   TOASTER_PORT     web port inside the container (default 8000)
#   IMAGE_TARGET     image recipe to build (default asteroid-image)
#   PROJECT_PREFIX   Toaster project name prefix (default "asteroid-")
#   BB_NUMBER_THREADS, PARALLEL_MAKE
#                    written into every build dir if set (~2 GB RAM per thread)
#   RM_WORK=1        inherit rm_work to keep per-watch tmp/ small
#   FULL_BUILDHISTORY=1
#                    keep buildhistory's per-package records and git commits
#                    (by default only the image data Toaster shows is kept)
#   SHARE_HASHEQUIV=0
#                    give each watch its own hash-equivalence database instead
#                    of one shared one
#   SRCREV_POLICY    BB_SRCREV_POLICY for every build dir (default "cache":
#                    remember tag->commit lookups such as meta-asteroid's
#                    SRCREV = "0.2.40", so a parse doesn't need GitHub each
#                    time); set it empty for bitbake's default ("clear")
#   AUTOBUILD=1      queue a build of every selected watch after start

WORKDIR=${ASTEROID_WORKDIR:-/asteroid}
SRC="$WORKDIR/src"
TOASTER_BUILDDIR="$WORKDIR/toaster"   # Toaster's own build dir
# Where Toaster keeps toaster.sqlite depends on the bitbake version: the
# build dir's parent ($WORKDIR) up to 2.12, the build dir itself from 2.16
# ("toaster: support bitbake-setup"). `start` records the one bin/toaster
# picked here, so queue/list open the same database.
TOASTER_DIR_FILE="$TOASTER_BUILDDIR/.asteroid-toaster-dir"
PORT=${TOASTER_PORT:-8000}
IMAGE_TARGET=${IMAGE_TARGET:-asteroid-image}
PROJECT_PREFIX=${PROJECT_PREFIX:-asteroid-}

log()  { printf '\e[32m[asteroid-toaster]\e[39m %s\n' "$*"; }
warn() { printf '\e[35m[asteroid-toaster]\e[39m %s\n' "$*" >&2; }
die()  { printf '\e[91m[asteroid-toaster]\e[39m %s\n' "$*" >&2; exit 1; }

# With `--userns keep-id` HOME points at the host home, which does not exist here.
if [ -z "${HOME:-}" ] || ! mkdir -p "$HOME" 2>/dev/null || [ ! -w "$HOME" ]; then
    export HOME=/tmp/asteroid-home
    mkdir -p "$HOME"
fi

[ "$(id -u)" -ne 0 ] || die "bitbake refuses to run as root; use 'podman run --userns keep-id' (or -u <uid>)"

ensure_checkout() {
    if [ ! -f "$WORKDIR/prepare-build.sh" ]; then
        [ -z "$(ls -A "$WORKDIR" 2>/dev/null)" ] \
            || die "$WORKDIR has no prepare-build.sh and is not empty; mount an asteroid checkout or an empty dir"
        log "Cloning $ASTEROID_REPO ($ASTEROID_BRANCH) into $WORKDIR"
        git clone -b "$ASTEROID_BRANCH" "$ASTEROID_REPO" "$WORKDIR" || die "clone failed"
    fi
}

# Read the layer manifest (and, on branches that still have one, the device
# list) straight from prepare-build.sh, so this stays in step with upstream.
load_manifest() {
    eval "$(sed -n -e '/^declare -a devices=/p' \
                   -e '/^declare -a layers=(/,/^)/p' \
                   -e '/^declare -a layers_conf=(/,/^)/p' "$WORKDIR/prepare-build.sh" \
           | sed 's/^declare -a /declare -ga /')"   # -g: keep them global
    [ ${#layers[@]} -gt 0 ] && [ ${#layers_conf[@]} -gt 0 ] || die "could not parse prepare-build.sh"
}

# Settle the device list and the DEVICES selection. Needs src/meta-smartwatch,
# so call it after clone_layers.
resolve_devices() {
    # Newer prepare-build.sh (master) ships `devices=()` and fills it from
    # meta-smartwatch's machine configs (one layer can hold several machines);
    # do the same. 2.0 still has a fixed list, which is used as-is.
    if [ ${#devices[@]} -eq 0 ]; then
        mapfile -t devices < <(find "$SRC/meta-smartwatch" -path "*/conf/machine/*.conf" -type f \
                                   -exec basename {} .conf \; 2>/dev/null | sort)
    fi
    [ ${#devices[@]} -gt 0 ] || die "no devices found (prepare-build.sh list empty and no machine configs in src/meta-smartwatch)"

    if [ -n "${DEVICES:-}" ]; then
        read -r -a selected <<< "${DEVICES//,/ }"
        local d ok
        for d in "${selected[@]}"; do
            ok=false
            for ok_d in "${devices[@]}"; do [ "$d" = "$ok_d" ] && ok=true; done
            $ok || die "unknown device '$d' (known: ${devices[*]})"
        done
    else
        selected=("${devices[@]}")
    fi
}

# Same as prepare-build.sh's clone loop. Sequential on purpose: bitbake is
# cloned inside oe-core.
clone_layers() {
    local entry dir url branch commit
    for entry in "${layers[@]}"; do
        read -r dir url branch commit <<< "$entry"
        [ -d "$WORKDIR/$dir" ] && continue
        # master pins some layers to a bare commit hash in the branch column,
        # which `git clone -b` can't take: clone the default branch, then check
        # the commit out.
        if [[ $branch =~ ^[0-9a-f]{7,40}$ ]]; then
            commit=$branch
            log "Cloning $url in $dir at commit $commit"
            git clone "$url" "$WORKDIR/$dir" || die "error cloning $dir"
        else
            log "Cloning branch $branch of $url in $dir"
            git clone -b "$branch" "$url" "$WORKDIR/$dir" || die "error cloning $dir"
        fi
        if [ -n "$commit" ]; then git -C "$WORKDIR/$dir" checkout -q "$commit" || die "checkout $commit failed"; fi
    done
}

# Same as prepare-build.sh's pull_dir.
pull_dir() {
    local dir=$1 branch=$2
    [ -d "$dir/.git" ] || return 0
    if git -C "$dir" symbolic-ref HEAD >/dev/null 2>&1; then
        log "Pulling $dir"
        if git -C "$dir" remote get-url upstream >/dev/null 2>&1; then
            git -C "$dir" pull upstream --rebase "$branch"
        else
            git -C "$dir" pull --rebase
        fi || warn "error pulling $dir"
        git -C "$dir" checkout "$branch"
    else
        warn "Skipping $dir (detached HEAD)"
    fi
}

update_layers() {
    local entry dir url branch commit
    # prepare-build.sh pulls "master" here, which would switch a 2.0 checkout
    # to master; stay on whatever branch the checkout is on.
    pull_dir "$WORKDIR" "$(git -C "$WORKDIR" rev-parse --abbrev-ref HEAD)"
    for entry in "${layers[@]}"; do
        read -r dir url branch commit <<< "$entry"
        pull_dir "$WORKDIR/$dir" "$branch"
    done
}

# Same layer set as prepare-build.sh's update_layer_config, as absolute paths
# (Toaster's importer reads the file text and cannot expand ${SRCDIR}).
layer_paths() {
    local l
    for l in "${layers_conf[@]}"; do echo "$SRC/$l"; done
    (cd "$SRC" && find meta-smartwatch -mindepth 1 -name "*meta-*" -type d | sort) \
        | while read -r l; do echo "$SRC/$l"; done
}

# One build dir per watch: the equivalent of `prepare-build.sh <machine>`,
# with MACHINE written into local.conf instead of being exported.
prepare_builddir() {
    local m=$1
    local b="$WORKDIR/build-$m" l
    mkdir -p "$b/conf"

    if [ ! -e "$b/conf/local.conf" ]; then
        cat > "$b/conf/local.conf" <<EOF
# Created by asteroid-toaster: equivalent of 'prepare-build.sh $m'.
# Edit freely above the TOASTER_CONFIG section; Toaster rewrites that section
# from its project settings on every build.
DISTRO = "asteroid"
PACKAGE_CLASSES = "package_ipk"
MACHINE = "$m"

include conf/asteroid-toaster.inc
EOF
    fi

    # Settings owned by this wrapper; regenerated on every start.
    {
        echo "# Generated by asteroid-toaster on every start - do not edit."
        echo "# Toaster event capture (what 'source toaster start' adds to local.conf):"
        echo 'INHERIT += "toaster buildhistory"'
        # Toaster only reads buildhistory/images/ (installed-package-sizes.txt,
        # depends.dot); skip per-package history and the git commit each build.
        # buildhistory keeps itself out of task signatures, so sstate is unaffected.
        if [ "${FULL_BUILDHISTORY:-0}" != 1 ]; then
            echo 'BUILDHISTORY_FEATURES = "image"'
            echo 'BUILDHISTORY_COMMIT = "0"'
        fi
        # One hash-equivalence database for every watch.  sstate is already
        # shared (DL_DIR/SSTATE_DIR in Toaster's settings); sharing this too
        # means that when a task's inputs differ between watches but its output
        # is identical, every task downstream of it is reused from sstate
        # instead of rebuilt.  bitbake >= 2.18 has BB_HASHSERVE_DB_DIR; older
        # versions keep the database in PERSISTENT_DIR (sqlite caches only).
        if [ "${SHARE_HASHEQUIV:-1}" = 1 ]; then
            if grep -q BB_HASHSERVE_DB_DIR "$SRC/oe-core/bitbake/lib/bb/cooker.py" 2>/dev/null; then
                echo "BB_HASHSERVE_DB_DIR = \"$WORKDIR/hashserv\""
            else
                echo "PERSISTENT_DIR = \"$WORKDIR/persistent\""
            fi
        fi
        [ -n "${BB_NUMBER_THREADS:-}" ] && echo "BB_NUMBER_THREADS = \"$BB_NUMBER_THREADS\""
        [ -n "${PARALLEL_MAKE:-}" ]     && echo "PARALLEL_MAKE = \"$PARALLEL_MAKE\""
        [ "${RM_WORK:-0}" = 1 ]         && echo 'INHERIT += "rm_work"'
        # Recipes with a tag as SRCREV resolve it with `git ls-remote` on every
        # parse; with "cache" the answer is kept in cache/local_srcrevisions.dat.
        [ -n "${SRCREV_POLICY-cache}" ] && echo "BB_SRCREV_POLICY = \"${SRCREV_POLICY-cache}\""
        true
    } > "$b/conf/asteroid-toaster.inc"

    # Base layer list, regenerated every start (like 'prepare-build.sh update').
    # Layers added in the Toaster UI live in the TOASTER_CONFIG section that
    # Toaster appends here before each build, so they are not lost.
    {
        echo '# Generated by asteroid-toaster from prepare-build.sh.'
        echo 'BBPATH = "${TOPDIR}"'
        echo 'BBFILES ?= ""'
        echo
        echo 'BBLAYERS = " \'
        layer_paths | while read -r l; do echo "  $l \\"; done
        echo '  "'
    } > "$b/conf/bblayers.conf"
}

# Source oe-core's environment for Toaster's own build dir.
toaster_env() {
    [ -f "$SRC/oe-core/oe-init-build-env" ] || die "layers not fetched yet; run 'start' first"
    if [ -s "$TOASTER_DIR_FILE" ]; then
        TOASTER_DIR=$(cat "$TOASTER_DIR_FILE")
    elif [ -f "$TOASTER_BUILDDIR/toaster.sqlite" ]; then
        TOASTER_DIR="$TOASTER_BUILDDIR"
    else
        TOASTER_DIR="$WORKDIR"
    fi
    export TOASTER_DIR     # `toaster start` sets its own; this is for queue/list
    pushd "$SRC/oe-core" >/dev/null
    # shellcheck disable=SC1091
    . ./oe-init-build-env "$TOASTER_BUILDDIR" >/dev/null || die "oe-init-build-env failed"
    popd >/dev/null
    TOASTER_MANAGE="python3 $SRC/oe-core/bitbake/lib/toaster/manage.py"
}

run_projects_py() {
    local mode=$1; shift
    AT_MODE=$mode AT_MACHINES="$*" AT_WORKDIR="$WORKDIR" AT_PREFIX="$PROJECT_PREFIX" \
    AT_IMAGE="$IMAGE_TARGET" AT_LAYERS="$(layer_paths | tr '\n' ' ')" \
    AT_OE_BRANCH="$(git -C "$SRC/oe-core" rev-parse --abbrev-ref HEAD 2>/dev/null)" \
        $TOASTER_MANAGE shell < /usr/local/lib/asteroid-toaster/projects.py
}

# runbuilds dies if SIGUSR1 (Toaster's "new build queued" signal) arrives
# before it installs a handler, which takes a few seconds after it starts.
# Wait until /proc shows it catching SIGUSR1 (signal 10 = bit 0x200).
runbuilds_ready() {
    local pid mask i
    for i in $(seq 1 120); do
        pid=$(cat "$TOASTER_BUILDDIR/.runbuilds.pid" 2>/dev/null)
        mask=$(awk '/^SigCgt:/ {print $2}' "/proc/$pid/status" 2>/dev/null)
        if [ -n "$pid" ] && [ -n "$mask" ] && (( 0x$mask & 0x200 )); then
            return 0
        fi
        sleep 1
    done
    return 1
}

queue_builds() {
    if runbuilds_ready; then
        run_projects_py queue "$@"
    else
        warn "Toaster's build runner isn't ready; queuing without waking it up"
        AT_SIGNAL=0 run_projects_py queue "$@"
    fi
}

BITBAKE_BIN() { echo "$SRC/oe-core/bitbake/bin/bitbake"; }  # matches bitbake, -server, -worker

# A bitbake.lock left by a killed server holds its old port, and Toaster reads
# the port from that file when it starts the next build there.  Only call this
# when no bitbake is running.
remove_stale_bitbake_files() {
    local f
    for f in "$WORKDIR"/build-*/bitbake.lock "$WORKDIR"/build-*/bitbake.sock; do
        [ -e "$f" ] && rm -f -- "$f"
    done
    return 0
}

stop_toaster() {
    log "Stopping Toaster"
    # shellcheck disable=SC1090
    (cd "$TOASTER_BUILDDIR" && . "$SRC/oe-core/bitbake/bin/toaster" stop) || true
    [ -n "${TAIL_PID:-}" ] && kill "$TAIL_PID" 2>/dev/null
    exit 0
}

cmd_start() {
    ensure_checkout
    load_manifest
    clone_layers
    resolve_devices
    log "Preparing build dirs for: ${selected[*]}"
    local m
    for m in "${selected[@]}"; do prepare_builddir "$m"; done

    toaster_env
    rm -f "$TOASTER_BUILDDIR/.toastermain.pid" "$TOASTER_BUILDDIR/.runbuilds.pid"
    mkdir -p "$TOASTER_BUILDDIR/toaster_logs"
    remove_stale_bitbake_files
    if [ -s "$TOASTER_DIR/toaster.sqlite" ]; then
        # Nothing can be building yet: clear builds the last shutdown interrupted
        # (migrate first in case bitbake was updated).
        $TOASTER_MANAGE migrate --noinput >/dev/null \
            && run_projects_py recover \
            || warn "could not clear builds interrupted by the last shutdown"
    fi
    log "Starting Toaster on 0.0.0.0:$PORT (first start loads the layer index; this takes a while)"
    # shellcheck disable=SC1091
    . "$SRC/oe-core/bitbake/bin/toaster" start "webport=0.0.0.0:$PORT" || die "toaster start failed"
    echo "$TOASTER_DIR" > "$TOASTER_DIR_FILE"
    trap stop_toaster TERM INT HUP

    log "Importing Toaster projects"
    run_projects_py import "${selected[@]}" || die "project import failed"
    [ "${AUTOBUILD:-0}" = 1 ] && queue_builds "${selected[@]}"

    log "Toaster is ready: http://localhost:$PORT  (projects: ${PROJECT_PREFIX}<machine>)"
    tail -n 0 -F "$TOASTER_BUILDDIR/toaster_logs/web.log" \
                 "$TOASTER_BUILDDIR/toaster_logs/toaster_runbuilds.log" 2>/dev/null &
    TAIL_PID=$!

    # Stay up while both the web server and the build runner are alive.
    local web bld
    web=$(cat "$TOASTER_BUILDDIR/.toastermain.pid")
    bld=$(cat "$TOASTER_BUILDDIR/.runbuilds.pid")
    while kill -0 "$web" 2>/dev/null && kill -0 "$bld" 2>/dev/null; do
        sleep 5 & wait $!
    done
    warn "A Toaster process exited; see $TOASTER_BUILDDIR/toaster_logs/"
    stop_toaster
}

cmd_update() {
    ensure_checkout
    load_manifest
    clone_layers
    update_layers
    log "Sources updated. Restart the container to refresh build dirs and projects."
}

cmd_queue() {
    ensure_checkout
    load_manifest
    resolve_devices
    [ $# -gt 0 ] && selected=("$@")
    toaster_env
    [ -f "$TOASTER_BUILDDIR/.runbuilds.pid" ] || die "Toaster is not running in this container"
    [ -s "$TOASTER_DIR/toaster.sqlite" ] || die "no Toaster database at $TOASTER_DIR/toaster.sqlite; restart the container"
    queue_builds "${selected[@]}"
}

cmd_clear() {
    ensure_checkout
    load_manifest
    toaster_env
    [ -s "$TOASTER_DIR/toaster.sqlite" ] || die "no Toaster database at $TOASTER_DIR/toaster.sqlite"
    # Cancel the queue first so nothing new starts while bitbake shuts down.
    run_projects_py clear || die "could not update the Toaster database"
    local bb i
    bb=$(BITBAKE_BIN)
    if pgrep -f "$bb" >/dev/null; then
        log "Stopping running bitbake"
        pkill -TERM -f "$bb"
        for i in $(seq 1 60); do pgrep -f "$bb" >/dev/null || break; sleep 1; done
        pkill -KILL -f "$bb" 2>/dev/null && sleep 1
    fi
    remove_stale_bitbake_files
    # Again, for anything Toaster's UI process wrote while bitbake exited.
    run_projects_py clear
    log "Queue cleared; nothing is building. Use 'queue' to start again."
}

cmd_list() {
    ensure_checkout
    load_manifest
    resolve_devices
    toaster_env
    [ -s "$TOASTER_DIR/toaster.sqlite" ] || die "no Toaster database at $TOASTER_DIR/toaster.sqlite; start Toaster first"
    run_projects_py list "${selected[@]}"
}

cmd_help() {
    echo "Commands:"
    echo "   start            (default) fetch layers, prepare one build dir per watch,"
    echo "                    start Toaster and import/refresh one project per watch"
    echo "   update           like `prepare-build.sh update`: pull the asteroid repo"
    echo "                    and every layer, then exit (restart the container after)"
    echo "   queue [m ...]    queue $IMAGE_TARGET builds (all selected watches if none"
    echo "                    given) in the running Toaster; use with `podman exec`"
    echo "   list             show the watches and their Toaster projects"
    echo "   clear            cancel every queued or unfinished build, stop any running"
    echo "                    bitbake and free Toaster's build slot (a clean slate)"
    echo "   anything else    is executed as-is (e.g. bash)"
}

case "${1:-start}" in
    start)  shift || true; cmd_start ;;
    update) shift; cmd_update ;;
    queue)  shift; cmd_queue "$@" ;;
    list)   shift; cmd_list ;;
    help)   shift; cmd_help ;;
    clear)  shift; cmd_clear ;;
    *)      exec "$@" ;;
esac
END_OF_WRAPPER

# ---------------------------------------------------------------------------
# Toaster-side work, run through `manage.py shell` so it uses Toaster's ORM.
# ---------------------------------------------------------------------------
COPY <<'END_OF_PROJECTS_PY' /usr/local/lib/asteroid-toaster/projects.py
import os
import sys
from django.core.management import call_command
from orm.models import (Project, ProjectLayer, ProjectTarget, ToasterSetting,
                        Release, BitbakeVersion, signal_runbuilds)
from bldcontrol.models import BuildRequest

mode = os.environ["AT_MODE"]
machines = os.environ["AT_MACHINES"].split()
workdir = os.environ["AT_WORKDIR"]
prefix = os.environ["AT_PREFIX"]
image = os.environ["AT_IMAGE"]
layers = os.environ.get("AT_LAYERS", "").split()


def pname(machine):
    return prefix + machine


def say(msg):
    print("[asteroid-toaster] " + msg, flush=True)


def set_setting(name, value):
    s, _ = ToasterSetting.objects.get_or_create(name=name)
    s.value = value
    s.save()


def local_release():
    # A bitbake "version" with no git URL makes Toaster use the bitbake that
    # sits in src/oe-core/bitbake instead of cloning one; the release is just
    # a label shown in the UI.
    bbv, _ = BitbakeVersion.objects.get_or_create(
        name="asteroid-local", defaults=dict(giturl="", branch="", dirpath=""))
    rel, _ = Release.objects.get_or_create(
        name="asteroid",
        defaults=dict(
            description="AsteroidOS (layers from prepare-build.sh)",
            bitbake_version=bbv,
            branch_name=os.environ.get("AT_OE_BRANCH") or "HEAD",
            helptext="Builds use the layers checked out in src/ by asteroid-toaster."))
    return bbv, rel


def do_import():
    # Defaults Toaster copies into every new project.  IMAGE_FSTYPES is left
    # empty on purpose: Toaster writes it into local.conf, and an empty value
    # lets each watch's machine config supply its own types (ext4).
    set_setting("DEFCONF_DISTRO", "asteroid")
    set_setting("DEFCONF_PACKAGE_CLASSES", "package_ipk")
    set_setting("DEFCONF_IMAGE_FSTYPES", "")
    set_setting("DEFCONF_IMAGE_INSTALL:append", "")
    set_setting("DEFCONF_DL_DIR", os.path.join(workdir, "downloads"))
    set_setting("DEFCONF_SSTATE_DIR", os.path.join(workdir, "sstate-cache"))
    bbv, rel = local_release()

    for m in machines:
        bdir = os.path.join(workdir, "build-" + m)
        project = Project.objects.filter(name=pname(m)).first()
        if project is None:
            say("importing %s from %s" % (pname(m), bdir))
            call_command("buildimport", name=pname(m), path=bdir,
                         callback="", command="import")
        else:
            have = set(pl.layercommit.layer.local_source_dir
                       for pl in ProjectLayer.objects.filter(project=project))
            missing = [l for l in layers if l not in have]
            if missing:
                say("%s: adding layers %s" % (pname(m), " ".join(missing)))
                call_command("buildimport", name=pname(m), path=bdir,
                             callback="", command="reconfigure")

        project = Project.objects.get(name=pname(m))
        project.bitbake_version = bbv
        project.release = rel
        project.builddir = bdir
        project.merged_attr = True
        project.short_description = ("AsteroidOS " + m)[:50]
        project.save()
        # Finish the "project specific" import the way Toaster's own
        # "Update project" button does, so it behaves as a normal project.
        project.set_variable(Project.PROJECT_SPECIFIC_CALLBACK, "")
        project.set_variable(Project.PROJECT_SPECIFIC_ISNEW, "")
        project.set_variable(Project.PROJECT_SPECIFIC_STATUS, Project.PROJECT_SPECIFIC_NONE)
        project.set_variable("INTERNAL_PROJECT_SPECIFIC_SKIPRELEASE", "")
        project.set_variable(Project.PROJECT_SPECIFIC_DEFAULTIMAGE, image)
        project.set_variable("MACHINE", m)
    say("%d project(s) ready" % len(machines))


def do_queue():
    busy = (BuildRequest.REQ_CREATED, BuildRequest.REQ_QUEUED, BuildRequest.REQ_INPROGRESS)
    for m in machines:
        project = Project.objects.filter(name=pname(m)).first()
        if project is None:
            say("no project %s; is %s in DEVICES?" % (pname(m), m))
            continue
        if BuildRequest.objects.filter(project=project, state__in=busy).exists():
            say("%s already has a build queued or running" % pname(m))
            continue
        # Same steps as the Build button (toastergui XhrBuildRequest).
        ProjectTarget.objects.filter(project=project).delete()
        ProjectTarget.objects.create(project=project, target=image, task="")
        project.schedule_build()
        say("queued %s for %s" % (image, m))
    if os.environ.get("AT_SIGNAL", "1") == "1":
        signal_runbuilds()


def finish_requests(states, reason):
    """Close every BuildRequest in `states` and free the build environment.

    BuildRequest.save() silently ignores a state change to a lower number
    (cancelling=5 -> failed=3 is refused), so requests end as Toaster ends a
    cancelled build: state "completed" with the build's outcome "cancelled".
    """
    from django.utils import timezone
    from orm.models import Build
    from bldcontrol.models import BuildEnvironment, BRError
    for br in BuildRequest.objects.filter(state__in=states):
        BRError.objects.create(req=br, errtype="asteroid-toaster",
                               errmsg=reason, traceback="")
        if br.build is not None:
            if br.build.outcome == Build.IN_PROGRESS:
                br.build.outcome = Build.CANCELLED
                br.build.completed_on = timezone.now()
                br.build.save()
            br.state = BuildRequest.REQ_COMPLETED
        else:
            br.state = BuildRequest.REQ_COMPLETED if br.state > BuildRequest.REQ_FAILED \
                       else BuildRequest.REQ_FAILED
        br.save()
        say("%s: %s" % (br.project.name, reason))
    freed = BuildEnvironment.objects.exclude(
        lock=BuildEnvironment.LOCK_FREE).update(lock=BuildEnvironment.LOCK_FREE)
    if freed:
        say("released the build environment lock")


def do_recover():
    # Run before Toaster starts, when nothing can be building.  A build that was
    # running when the container stopped stays "in progress" (or "cancelling")
    # with the build environment locked, and runbuilds' own cleanup never frees
    # that, so every later request would wait for the build directory forever.
    # No signal afterwards: runbuilds' start-up pass schedules what's queued.
    finish_requests((BuildRequest.REQ_INPROGRESS, BuildRequest.REQ_CANCELLING),
                    "interrupted: Toaster stopped while this build was running")


def do_clear():
    # Cancel everything not finished, queued requests included.
    finish_requests((BuildRequest.REQ_CREATED, BuildRequest.REQ_QUEUED,
                     BuildRequest.REQ_INPROGRESS, BuildRequest.REQ_CANCELLING),
                    "cancelled by 'asteroid-toaster clear'")


def do_list():
    for m in machines:
        project = Project.objects.filter(name=pname(m)).first()
        if project is None:
            print("%-18s (no project)" % m)
            continue
        br = BuildRequest.objects.filter(project=project).order_by("-pk").first()
        state = br.get_state_display() if br else "never built"
        print("%-18s project id %-4d last build: %s" % (m, project.pk, state))


{"import": do_import, "queue": do_queue, "list": do_list,
 "recover": do_recover, "clear": do_clear}[mode]()
END_OF_PROJECTS_PY

# ---------------------------------------------------------------------------
# Runtime fix-ups for Toaster's build controller (bitbake 2.16 and later),
# loaded through a .pth file so the bitbake checkout in src/ stays unmodified.
# ---------------------------------------------------------------------------
COPY <<'END_OF_HOOK' /usr/local/lib/asteroid-toaster/asteroid_toaster_hook.py
"""Make Toaster >= bitbake 2.16 build projects whose layers are all local.

Since "toaster: support bitbake-setup" (bitbake 2.16), LocalhostBEController:
  * learns oe-core's location (oecore_dirname) only while git-cloning a layer
    named 'openembedded-core'.  With local layers it stays None and every
    build dies in os.path.join(None, 'oe-init-build-env') with "expected str,
    bytes or os.PathLike object, not NoneType".
  * decides whether a project is a bitbake-setup install from the third word
    of its release description, and counts anything unparseable as one.  That
    route needs an init-build-env file asteroid-toaster's builds don't have.

It also fixes the format of the variables Toaster writes into local.conf:
  * the merged-config writer uses '%s="%s"', and bitbake 2.18 warns about each
    line ("has a lack of whitespace around the assignment").

This patches the module when Toaster imports it.  The two oe-core fixes only
apply to bitbake >= 2.16; the spacing fix applies to every version.
"""
import builtins
import importlib.abc
import importlib.util
import os
import re
import sys

_TARGET = "bldcontrol.localhostbecontroller"
_RELEASE = "asteroid"          # the Release asteroid-toaster creates


def _find_oecore(layers):
    for brlayer in layers:
        paths = [getattr(brlayer, "local_source_dir", None)]
        try:
            paths.append(brlayer.layer_version.layer.local_source_dir)
        except Exception:
            pass
        for path in paths:
            if path:
                top = os.path.normpath(os.path.join(path, ".."))
                if os.path.exists(os.path.join(top, "oe-init-build-env")):
                    return top
    base = os.environ.get("BBBASEDIR")
    if base:
        top = os.path.normpath(os.path.join(base, ".."))
        if os.path.exists(os.path.join(top, "oe-init-build-env")):
            return top
    return None


_ASSIGNMENT = re.compile(r'^([^\s="]+)="(.*)"\n?$', re.S)


class _SpacedToasterSection:
    """File wrapper: inside the TOASTER_CONFIG section, write NAME="v" as
    NAME = "v".  Everything else (the user's own lines) passes through as is."""

    def __init__(self, f):
        self._f = f
        self._in_section = False

    def write(self, s):
        if "TOASTER_CONFIG_PROLOG" in s:
            self._in_section = True
        elif "TOASTER_CONFIG_EPILOG" in s:
            self._in_section = False
        elif self._in_section:
            m = _ASSIGNMENT.match(s)
            if m:
                s = '%s = "%s"\n' % (m.group(1), m.group(2))
        return self._f.write(s)

    def __enter__(self):
        self._f.__enter__()
        return self

    def __exit__(self, *exc):
        return self._f.__exit__(*exc)

    def __getattr__(self, name):
        return getattr(self._f, name)


def _open(file, mode="r", *args, **kwargs):
    f = builtins.open(file, mode, *args, **kwargs)
    if "w" in mode and str(file).endswith(os.path.join("conf", "local.conf")):
        return _SpacedToasterSection(f)
    return f


def _patch(module):
    cls = getattr(module, "LocalhostBEController", None)
    if cls is None or getattr(cls, "_asteroid_patched", False):
        return
    # The module looks up open() in its own globals before builtins.
    module.open = _open
    cls._asteroid_patched = True
    if "oecore_dirname" not in cls.__init__.__code__.co_names:
        return                  # pre-2.16 controller: no oe-core fixes needed
    orig_set_layers = cls.setLayers
    orig_trigger = cls.triggerBuild

    def setLayers(self, bitbake, layers, targets):
        result = orig_set_layers(self, bitbake, layers, targets)
        if not getattr(self, "oecore_dirname", None):
            self.oecore_dirname = _find_oecore(layers)
        if not getattr(self, "bitbake_dirname", None) and self.oecore_dirname:
            self.bitbake_dirname = os.path.join(self.oecore_dirname, "bitbake")
        return result

    def triggerBuild(self, bitbake, layers, variables, targets, brbe):
        # triggerBuild reads bitbake.req.project.release.description; Django
        # caches these related objects, so this in-memory change (never
        # saved) is what it sees.  "Yocto Project 5.0 ..." parses as a
        # pre-bitbake-setup release, i.e. the classic oe-init-build-env route.
        release = bitbake.req.project.release
        if release is not None and release.name == _RELEASE:
            release.description = "Yocto Project 5.0 (asteroid-toaster: oe-init-build-env layout)"
        return orig_trigger(self, bitbake, layers, variables, targets, brbe)

    cls.setLayers = setLayers
    cls.triggerBuild = triggerBuild


class _Finder(importlib.abc.MetaPathFinder):
    def find_spec(self, name, path, target=None):
        if name != _TARGET:
            return None
        sys.meta_path.remove(self)
        try:
            spec = importlib.util.find_spec(name)
        finally:
            sys.meta_path.insert(0, self)
        if spec is None or spec.loader is None:
            return spec
        exec_module = spec.loader.exec_module

        def exec_and_patch(module):
            exec_module(module)
            _patch(module)

        spec.loader.exec_module = exec_and_patch
        return spec


# Only Toaster's processes have TOASTER_DIR set; leave everything else alone.
if os.environ.get("TOASTER_DIR") and not any(isinstance(f, _Finder) for f in sys.meta_path):
    sys.meta_path.insert(0, _Finder())
END_OF_HOOK

RUN site=$(python3 -c 'import site; print(site.getsitepackages()[0])') \
    && mkdir -p "$site" \
    && ln -s /usr/local/lib/asteroid-toaster/asteroid_toaster_hook.py "$site/" \
    && echo 'import asteroid_toaster_hook' > "$site/asteroid-toaster-hook.pth"

WORKDIR /asteroid
EXPOSE 8000
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/asteroid-toaster"]
CMD ["start"]
