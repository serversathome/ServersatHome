#!/usr/bin/env bash
# ============================================================================
# Emby hardware transcoding, set up automatically, for an Emby server that
# is already running in Docker. (Jellyfin has its own script:
# jellyfin-hw-transcoding.sh.)
#
# What it does, in order:
#   1. Finds your Emby container: the official emby/embyserver image or
#      linuxserver/emby.
#   2. Detects a GPU (NVIDIA, Intel or AMD, dedicated or integrated).
#   3. Explains how Emby uses it: Emby runs its own hardware detection every
#      time it starts and turns on every hardware codec it finds (in its
#      default order), so there is nothing for the script to measure.
#      After the restart it reads Emby's hardware detection log and reports
#      what Emby found: hardware codecs, HDR tone mapping (in the GPU driver
#      or through OpenCL) and the settings Emby started with.
#   4. Checks that the Emby container can use the GPU. If it cannot and it
#      was started with Docker Compose (Dockge, plain compose), it offers to
#      add what is missing to the compose file (a backup is kept) and
#      recreates the container. Otherwise it prints exactly what to add.
#      What it adds is read from this host, never assumed:
#        Intel / AMD, official image:    GIDLIST gets the GIDs that own this
#                     host's render and card nodes (commented with each
#                     device), plus devices: /dev/dri. That image runs Emby
#                     with the groups in GIDLIST, so group_add doesn't reach it.
#        Intel / AMD, linuxserver image: group_add with those GIDs, plus
#                     devices: /dev/dri.
#        NVIDIA:      runtime: nvidia plus NVIDIA_VISIBLE_DEVICES and
#                     NVIDIA_DRIVER_CAPABILITIES=all in environment: when
#                     Docker has the nvidia runtime (TrueNAS does once the
#                     NVIDIA driver is on); a deploy: GPU reservation if not.
#   5. Switches hardware acceleration on in Emby's transcoding settings,
#      edited while the container is briefly stopped. Emby 4.10 and later
#      keep them in their database (data/library.db, the config_encoding
#      entry); older Emby in config/encoding.xml:
#      "Enable hardware acceleration when available" = Yes (an Advanced
#      codec list is kept as it is), hardware encoding on, and HDR tone
#      mapping on the GPU. Every other setting is kept and a backup is left
#      next to the database (or file). No Emby login or API key needed: the
#      API that saves these settings requires an admin login.
#
# Emby only uses the GPU for transcoding with an Emby Premiere subscription.
#
# Works on any Linux host that runs Emby in Docker: TrueNAS SCALE, Ubuntu,
# Debian, a Proxmox VM (with the GPU passed through) or a Proxmox LXC (with
# /dev/dri passed in). Needs bash, python3 and Docker. Nothing runs inside
# the Emby container, since the official image may have no shell.
#
# Safe to re-run. Nothing is changed without asking (unless --yes).
# Set NO_COLOR=1 for plain output.
#
# Run as root on the Docker host (TrueNAS shell, or any Linux Docker host):
#   sudo su -c "wget -O emby-hw-transcoding.sh https://raw.githubusercontent.com/serversathome/ServersatHome/refs/heads/main/emby-hw-transcoding.sh && bash emby-hw-transcoding.sh"
#
# Options:
#   --container NAME   the Emby container (asked if there are several)
#   --yes              answer yes to every question (non-interactive)
# ============================================================================

# shellcheck disable=SC2015
set -uo pipefail

# ── Output ──────────────────────────────────────────────────────────────────
# Colors only on a terminal (and never with NO_COLOR). Long messages are
# wrapped and indented so they stay readable in a narrow shell window.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    B=$'\e[1m'; D=$'\e[2m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'
else
    B=""; D=""; G=""; Y=""; R=""; C=""; N=""
fi
TOTAL_STEPS=5
# _wrap <first-line prefix> <text>: wrapped at 76 columns, later lines indented 4.
_wrap() {
    local first="$1" line n=0; shift
    while IFS= read -r line; do
        if [ $n -eq 0 ]; then echo "$first$line"; else echo "    $line"; fi
        n=1
    done < <(printf '%s\n' "$*" | fold -s -w 72)
}
step()   { echo ""; echo "${B}${C}Step $1 of $TOTAL_STEPS · $2${N}"; }
say()    { _wrap "  " "$*"; }
detail() { _wrap "  ${D}" "$*"; [ -n "$D" ] && printf '%s' "$N"; }
ok()     { _wrap "  ${G}✔${N} " "$*"; }
note()   { _wrap "  ${C}ℹ${N} " "$*"; }
warn()   { _wrap "  ${Y}⚠${N} " "$*"; }
die()    { echo "" >&2; _wrap "  ${R}✖${N} " "$*" >&2; echo "" >&2; exit 1; }
declare -a TODO_LIST=()
todo() { TODO_LIST+=("$*"); warn "$*"; }

usage() { awk 'NR > 2 && /^# =+$/ { exit } NR > 2' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

CONTAINER=""; ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --container) CONTAINER="${2:-}"; shift 2 ;;
        --container=*) CONTAINER="${1#*=}"; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        -h|--help) usage ;;
        *) die "Unknown option '$1' (see --help)." ;;
    esac
done

# confirm <question>  -> 0 for yes
confirm() {
    local a
    echo ""
    [ "$ASSUME_YES" = 1 ] && { _wrap "  ${B}?${N} " "$1 [y/N] yes (--yes)"; return 0; }
    _wrap "  ${B}?${N} " "$1"
    read -rp "    Continue? [y/N] " a
    [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# wait_for <description> <timeout-seconds> <command...>
wait_for() {
    local what="$1" timeout="$2"; shift 2
    local waited=0
    say "Waiting for $what (this can take up to $(( timeout / 60 )) minutes)..."
    until "$@" >/dev/null 2>&1; do
        sleep 5; waited=$(( waited + 5 ))
        [ "$waited" -ge "$timeout" ] && return 1
        [ $(( waited % 30 )) -eq 0 ] && detail "still waiting (${waited}s so far)"
    done
    return 0
}

RUN_START=$(date +%s)
WORK_DIR=$(mktemp -d)
PATCHED=""
trap 'rm -rf "$WORK_DIR"; [ -n "$PATCHED" ] && rm -f "$PATCHED"' EXIT

# Friendly names for what the script prints.
accel_name() {
    case "$1" in
        auto) echo "Chosen by Emby (it detects your GPU itself)" ;;
        none|"") echo "None (software only)" ;; *) echo "$1" ;;
    esac
}
# "Intel Corporation CometLake-S GT2 [UHD Graphics 630] (rev 03)" -> "Intel UHD Graphics 630 (CometLake-S GT2)"
pretty_gpu() {
    python3 - "$1" "$2" <<'PY'
import re, sys
name, vendor = sys.argv[1].strip(), sys.argv[2]
if vendor == "nvidia":
    print(name if name.lower().startswith("nvidia") else "NVIDIA " + name); sys.exit()
name = re.sub(r"\s*\(rev [0-9a-f]+\)\s*$", "", name)
brackets = [b for b in re.findall(r"\[([^\]]+)\]", name) if b != "AMD/ATI"]
rest = re.sub(r"\[[^\]]*\]", "", name)
rest = re.sub(r"^(Intel Corporation|Advanced Micro Devices, Inc\.|AMD)\s*", "", rest).strip()
brand = {"intel": "Intel", "amd": "AMD"}.get(vendor, "")
if brackets:
    model = brackets[-1] if brackets[-1].lower().startswith(brand.lower()) else f"{brand} {brackets[-1]}"
    print(f"{model} ({rest})" if rest else model)
else:
    print(f"{brand} {rest}".strip() or sys.argv[1])
PY
}
# ── Pre-flight ──────────────────────────────────────────────────────────────
[ "$(id -u)" -eq 0 ] || die "Run this script as root (sudo su)."
command -v docker  >/dev/null 2>&1 || die "Docker isn't installed on this machine. Run this script where Emby's container runs (inside the VM or LXC on Proxmox)."
command -v python3 >/dev/null 2>&1 || die "python3 isn't installed. Install it (Ubuntu/Debian/Proxmox: apt install python3) and run this script again."
docker info >/dev/null 2>&1 || die "Docker isn't answering. Start it (Ubuntu/Debian: systemctl start docker; TrueNAS: enable the Apps service) and run this script again."
# Docker Compose v2 (docker compose) or the older standalone docker-compose.
COMPOSE=()
if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then COMPOSE=(docker-compose); fi
# In an LXC container (common on Proxmox) /sys shows the host's GPU even when
# /dev/dri has not been passed into the container.
IN_LXC=0
{ [ "$(systemd-detect-virt -c 2>/dev/null)" = lxc ] || grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; } && IN_LXC=1

# ── 1. The Emby container ───────────────────────────────────────────────────
# Any container whose image repository is called "emby" or "embyserver" (tag
# and registry ignored), so EmbyStat and friends are not offered.
echo ""
echo "${B}Emby hardware transcoding setup${N}"
detail "Finds your GPU and sets Emby up to use it. Nothing is changed without asking first."

# is_emby_image <image> -> 0 for emby/embyserver, linuxserver/emby, ...
is_emby_image() {
    python3 -c '
import re, sys
repo = re.sub(r":[^/]*$", "", re.sub(r"@.*$", "", sys.argv[1])).rsplit("/", 1)[-1].lower()
sys.exit(0 if repo in ("emby", "embyserver") else 1)' "$1"
}
step 1 "Finding your Emby container"
if [ -z "$CONTAINER" ]; then
    mapfile -t CANDIDATES < <(docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.State}}' | while IFS=$'\t' read -r n img st; do
        is_emby_image "$img" && printf '%s\t%s\t%s\n' "$n" "$img" "$st"
    done)
    case "${#CANDIDATES[@]}" in
        0) die "No Emby container found on this host (no container uses an image named emby or embyserver). If yours has a different image, run the script with --container NAME." ;;
        1) CONTAINER="${CANDIDATES[0]%%$'\t'*}" ;;
        *)
            say "There are several Emby containers here:"
            for i in "${!CANDIDATES[@]}"; do
                IFS=$'\t' read -r n img st <<<"${CANDIDATES[$i]}"
                printf '    %d) %-20s %s%s%s\n' "$(( i + 1 ))" "$n" "$D" "$img, $st" "$N"
            done
            [ "$ASSUME_YES" = 1 ] && die "There are several Emby containers; pick one with --container NAME."
            while :; do
                read -rp "    Which one should be set up? [1-${#CANDIDATES[@]}] " pick
                if [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le "${#CANDIDATES[@]}" ]; then
                    CONTAINER="${CANDIDATES[$(( pick - 1 ))]%%$'\t'*}"; break
                fi
            done ;;
    esac
fi
docker inspect "$CONTAINER" >/dev/null 2>&1 || die "There is no container called '$CONTAINER'."

# inspect_container -> sets C_* from docker inspect (image, state, GPU access,
# compose labels, user, how to reach port 8096).
inspect_container() {
    local facts
    facts=$(docker inspect "$CONTAINER" | python3 -c '
import json, shlex, sys
c = json.load(sys.stdin)[0]
h, cfg, ns = c.get("HostConfig") or {}, c.get("Config") or {}, c.get("NetworkSettings") or {}
env = dict(e.split("=", 1) for e in (cfg.get("Env") or []) if "=" in e)
labels = cfg.get("Labels") or {}
dri = bool(h.get("Privileged")) \
    or any((d.get("PathOnHost") or "").startswith("/dev/dri") for d in (h.get("Devices") or [])) \
    or any((m.get("Source") or "").startswith("/dev/dri") for m in (c.get("Mounts") or []))
nv_caps = []
nvidia = h.get("Runtime") == "nvidia" and env.get("NVIDIA_VISIBLE_DEVICES", "") not in ("", "void", "none")
for r in h.get("DeviceRequests") or []:
    caps = [x for group in (r.get("Capabilities") or []) for x in group]
    if r.get("Driver") == "nvidia" or "gpu" in caps:
        nvidia = True; nv_caps += caps
mounts = [{"src": m.get("Source", ""), "dst": m.get("Destination", "")} for m in (c.get("Mounts") or [])]
out = {
    "C_IMAGE": cfg.get("Image", ""), "C_STATE": (c.get("State") or {}).get("Status", ""),
    "C_DRI": int(dri), "C_NVIDIA": int(nvidia),
    "C_NV_CAPS": ",".join(nv_caps), "C_NV_ENVCAPS": env.get("NVIDIA_DRIVER_CAPABILITIES", ""),
    "C_GROUPS": ",".join(str(g) for g in (h.get("GroupAdd") or [])), "C_USER": cfg.get("User", ""),
    "C_PROJECT": labels.get("com.docker.compose.project", ""), "C_SERVICE": labels.get("com.docker.compose.service", ""),
    "C_WORKDIR": labels.get("com.docker.compose.project.working_dir", ""),
    "C_FILES": labels.get("com.docker.compose.project.config_files", ""),
    "C_ENVFILES": labels.get("com.docker.compose.project.environment_file", ""),
    "C_MOUNTS": json.dumps(mounts), "C_GIDLIST": env.get("GIDLIST", ""),
    # The user Emby runs as: UID/GID in the official image (default 2),
    # PUID/PGID in the linuxserver image (default 911).
    "C_RUN_UID": env.get("UID") or env.get("PUID") or ("911" if "linuxserver" in cfg.get("Image", "") else "2"),
    "C_RUN_GID": env.get("GID") or env.get("PGID") or ("911" if "linuxserver" in cfg.get("Image", "") else "2"),
}
for k, v in out.items():
    print(k + "=" + shlex.quote(str(v)))')
    [ -n "$facts" ] || die "Could not read 'docker inspect $CONTAINER'."
    eval "$facts"
}
inspect_container
if ! is_emby_image "$C_IMAGE" && [[ "${CONTAINER,,}" != *emby* ]]; then
    die "'$CONTAINER' ($C_IMAGE) doesn't look like Emby. This script supports the emby/embyserver and linuxserver/emby images; for Jellyfin use jellyfin-hw-transcoding.sh."
fi
APP="Emby"
# The official Emby image runs Emby as UID/GID with extra groups from the
# GIDLIST variable; group_add doesn't reach Emby's process there.
EMBY_OFFICIAL=0
[[ "$C_IMAGE" != *linuxserver* ]] && EMBY_OFFICIAL=1
# Emby logs this once it has started and loaded its settings.
APP_READY="All entry points have started"
ok "Found ${B}$APP${N} in container ${B}$CONTAINER${N}$([ "$C_STATE" = running ] || echo " (currently $C_STATE)")"
detail "Image: $C_IMAGE"
[ -n "$C_PROJECT" ] && detail "Started by Docker Compose: ${C_FILES:-compose file not recorded}"

# ── 2. GPU detection ────────────────────────────────────────────────────────
#   NVIDIA : needs the NVIDIA driver on the host (TrueNAS: Apps > Settings >
#            Install NVIDIA Drivers) and the NVIDIA container toolkit.
#   Intel / AMD : the render node under /dev/dri, plus the groups that own it.
# Preference when several are present: NVIDIA, then Intel, then AMD.
GPU_VENDOR="none"; GPU_NAME=""; GPU_RENDER=""; GPU_NOTE=""
NVIDIA_DRIVER_HINT="install the NVIDIA driver and the NVIDIA Container Toolkit (on TrueNAS: turn on 'Install NVIDIA Drivers' under Apps > Settings)"
detect_gpu() {
    local node vendor dev
    if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
        GPU_VENDOR="nvidia"
        GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
        return 0
    fi
    if lspci 2>/dev/null | grep -iE 'vga|3d|display' | grep -qi nvidia; then
        GPU_NOTE="An NVIDIA GPU is in the PCI list but its driver is not loaded: $NVIDIA_DRIVER_HINT, then re-run this script."
    fi
    for node in /sys/class/drm/renderD*; do
        [ -r "$node/device/vendor" ] || continue
        vendor=$(cat "$node/device/vendor")
        case "$vendor" in
            0x8086) GPU_VENDOR="intel"; GPU_RENDER="/dev/dri/${node##*/}"; break ;;
            0x1002) [ "$GPU_VENDOR" = "none" ] && { GPU_VENDOR="amd"; GPU_RENDER="/dev/dri/${node##*/}"; } ;;
        esac
    done
    if [ "$GPU_VENDOR" != "none" ] && [ ! -c "$GPU_RENDER" ]; then
        if [ "$IN_LXC" = 1 ]; then
            GPU_NOTE="This is an LXC container: the host has a ${GPU_VENDOR^^} GPU, but $GPU_RENDER hasn't been passed into this container. On Proxmox: select the LXC, then Resources > Add > Device Passthrough, add $GPU_RENDER (and /dev/dri/card0), restart the LXC and run this script again."
        else
            GPU_NOTE="The ${GPU_VENDOR^^} GPU is listed, but $GPU_RENDER doesn't exist on this machine, so Docker can't hand it to $APP."
        fi
        GPU_VENDOR="none"
    fi
    if [ "$GPU_VENDOR" != "none" ]; then
        dev=$(basename "$(readlink -f "/sys/class/drm/${GPU_RENDER##*/}/device" 2>/dev/null)" 2>/dev/null)
        GPU_NAME=$(lspci -s "$dev" 2>/dev/null | sed 's/^[0-9a-f:.]* [^:]*: //' | head -1)
        [ -z "$GPU_NOTE" ] || GPU_NOTE="an NVIDIA GPU is also present but its driver is not loaded ($NVIDIA_DRIVER_HINT); the ${GPU_VENDOR^^} GPU is used instead"
    fi
}
detect_gpu
step 2 "Looking for a GPU"
GPU_DRI_NODES=$(find /dev/dri -maxdepth 1 -name 'card*' -o -name 'renderD*' 2>/dev/null | sed 's|.*/||' | sort | tr '\n' ' ')
GPU_DISPLAYS=$(lspci 2>/dev/null | grep -iE 'vga|3d|display' | sed 's/^[0-9a-f:.]* //')
if [ "$GPU_VENDOR" = none ]; then
    warn "No GPU that $APP can use was found, so $APP will keep transcoding on the CPU."
    if [ -n "$GPU_DISPLAYS" ] && ! printf '%s\n' "$GPU_DISPLAYS" | grep -viE '1234:1111|qemu|bochs|virtio|vmware|hyper-v|microsoft corporation|red hat' | grep -q .; then
        say "This looks like a virtual machine whose real GPU hasn't been passed through. Pass the GPU to the VM (on Proxmox: Hardware > Add > PCI Device), then run this script again."
    elif [[ "$GPU_DRI_NODES" == *card* ]]; then
        say "There is a display device, but no video engine $APP can use: its driver isn't loaded, or the GPU can't encode video."
    fi
    [ -n "$GPU_NOTE" ] && say "$GPU_NOTE"
    echo ""
    detail "What was checked: nvidia-smi, /dev/dri (${GPU_DRI_NODES:-empty}), and the PCI display adapters:"
    printf '%s\n' "${GPU_DISPLAYS:-(none)}" | sed "s/^/      ${D}/; s/\$/${N}/"
    echo ""
    say "Nothing was changed."
    exit 0
fi
GPU_PRETTY=$(pretty_gpu "${GPU_NAME:-${GPU_VENDOR^^} GPU}" "$GPU_VENDOR")
ok "Found ${B}$GPU_PRETTY${N}"
[ "$GPU_VENDOR" != nvidia ] && detail "Device: $GPU_RENDER"
[ -n "$GPU_NOTE" ] && note "$GPU_NOTE"

# ── 3. How Emby uses the GPU ────────────────────────────────────────────────
# Emby runs its own hardware detection (ffdetect) every time it starts and
# turns on the codecs it finds, so there is nothing to measure here.
step 3 "How Emby will use your GPU"
say "Emby tests your GPU itself each time it starts and turns on every hardware codec it finds, in its own default order. So this script only needs to give Emby the GPU and switch hardware acceleration on; at the end it reads Emby's detection log to show what Emby found, including HDR tone mapping."
note "Emby only uses the GPU for transcoding with an Emby Premiere subscription. Without one, the settings are saved but Emby keeps transcoding on the CPU."
GPU_ACCEL="auto"

# ── 4. GPU passthrough into the Emby container ─────────────────────────────
# Intel / AMD: /dev/dri plus the groups that own the render and card nodes:
# in GIDLIST for the official image, group_add for linuxserver's (which also
# fixes group membership itself, so group_add is harmless there).
# Everything comes from this host: the GIDs are the groups that own its own
# render and card nodes, and each one is commented with the device it opens.
# NVIDIA: "runtime: nvidia" plus NVIDIA_VISIBLE_DEVICES / NVIDIA_DRIVER_
# CAPABILITIES=all when Docker has the nvidia runtime registered (TrueNAS does
# once its NVIDIA driver is on); otherwise a GPU device reservation whose
# capabilities include "video". Without "video" NVENC/NVDEC are missing
# inside the container even though nvidia-smi works.
# Official Emby image: the GIDs go into its GIDLIST variable instead.
RENDER_GID=""; VIDEO_GID=""; CARD_NODE=""; GID_NOTES=""
if [ "$GPU_VENDOR" != nvidia ]; then
    RENDER_GID=$(stat -c '%g' "$GPU_RENDER")
    card_node=$(find "/sys/class/drm/${GPU_RENDER##*/}/device/drm" -maxdepth 1 -name 'card*' 2>/dev/null | head -1)
    [ -n "$card_node" ] && [ -c "/dev/dri/${card_node##*/}" ] && CARD_NODE="/dev/dri/${card_node##*/}"
    VIDEO_GID=$(stat -c '%g' "$CARD_NODE" 2>/dev/null || echo "$RENDER_GID")
    if [ -n "$CARD_NODE" ] && [ "$VIDEO_GID" = "$RENDER_GID" ]; then
        GID_NOTES="$RENDER_GID=Access to $GPU_RENDER and $CARD_NODE"
    else
        GID_NOTES="$RENDER_GID=Access to $GPU_RENDER"
        [ -n "$CARD_NODE" ] && GID_NOTES+=",$VIDEO_GID=Access to $CARD_NODE"
    fi
fi
GIDS="$RENDER_GID"; [ -n "$VIDEO_GID" ] && [ "$VIDEO_GID" != "$RENDER_GID" ] && GIDS+=",$VIDEO_GID"
NV_RUNTIME=0
[ "$GPU_VENDOR" = nvidia ] && docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"' && NV_RUNTIME=1

manual_snippet() {
    if [ "$GPU_VENDOR" = nvidia ] && [ "$NV_RUNTIME" = 1 ]; then
        cat <<EOF
        runtime: nvidia
        environment:
          - NVIDIA_VISIBLE_DEVICES=all
          - NVIDIA_DRIVER_CAPABILITIES=all
EOF
        echo ""
        detail "(Add the two NVIDIA_ lines to your existing environment: list rather than making a second one.)"
        detail "Started with docker run instead? Use: --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all -e NVIDIA_DRIVER_CAPABILITIES=all"
    elif [ "$GPU_VENDOR" = nvidia ]; then
        cat <<EOF
        deploy:
          resources:
            reservations:
              devices:
                - driver: nvidia
                  count: all
                  capabilities: [gpu, compute, utility, video]
EOF
        echo ""
        detail "Started with docker run instead? Use: --gpus 'all,\"capabilities=compute,utility,video\"'"
    elif [ "$EMBY_OFFICIAL" = 1 ]; then
        local g
        IFS=, read -ra g <<<"$GIDS"
        echo "        environment:"
        echo "          - GIDLIST=$(gidlist_value)  # GPU access: $(gid_comment)"
        echo "        devices:"
        echo "          - /dev/dri:/dev/dri"
        echo ""
        detail "(Add GIDLIST to your existing environment: list rather than making a second one. If GIDLIST is already set, add these numbers to it, separated by commas.)"
        detail "Started with docker run instead? Use: --device /dev/dri:/dev/dri -e GIDLIST=$(gidlist_value)"
    else
        local g x n
        echo "        group_add:"
        IFS=, read -ra n <<<"$GID_NOTES"; for x in "${n[@]}"; do echo "          - \"${x%%=*}\"  # ${x#*=}"; done
        echo "        devices:"
        echo "          - /dev/dri:/dev/dri"
        IFS=, read -ra g <<<"$GIDS"
        echo ""
        detail "Started with docker run instead? Use: --device /dev/dri:/dev/dri$(for x in "${g[@]}"; do printf ' --group-add %s' "$x"; done)"
    fi
}
# GIDLIST for the official Emby image: the container's current list (or the
# image default) plus this host's render and card GIDs.
gidlist_value() {
    python3 -c '
import sys
cur = [g for g in sys.argv[1].split(",") if g]
for g in sys.argv[2].split(","):
    if g and g not in cur: cur.append(g)
print(",".join(cur))' "$C_GIDLIST" "$GIDS"
}
gid_comment() {  # "107 = /dev/dri/renderD128, 44 = /dev/dri/card0"
    local x out=() n
    IFS=, read -ra n <<<"$GID_NOTES"
    for x in "${n[@]}"; do out+=("${x%%=*} = ${x#*=Access to }"); done
    local IFS=$'\x1f'; local j="${out[*]}"; echo "${j//$'\x1f'/, }"
}
# gidlist_has_gpu -> 0 if every GPU GID is given to the container, through
# GIDLIST (what Emby's docs describe) or group_add (which also works with the
# official image in practice), so a setup that already works isn't changed.
gidlist_has_gpu() {
    local g; IFS=, read -ra gs <<<"$GIDS"
    for g in "${gs[@]}"; do [[ ",$C_GIDLIST,$C_GROUPS," == *,$g,* ]] || return 1; done
}
# Where the GPU groups come from, for the message after the check.
gpu_groups_source() {
    local g; IFS=, read -ra gs <<<"$GIDS"
    for g in "${gs[@]}"; do [[ ",$C_GIDLIST," == *,$g,* ]] || { echo "group_add"; return; }; done
    echo "GIDLIST"
}
manual_exit() {
    echo ""
    warn "$1"
    echo ""
    say "To fix it, add this under the $APP service in its compose file, then recreate the container:"
    echo ""
    manual_snippet
    echo ""
    say "Then run this script again to finish the setup."
    exit 1
}

# patch_compose <file> <service> <out>  ->  0 patched, 1 already there, 2 cannot (reason on stderr)
# A careful text edit rather than a YAML round trip, so comments and layout
# survive: it only appends keys or list items inside the service's block.
patch_compose() {
    MODE="$GPU_VENDOR" GID_NOTES="$GID_NOTES" NV_RUNTIME="$NV_RUNTIME" PASSTHROUGH="${PASSTHROUGH:-1}" \
    EMBY_OFFICIAL="$EMBY_OFFICIAL" GIDLIST_VALUE="$(gidlist_value)" \
    GID_COMMENT="$(gid_comment)" python3 - "$@" <<'PY'
import os, re, sys
path, svc, out = sys.argv[1:4]
mode = os.environ["MODE"]
gid_notes = [x.split("=", 1) for x in os.environ["GID_NOTES"].split(",") if x]
lines = open(path).read().split("\n")
def fail(msg): print(msg, file=sys.stderr); sys.exit(2)
ind = lambda l: len(l) - len(l.lstrip(" "))
sig = lambda l: l.strip() != "" and not l.strip().startswith("#")
if any("\t" in l[:ind(l) + 1] for l in lines if sig(l)): fail("the file is indented with tabs")
si = next((i for i, l in enumerate(lines) if re.match(r"services:\s*(#.*)?$", l)), None)
if si is None: fail("no top-level 'services:' key")
svc_i = svc_ind = None
for i in range(si + 1, len(lines)):
    l = lines[i]
    if not sig(l): continue
    if ind(l) == 0: break
    if svc_ind is None: svc_ind = ind(l)
    if ind(l) == svc_ind and re.match(r"\s*[\"']?" + re.escape(svc) + r"[\"']?:\s*(#.*)?$", l):
        svc_i = i; break
if svc_i is None: fail(f"service '{svc}' not found under services:")
end, child = len(lines), None
for i in range(svc_i + 1, len(lines)):
    l = lines[i]
    if not sig(l): continue
    if ind(l) <= svc_ind: end = i; break
    if child is None: child = ind(l)
if child is None: fail(f"service '{svc}' is empty")
while end - 1 > svc_i and not sig(lines[end - 1]): end -= 1
step = child - svc_ind
keys = {}
for i in range(svc_i + 1, end):
    l = lines[i]
    if sig(l) and ind(l) == child:
        m = re.match(r"\s*([A-Za-z_]+)\s*:(.*)$", l)
        if m: keys[m.group(1)] = (i, m.group(2).strip())
def block(key):
    i, rest = keys[key]
    if rest and not rest.startswith("#"): fail(f"'{key}:' is written inline ({rest}); edit it by hand")
    items, last, item_ind = [], i, None
    for j in range(i + 1, end):
        l = lines[j]
        if not sig(l): continue
        s = l.strip()
        if ind(l) < child or (ind(l) == child and not s.startswith("-")): break
        if s.startswith("-"):
            item_ind = ind(l) if item_ind is None else item_ind
            items.append(re.sub(r"\s+#.*$", "", s[1:]).strip().strip("\"'"))
        last = j
    return items, last, (item_ind if item_ind is not None else child + step)
inserts = []   # (after_line_index, [new lines])
tail = []
def ensure_list(key, wanted, present):
    if key in keys:
        items, last, iind = block(key)
        add = [w for w in wanted if not present(items, w)]
        if add: inserts.append((last, [" " * iind + "- " + a for a in add]))
    else:
        tail.extend([" " * child + key + ":"] + [" " * (child + step) + "- " + a for a in wanted])
def env_block():
    """-> (have {NAME: (value, line index)}, last line, item indent, style) of environment:"""
    i, rest = keys["environment"]
    if rest and not rest.startswith("#"): fail("'environment:' is written inline; edit it by hand")
    have, last, item_ind, style = {}, i, None, None
    for j in range(i + 1, end):
        l = lines[j]
        if not sig(l): continue
        st = l.strip()
        if ind(l) < child or (ind(l) == child and not st.startswith("-")): break
        item_ind = ind(l) if item_ind is None else item_ind
        st = re.sub(r"\s+#.*$", "", st)
        if st.startswith("-"):
            style = "list"; kv = st[1:].strip().strip("\"'").split("=", 1)
        else:
            style = "map"; kv = [x.strip().strip("\"'") for x in st.split(":", 1)]
        have[kv[0]] = (kv[1] if len(kv) > 1 else "", j)
        last = j
    return have, last, (item_ind if item_ind is not None else child + step), style
changed = []
def ensure_env(wanted):
    """wanted: {NAME: value}. Works with a list (- NAME=value) or a mapping (NAME: value)."""
    if "environment" not in keys:
        if not any(t.strip() == "environment:" for t in tail): tail.append(" " * child + "environment:")
        tail.extend([" " * (child + step) + f"- {k}={v}" for k, v in wanted.items()])
        return
    have, last, item_ind, style = env_block()
    have = {k: v for k, (v, _) in have.items()}
    add = []
    for k, v in wanted.items():
        if k not in have:
            add.append(f"- {k}={v}" if style != "map" else f"{k}: {v}")
        elif k == "NVIDIA_DRIVER_CAPABILITIES" and have[k] not in ("all",) and "video" not in have[k].split(","):
            fail(f"NVIDIA_DRIVER_CAPABILITIES is set to '{have[k]}', which leaves out video encoding; change it to 'all' by hand")
    if add: inserts.append((last, [" " * item_ind + a for a in add]))
def ensure_joined(name, items, sep, value, comment=""):
    """Variable `name` must contain every item: appended with sep to a value
    already in the compose file, else set to `value` (with an optional comment)."""
    if "environment" in keys:
        have, last, item_ind, style = env_block()
        if name in have:
            cur, j = have[name]
            missing = [x for x in items if x not in cur.split(sep)]
            if not missing: return
            l = lines[j]
            old_comment = re.search(r"\s+#.*$", l)
            new = sep.join([c for c in cur.split(sep) if c] + missing)
            tail_c = old_comment.group(0) if old_comment else (f"  # {comment}" if comment else "")
            lines[j] = " " * ind(l) + (f"- {name}={new}" if style == "list" else f"{name}: {new}") + tail_c
            changed.append(j)
            return
        line = (f"- {name}={value}" if style != "map" else f"{name}: {value}") + (f"  # {comment}" if comment else "")
        inserts.append((last, [" " * item_ind + line]))
        return
    if not any(t.strip() == "environment:" for t in tail): tail.append(" " * child + "environment:")
    tail.append(" " * (child + step) + f"- {name}={value}" + (f"  # {comment}" if comment else ""))
if os.environ["PASSTHROUGH"] != "1":
    pass
elif mode == "nvidia" and os.environ["NV_RUNTIME"] == "1" and "deploy" not in keys:
    if "runtime" in keys:
        if keys["runtime"][1].split("#")[0].strip().strip("\"'") != "nvidia":
            fail(f"the service already sets 'runtime: {keys['runtime'][1]}'; change it to nvidia by hand")
    else:
        tail.append(" " * child + "runtime: nvidia")
    ensure_env({"NVIDIA_VISIBLE_DEVICES": "all", "NVIDIA_DRIVER_CAPABILITIES": "all"})
elif mode == "nvidia":
    if "deploy" in keys:
        i, _ = keys["deploy"]
        text = "\n".join(lines[i:end])
        if "nvidia" in text or "gpu" in text: sys.exit(1)
        fail("the service already has a 'deploy:' section; add the GPU reservation to it by hand")
    if "runtime" in keys: fail("the service uses 'runtime:'; add NVIDIA_DRIVER_CAPABILITIES=all and NVIDIA_VISIBLE_DEVICES=all by hand")
    s = lambda n: " " * (child + step * n)
    tail.extend([s(0) + "deploy:", s(1) + "resources:", s(2) + "reservations:", s(3) + "devices:",
                 s(4) + "- driver: nvidia", s(4) + "  count: all", s(4) + "  capabilities: [gpu, compute, utility, video]"])
elif os.environ["EMBY_OFFICIAL"] == "1":
    # The official Emby image takes its extra groups from GIDLIST.
    ensure_joined("GIDLIST", [g for g, _ in gid_notes], ",", os.environ["GIDLIST_VALUE"], "GPU access: " + os.environ["GID_COMMENT"])
    ensure_list("devices", ["/dev/dri:/dev/dri"], lambda items, w: any(re.match(r"/dev/dri(/|:|$)", x) for x in items))
else:
    ensure_list("group_add", [f'"{g}"  # {note}' for g, note in gid_notes], lambda items, w: w.split("#")[0].strip().strip('"') in items)
    ensure_list("devices", ["/dev/dri:/dev/dri"], lambda items, w: any(re.match(r"/dev/dri(/|:|$)", x) for x in items))
if not inserts and not tail and not changed: sys.exit(1)
# Inserting at the same spot puts the later insert first, so the new keys
# (tail) go in before any items appended to an existing last key.
order = [(end - 1, 0, tail)] if tail else []
order += [(a, 1, n) for a, n in inserts]
for after, _, new in sorted(order, key=lambda x: (-x[0], x[1])):
    lines[after + 1:after + 1] = new
open(out, "w").write("\n".join(lines))
PY
}

step 4 "Giving $APP access to the GPU"
if [ "$GPU_VENDOR" = nvidia ]; then HAS_GPU=$C_NVIDIA; else HAS_GPU=$C_DRI; fi
# Official Emby image: the device alone isn't enough, Emby also needs the
# groups (in GIDLIST or group_add).
[ "$EMBY_OFFICIAL" = 1 ] && [ "$GPU_VENDOR" != nvidia ] && [ "$HAS_GPU" = 1 ] && ! gidlist_has_gpu && HAS_GPU=0
GPU_CHANGED=0
if [ "$HAS_GPU" = 1 ]; then ok "The container already has access to the GPU."; else say "The $APP container can't use the GPU yet."; fi

# Can the compose file be updated? (sets TARGET, or WHY when it cannot)
TARGET=""; WHY=""
if [[ "$C_PROJECT" == ix-* ]]; then WHY="ix"
elif [ -z "$C_PROJECT" ]; then WHY="'$CONTAINER' wasn't started with Docker Compose, so there's no compose file to update automatically."
elif [ "${#COMPOSE[@]}" -eq 0 ]; then WHY="Docker Compose isn't installed on this host, so the container can't be recreated automatically."
else
    IFS=, read -ra COMPOSE_FILES <<<"$C_FILES"
    for f in "${COMPOSE_FILES[@]}"; do
        [ -f "$f" ] || continue
        grep -qE "^[[:space:]]+[\"']?${C_SERVICE}[\"']?:[[:space:]]*(#.*)?$" "$f" && { TARGET="$f"; break; }
    done
    [ -n "$TARGET" ] || WHY="The compose file for '$CONTAINER' (${C_FILES:-not recorded}) isn't on this host. Portainer keeps its stacks inside Portainer: edit the stack there."
fi
if [ "$HAS_GPU" = 0 ] && [ -n "$WHY" ]; then
    if [ "$WHY" = ix ]; then
        echo ""
        warn "'$CONTAINER' is a TrueNAS catalog app, and TrueNAS manages its settings."
        say "In the TrueNAS UI go to Apps > $APP > Edit > GPU Configuration, select your GPU, save, then run this script again."
        exit 1
    fi
    manual_exit "$WHY"
fi

# compose_args <file to use in place of TARGET>
compose_args() {
    local f envf
    COMPOSE_ARGS=(-p "$C_PROJECT")
    [ -n "$C_WORKDIR" ] && COMPOSE_ARGS+=(--project-directory "$C_WORKDIR")
    for f in "${COMPOSE_FILES[@]}"; do
        if [ "$f" = "$TARGET" ]; then COMPOSE_ARGS+=(-f "$1"); else COMPOSE_ARGS+=(-f "$f"); fi
    done
    if [ -n "$C_ENVFILES" ]; then IFS=, read -ra envf <<<"$C_ENVFILES"; for f in "${envf[@]}"; do [ -f "$f" ] && COMPOSE_ARGS+=(--env-file "$f"); done; fi
}
if [ "$HAS_GPU" = 0 ]; then
    # Next to the real file, not in /tmp: Docker installed as a snap (Ubuntu)
    # can't read the host's /tmp. Removed on exit.
    PATCHED="$(dirname "$TARGET")/.$(basename "$TARGET").hw-transcoding.tmp"
    reason=$(patch_compose "$TARGET" "$C_SERVICE" "$PATCHED" 2>&1); rc=$?
    case $rc in
        0) ;;
        1) rm -f "$PATCHED"; PATCHED="" ;;   # already in the file: the container just was not recreated since
        *) rm -f "$PATCHED"; PATCHED=""
           manual_exit "The compose file couldn't be updated automatically ($reason)." ;;
    esac
    if [ -n "$PATCHED" ]; then
        ADDED=$(diff "$TARGET" "$PATCHED" | sed -n 's/^> //p')
        if [ "$(printf '%s\n' "$ADDED" | wc -l)" -eq 1 ]; then NOUN="This line"; else NOUN="These lines"; fi
        say "$NOUN will be added to ${B}$TARGET${N}:"
        echo ""
        printf '%s\n' "$ADDED" | sed "s/^/    ${G}+ /; s/\$/${N}/"
        compose_args "$PATCHED"
        "${COMPOSE[@]}" "${COMPOSE_ARGS[@]}" config -q 2>"$WORK_DIR/config.err" \
            || manual_exit "The updated compose file didn't pass Docker Compose's check: $(head -3 "$WORK_DIR/config.err" | tr '\n' ' ')"
        QUESTION="Add ${NOUN,,} and recreate the $APP container? $APP restarts, and anything playing will stop. A backup of the compose file is kept."
    else
        say "$TARGET already has these settings; the container just hasn't been recreated since."
        QUESTION="Recreate the $APP container now? $APP restarts, and anything playing will stop."
    fi
    confirm "$QUESTION" || manual_exit "Okay, nothing was changed."
    if [ -n "$PATCHED" ]; then
        BACKUP="$TARGET.bak-$(date +%Y%m%d-%H%M%S)"
        cp -p "$TARGET" "$BACKUP"
        cat "$PATCHED" > "$TARGET"   # cat > keeps the file's owner and mode
        ok "Compose file updated."
        detail "Backup: $BACKUP"
    fi
    compose_args "$TARGET"
    say "Recreating the container..."
    "${COMPOSE[@]}" "${COMPOSE_ARGS[@]}" up -d --no-deps "$C_SERVICE" >"$WORK_DIR/up.log" 2>&1 \
        || { [ -n "${BACKUP:-}" ] && cat "$BACKUP" > "$TARGET"; cat "$WORK_DIR/up.log" >&2; die "Docker Compose couldn't recreate the container. ${BACKUP:+The compose file was put back as it was. }Start $APP again with: ${COMPOSE[*]} -p $C_PROJECT up -d $C_SERVICE"; }
    # The container may have a new name if compose names it; find it by its labels.
    newname=$(docker ps --filter "label=com.docker.compose.project=$C_PROJECT" --filter "label=com.docker.compose.service=$C_SERVICE" --format '{{.Names}}' | head -1)
    [ -n "$newname" ] && CONTAINER="$newname"
    inspect_container
    ok "Container recreated with access to the GPU."
    GPU_CHANGED=1
fi
[ "$C_STATE" = running ] || { docker start "$CONTAINER" >/dev/null && inspect_container; }
[ "$C_STATE" = running ] || die "'$CONTAINER' isn't running ($C_STATE). Start it, then run this script again."

# Emby checks the GPU itself at startup; there may be no shell in its image
# to test with, so the container's configuration is checked instead.
if [ "$GPU_VENDOR" = nvidia ]; then gpu_ok=$C_NVIDIA; else gpu_ok=$C_DRI; fi
[ "$EMBY_OFFICIAL" = 1 ] && [ "$GPU_VENDOR" != nvidia ] && ! gidlist_has_gpu && gpu_ok=0
if [ "$gpu_ok" = 1 ]; then
    ok "The container is set up with the GPU$([ "$EMBY_OFFICIAL" = 1 ] && [ "$GPU_VENDOR" != nvidia ] && echo " and the right groups in $(gpu_groups_source)"). Emby detects it when it starts."
else
    manual_exit "The container still doesn't have the GPU set up after recreating it."
fi

# ── 5. Transcoding settings ─────────────────────────────────────────────────
# Where Emby keeps its transcoding page depends on its version:
#   Emby 4.10 and later: in its database, <programdata>/data/library.db, table
#     NamedValues, as one JSON entry per settings section; the encoding
#     section is the one whose NamedValueTypes name is config_encoding. The
#     old encoding.xml is left behind after the one-time migration and is no
#     longer read, so it can say anything.
#   Older Emby: <programdata>/config/encoding.xml.
# <programdata> is /config in both Emby images, found on the host through the
# container's volumes, so nothing runs inside the container. Settings are read
# read-only while Emby runs (so "Now" is what Emby really has) and written
# only while Emby is stopped, changing just the hardware fields.
step 5 "Updating $APP's transcoding settings"
# host_path <path inside the container> -> the same path on the host
host_path() {
    python3 -c '
import json, sys
d = sys.argv[1].rstrip("/")
best = None
for m in json.loads(sys.argv[2]):
    dst = m["dst"].rstrip("/")
    if m["src"] and (d == dst or d.startswith(dst + "/")) and (best is None or len(dst) > len(best["dst"].rstrip("/"))):
        best = m
if best:
    print(best["src"].rstrip("/") + d[len(best["dst"].rstrip("/")):])' "$1" "$C_MOUNTS"
}
settings_by_hand() {
    echo ""
    warn "$1"
    echo ""
    say "You can set these by hand in Emby's server settings, under Transcoding:"
    printf '    %-44s %s\n' "Enable hardware acceleration when available" "Yes"
    printf '    %-44s %s\n' "Enable hardware encoding" "on"
    printf '    %-44s %s\n' "HDR tone mapping (Tone Mapping tab)" "hardware"
    exit 1
}
CFG_HOST=""
for d in /config/config /config; do
    h=$(host_path "$d")
    [ -n "$h" ] && [ -f "$h/system.xml" ] && { CFG_HOST="$h"; break; }
done
[ -n "$CFG_HOST" ] || settings_by_hand "Couldn't find $APP's config folder on a volume this script can reach."
ENC_FILE="$CFG_HOST/encoding.xml"
DB_FILE="$(dirname "$CFG_HOST")/data/library.db"

# The settings tool. All the Emby knowledge is here:
#   HardwareAccelerationMode: 0 = No, 1 = Yes (Emby uses the codecs its own
#     detection found), 2 = Advanced (a hand-picked codec list, kept as is).
#   EnableHardwareEncoding: hardware encoding.
#   EnableHardwareToneMapping: tone mapping on the GPU when supported.
#   EnableSoftwareToneMapping (CPU) is left as the user set it.
# Names and values from Emby's EncodingOptions and its dashboard's
# transcoding page; the database layout from Emby 4.10's own SQL.
#
#   emby_settings store <db> <xml>           -> "db" or "xml": where this Emby keeps them
#   emby_settings plan  <store> <path> <out> -> "label<TAB>now<TAB>after" rows, the new
#                                               value in <out>; exit 1: nothing to change;
#                                               exit 3: Emby's newer settings model
#   emby_settings write <store> <path> <new> -> saves <new> (Emby must be stopped)
#   emby_settings mode  <store> <path>       -> HardwareAccelerationMode as saved now
emby_settings() {
    python3 - "$@" <<'PY'
import json, os, sqlite3, sys, xml.etree.ElementTree as ET
action, args = sys.argv[1], sys.argv[2:]
KEY = "config_encoding"
Q = """select v.Value from NamedValues v join NamedValueTypes t on t.NamedValueTypeId = v.NamedValueTypeId
       where t.Name = ? limit 1"""
def ro(db):
    return sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=30)
def fail(msg):
    print(msg, file=sys.stderr); sys.exit(2)

if action == "store":
    db, xml = args
    if os.path.exists(db):
        try:
            if ro(db).execute(Q, (KEY,)).fetchone(): print("db"); sys.exit(0)
        except sqlite3.Error:
            pass    # no NamedValues table: an Emby from before 4.10
    print("xml"); sys.exit(0)

# One small interface over both stores: get(name) -> str|None, put(name, value)
class JsonSettings:
    def __init__(self, text):
        try: self.d = json.loads(text)
        except ValueError as ex: fail(f"the {KEY} entry in Emby's database isn't valid JSON ({ex})")
        if not isinstance(self.d, dict): fail(f"the {KEY} entry in Emby's database isn't a JSON object")
    def key(self, name):   # keep whatever capitalisation Emby used
        return next((k for k in self.d if k.lower() == name.lower()), name)
    def get(self, name):
        v = self.d.get(self.key(name))
        return None if v is None else str(v).lower() if isinstance(v, bool) else str(v)
    def put(self, name, value):
        self.d[self.key(name)] = int(value) if name == "HardwareAccelerationMode" else value
    def dump(self):
        return json.dumps(self.d, separators=(",", ":"), ensure_ascii=False)

class XmlSettings:
    def __init__(self, path):
        self.existed = os.path.exists(path) and os.path.getsize(path) > 0
        if self.existed:
            try: self.root = ET.parse(path).getroot()
            except ET.ParseError as ex: fail(f"{path} is not valid XML ({ex})")
            if self.root.tag != "EncodingOptions": fail(f"{path} has root <{self.root.tag}>, not <EncodingOptions>")
        else:
            self.root = ET.Element("EncodingOptions")
    def get(self, name):
        return self.root.findtext(name)
    def put(self, name, value):
        el = self.root.find(name)
        if el is None: el = ET.SubElement(self.root, name)
        el.text = ("true" if value else "false") if isinstance(value, bool) else str(value)
    def dump(self):
        ET.indent(self.root, space="  ")
        return '<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(self.root, encoding="unicode")

def load(store, path):
    if store == "db":
        row = ro(path).execute(Q, (KEY,)).fetchone()
        if not row: fail(f"Emby's database has no {KEY} entry")
        return JsonSettings(row[0])
    return XmlSettings(path)

if action == "mode":
    print(load(*args).get("HardwareAccelerationMode") or ""); sys.exit(0)

if action == "plan":
    store, path, out = args
    st = load(store, path)
    # Emby's transcoding update (Basic / Advanced / Expert modes, settings per
    # GPU, saved as differences from the defaults) drops this switch. Saved
    # settings without it are that newer model: don't guess, change nothing.
    # (An older Emby with no encoding.xml yet has nothing saved at all.)
    if st.get("HardwareAccelerationMode") is None and getattr(st, "existed", True):
        print("newer settings format without HardwareAccelerationMode", file=sys.stderr); sys.exit(3)
    on = lambda n: (st.get(n) or "").lower() == "true"
    MODES = {"0": "No", "1": "Yes, every codec Emby detects", "2": "Advanced, your own codec list"}
    def rows():
        mode = st.get("HardwareAccelerationMode") or "0"
        hw_tm, sw_tm = on("EnableHardwareToneMapping"), on("EnableSoftwareToneMapping")
        tm = "GPU, with CPU fallback" if hw_tm and sw_tm else "On the GPU" if hw_tm else "CPU only" if sw_tm else "Off"
        return [("Hardware acceleration", MODES.get(mode, mode)),
                ("Hardware encoding", "On" if on("EnableHardwareEncoding") else "Off"),
                ("HDR tone mapping", tm)]
    now, changed = rows(), False
    def want(name, value):
        global changed
        text = ("true" if value else "false") if isinstance(value, bool) else str(value)
        if st.get(name) != text: st.put(name, value); changed = True
    if (st.get("HardwareAccelerationMode") or "0") != "2": want("HardwareAccelerationMode", 1)
    want("EnableHardwareEncoding", True)
    want("EnableHardwareToneMapping", True)
    for (label, before), (_, after) in zip(now, rows()):
        print(f"{label}\t{before}\t{after}")
    if not changed: sys.exit(1)
    open(out, "w", encoding="utf-8").write(st.dump())
    sys.exit(0)

if action == "write":
    store, path, new = args
    value = open(new, encoding="utf-8").read()
    if store == "db":
        con = sqlite3.connect(path, timeout=30)
        with con:
            tid = con.execute("select NamedValueTypeId from NamedValueTypes where Name = ? limit 1", (KEY,)).fetchone()
            if not tid: fail(f"Emby's database has no {KEY} entry")
            con.execute("replace into NamedValues (NamedValueTypeId, Value) values (?, ?)", (tid[0], value))
        con.close()
    else:
        open(path, "w", encoding="utf-8").write(value)
    sys.exit(0)
fail(f"unknown action {action}")
PY
}

STORE=$(emby_settings store "$DB_FILE" "$ENC_FILE")
if [ "$STORE" = db ]; then
    SETTINGS="$DB_FILE"
    detail "Settings: Emby's database, $DB_FILE (the config_encoding entry)"
else
    SETTINGS="$ENC_FILE"
    detail "Settings file: $ENC_FILE"
fi

# Older Emby only: can Emby save encoding.xml? If it can't (e.g. it belongs to
# root), the dashboard shows a change but Emby can't write it to disk.
# (Emby 4.10+ saves to its database, so a stale encoding.xml doesn't matter.)
# emby_can_write -> 0 if Emby's user can write the file; prints the owner.
emby_can_write() {
    python3 -c '
import os, stat, sys
path, uid, gid, extra = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
groups = {gid} | {int(g) for g in extra.split(",") if g.isdigit()}
st = os.stat(path)
print(f"{st.st_uid}:{st.st_gid} {stat.filemode(st.st_mode)}")
ok = (uid == 0 or (st.st_uid == uid and st.st_mode & 0o200)
      or (st.st_gid in groups and st.st_mode & 0o020) or st.st_mode & 0o002)
sys.exit(0 if ok else 1)' "$1" "$C_RUN_UID" "$C_RUN_GID" "$C_GIDLIST,$C_GROUPS"
}
if [ "$STORE" = xml ] && [ -f "$ENC_FILE" ] && ! owner=$(emby_can_write "$ENC_FILE"); then
    echo ""
    warn "Emby can't save its transcoding settings: encoding.xml belongs to ${owner% *} (permissions ${owner#* }), but Emby runs as user $C_RUN_UID. Changes you make on Emby's Transcoding page show up but aren't saved, and are lost when Emby restarts. That also means the 'Now' column below may not match what the dashboard shows."
    SYS_OWNER=$(stat -c '%u:%g' "$CFG_HOST/system.xml")
    if confirm "Give encoding.xml the same owner as Emby's system.xml ($SYS_OWNER) so Emby can save it again?"; then
        chown --reference="$CFG_HOST/system.xml" "$ENC_FILE" && chmod u+rw "$ENC_FILE" \
            && ok "encoding.xml now belongs to $SYS_OWNER, like system.xml." \
            || todo "Couldn't change the owner of $ENC_FILE. Run: chown $SYS_OWNER $ENC_FILE"
        GPU_CHANGED=1
        note "If you changed transcoding settings in Emby's dashboard recently, set them again after this script finishes: they were never saved."
    else
        OWNER_TODO="Emby can't save $ENC_FILE until its owner is fixed: chown $SYS_OWNER $ENC_FILE"
        todo "$OWNER_TODO"
    fi
fi

NEW_VALUE="$WORK_DIR/encoding.new"
plan=$(emby_settings plan "$STORE" "$SETTINGS" "$NEW_VALUE" 2>"$WORK_DIR/enc.err"); rc=$?
CHANGED=0; NEW_MODEL=0
if [ "$rc" = 3 ]; then
    # Emby's newer transcoding settings: the script leaves them to Emby.
    NEW_MODEL=1
    echo ""
    note "This Emby has the new transcoding settings from Emby's transcoding update (GPU-based Basic, Advanced and Expert modes). They no longer have the hardware acceleration switch this script sets, so the script leaves them alone instead of guessing."
    say "Check them in Emby's server settings under Transcoding: hardware acceleration should be on. In Basic mode, Auto picks your GPU by itself."
fi
[ "$rc" -le 1 ] || [ "$rc" = 3 ] || settings_by_hand "$APP's settings couldn't be read: $(cat "$WORK_DIR/enc.err")"
# Everything from here to the detection report only applies to the older settings.
if [ "$NEW_MODEL" = 0 ]; then
echo ""
printf '    %s%-23s %-28s %s%s\n' "$D" "" "Now" "After" "$N"
while IFS=$'\t' read -r label before after; do
    if [ "$before" = "$after" ]; then
        printf '    %-23s %s%s%s\n' "$label" "$D" "$after (no change)" "$N"
    else
        printf '    %-23s %-28s %s→ %s%s\n' "$label" "$before" "$B$G" "$after" "$N"
    fi
done <<<"$plan"
if [ "$rc" = 1 ]; then
    echo ""
    ok "$APP is already set up this way, so nothing needs changing."
else
    confirm "Apply these settings? $APP will be stopped for a few seconds while they're saved, and anything playing will stop. A backup of the old settings is kept." \
        || { echo ""; say "Okay, nothing was changed."; exit 0; }
    echo ""
    since=$(date +%s)
    say "Stopping $APP..."
    docker stop -t 60 "$CONTAINER" >/dev/null || die "Couldn't stop '$CONTAINER'. Nothing was changed."
    BACKUP=""
    if [ "$STORE" = db ]; then
        # SQLite's own backup copies the database consistently, including
        # anything still in its write-ahead log.
        BACKUP="$DB_FILE.bak-$(date +%Y%m%d-%H%M%S)"
        python3 -c 'import sqlite3, sys; s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()' "$DB_FILE" "$BACKUP" \
            || { docker start "$CONTAINER" >/dev/null; die "Couldn't back up Emby's database, so nothing was changed and Emby was started again."; }
        chown --reference="$DB_FILE" "$BACKUP"; chmod --reference="$DB_FILE" "$BACKUP"
        emby_settings write db "$DB_FILE" "$NEW_VALUE" 2>"$WORK_DIR/write.err" \
            || { docker start "$CONTAINER" >/dev/null; die "Couldn't save the settings in Emby's database ($(cat "$WORK_DIR/write.err")). Nothing was changed and Emby was started again."; }
        # SQLite may have created its side files as root; Emby must own them.
        for f in "$DB_FILE" "$DB_FILE-wal" "$DB_FILE-shm" "$DB_FILE-journal"; do
            [ -e "$f" ] && chown --reference="$(dirname "$DB_FILE")" "$f" 2>/dev/null
        done
        chown --reference="$BACKUP" "$DB_FILE"
    else
        if [ -f "$ENC_FILE" ]; then
            BACKUP="$ENC_FILE.bak-$(date +%Y%m%d-%H%M%S)"
            cp -p "$ENC_FILE" "$BACKUP"
            cat "$NEW_VALUE" > "$ENC_FILE"          # cat > keeps the file's mode
        else
            cp "$NEW_VALUE" "$ENC_FILE"
            chmod --reference="$CFG_HOST/system.xml" "$ENC_FILE"
        fi
        # Emby writes system.xml itself, so its owner is the user Emby saves as.
        # Giving encoding.xml the same owner keeps Emby able to save it.
        if chown --reference="$CFG_HOST/system.xml" "$ENC_FILE" && chmod u+rw "$ENC_FILE"; then
            if [ -n "${OWNER_TODO:-}" ]; then
                for i in "${!TODO_LIST[@]}"; do [ "${TODO_LIST[$i]}" = "$OWNER_TODO" ] && unset 'TODO_LIST[i]'; done
                ok "encoding.xml now has the same owner as system.xml, so Emby can save it again."
            fi
        else
            todo "Couldn't give $ENC_FILE the same owner as system.xml. Run: chown --reference=$CFG_HOST/system.xml $ENC_FILE"
        fi
    fi
    ok "Settings saved."
    [ -n "$BACKUP" ] && detail "Backup of the old settings: $BACKUP"
    say "Starting $APP..."
    if ! docker start "$CONTAINER" >/dev/null; then
        if [ "$STORE" = db ]; then
            python3 -c 'import sqlite3, sys; s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()' "$BACKUP" "$DB_FILE"
            chown --reference="$BACKUP" "$DB_FILE"
        else
            [ -n "$BACKUP" ] && cat "$BACKUP" > "$ENC_FILE"
        fi
        docker start "$CONTAINER" >/dev/null
        die "$APP didn't start with the new settings, so the old settings were put back and it was started again."
    fi
    CHANGED=1
    # Emby logs $APP_READY once it has loaded its settings; read them back
    # from where they were saved.
    wait_for "$APP to finish starting" 240 bash -c "docker logs --since $since $(printf '%q' "$CONTAINER") 2>&1 | grep -q '$APP_READY'" \
        || todo "$APP hasn't finished starting after 4 minutes. Check its log with: docker logs $CONTAINER"
    mode_now=$(emby_settings mode "$STORE" "$SETTINGS" 2>/dev/null)
    if [ "$mode_now" = 1 ] || [ "$mode_now" = 2 ]; then
        ok "Emby is back up with hardware acceleration switched on."
    else
        todo "After restarting, Emby's hardware acceleration reads '${mode_now:-unknown}'. Set 'Enable hardware acceleration when available' to Yes in Emby's server settings under Transcoding."
    fi
fi
fi   # NEW_MODEL = 0

# ── What Emby's own hardware detection found ───────────────────────────────
# At every start Emby runs its detection (ffdetect) and writes the result to
# <programdata>/logs/hardware_detection-<number>.txt as one JSON document:
#   VideoDecoders / VideoEncoders: every codec, with IsHardwareCodec, its
#     framework (SecondaryFramework: QuickSync, VaApi, NvEncDec, ...) and
#     CodecDeviceInfo.Capabilities.SupportsNativeToneMapping (tone mapping
#     in the GPU driver);
#   FFmpegOpenCl.Lines: Emby's OpenCL test ("QSV to OpenCL mapping not
#     usable" means QuickSync can't use OpenCL tone mapping);
#   EncodingOptions: the settings Emby started with.
# The check reads the newest log (written after this run's restart if Emby
# was restarted) and reports what it says; nothing runs inside the container.
LOG_DIR="$(dirname "$CFG_HOST")/logs"
newest_detection_log() { ls -t "$LOG_DIR"/hardware_detection-*.txt 2>/dev/null | head -1; }
if [ "$CHANGED" = 1 ] || [ "$GPU_CHANGED" = 1 ]; then
    # Emby writes it during startup; give it a moment if it isn't there yet.
    for _ in $(seq 1 24); do
        f=$(newest_detection_log)
        [ -n "$f" ] && [ "$(stat -c %Y "$f")" -ge "$RUN_START" ] && break
        sleep 5
    done
fi
DETECTION_LOG=$(newest_detection_log)
TM_SUMMARY="Tone mapped on the GPU when it supports it"
echo ""
echo "  ${B}What Emby's hardware detection found${N}"
if [ -z "$DETECTION_LOG" ]; then
    note "Emby hasn't written a hardware detection log yet ($LOG_DIR/hardware_detection-*.txt), so tone mapping couldn't be checked. Run the script again after Emby has started once."
else
    detail "From $DETECTION_LOG ($(date -r "$DETECTION_LOG" '+%Y-%m-%d %H:%M'))"
    report=$(python3 - "$DETECTION_LOG" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError) as ex:
    print(f"error\tthe log couldn't be read as JSON ({ex})"); sys.exit(0)
NAMES = {"QuickSync": "Intel QuickSync", "VaApi": "VAAPI", "NvEncDec": "NVIDIA", "Amf": "AMD AMF", "D3d11va": "D3D11VA", "DxVa": "DXVA"}
count, native = {}, set()
for section in ("VideoDecoders", "VideoEncoders"):
    for c in (d.get(section) or {}).values():
        if not isinstance(c, dict) or not c.get("IsHardwareCodec"): continue
        fw = NAMES.get(c.get("SecondaryFramework"), c.get("SecondaryFramework") or "other")
        count[fw] = count.get(fw, 0) + 1
        if ((c.get("CodecDeviceInfo") or {}).get("Capabilities") or {}).get("SupportsNativeToneMapping"):
            native.add(fw)
# The format this reads: VideoDecoders/VideoEncoders with per-codec
# capabilities and an FFmpegOpenCl test. Emby's transcoding update rewrote the
# log; anything else is reported as a newer format rather than misread.
def has_caps(c):
    return isinstance(c, dict) and "SupportsNativeToneMapping" in (((c.get("CodecDeviceInfo") or {}).get("Capabilities")) or {})
known = isinstance(d.get("VideoDecoders"), dict) and (
    "FFmpegOpenCl" in d or any(has_caps(c) for sec in ("VideoDecoders", "VideoEncoders") for c in (d.get(sec) or {}).values()))
if not known:
    print("newformat\t" + str(d.get("ApplicationVersion", ""))); sys.exit(0)
lines = (d.get("FFmpegOpenCl") or {}).get("Lines") or []
platform = next((l.split("Platform Name:", 1)[1].split(",")[0].strip() for l in lines if "Platform Name:" in l), "")
qsv_ocl_broken = any("QSV to OpenCL mapping not usable" in l for l in lines)
opts = d.get("EncodingOptions") or {}
print("codecs\t" + ", ".join(f"{k} ({v})" for k, v in sorted(count.items())))
print("native\t" + ", ".join(sorted(native)))
print("opencl\t" + platform)
print("qsv_ocl_broken\t" + ("1" if qsv_ocl_broken else ""))
print("qsv_present\t" + ("1" if "Intel QuickSync" in count else ""))
print("mode\t" + str(opts.get("HardwareAccelerationMode", "")))
print("hwtm\t" + str(opts.get("EnableHardwareToneMapping", "")).lower())
PY
)
    field() { printf '%s\n' "$report" | awk -F'\t' -v k="$1" '$1 == k { print $2 }'; }
    if [ -n "$(field error)" ]; then
        note "Couldn't read Emby's hardware detection log: $(field error)."
    elif printf '%s\n' "$report" | grep -q '^newformat'; then
        TM_SUMMARY="Set up by Emby (see its Transcoding page)"
        v=$(field newformat)
        note "This detection log${v:+ (Emby $v)} is in the newer format from Emby's transcoding update, which this script doesn't read yet, so it can't report codecs or tone mapping here. Emby's Transcoding page shows the GPUs it found and their tone-mapping filters."
    else
        codecs=$(field codecs); native=$(field native); opencl=$(field opencl)
        if [ -n "$codecs" ]; then ok "Hardware codecs found: $codecs"
        else warn "Emby found no hardware codecs, so it will transcode on the CPU. Check that the container has the GPU (step 4) and Emby's log for errors."; fi
        if [ -n "$native" ]; then ok "HDR tone mapping in the GPU driver: $native"; fi
        if [ -n "$opencl" ]; then
            if [ "$(field qsv_ocl_broken)" = 1 ]; then
                note "OpenCL runtime found ($opencl), but Emby's test says QuickSync can't hand video to it (\"QSV to OpenCL mapping not usable\"), so QuickSync streams can't use OpenCL tone mapping.${native:+ $native can still tone map in the GPU driver.}"
            else
                ok "OpenCL tone mapping available ($opencl)."
            fi
        fi
        if [ -n "$native" ] || { [ -n "$opencl" ] && [ "$(field qsv_ocl_broken)" != 1 ]; }; then
            if [ -n "$native" ]; then TM_SUMMARY="On the GPU, through $native"; else TM_SUMMARY="On the GPU, through OpenCL"; fi
        elif [ -n "$codecs" ]; then
            TM_SUMMARY="Not available on this GPU"
            warn "Emby found no way to tone map HDR on this GPU, so HDR videos will look washed out when transcoded for SDR screens. Emby's 'Enable Software Tone Mapping' (Tone Mapping tab) does it on the CPU instead, but needs a powerful CPU."
        fi
        # Emby records the settings it started with: confirm they're the saved ones.
        mode_log=$(field mode); hwtm_log=$(field hwtm)
        if [ "$mode_log" = 1 ] || [ "$mode_log" = 2 ]; then
            if [ "$hwtm_log" = true ]; then ok "Emby started with these settings: hardware acceleration on, hardware tone mapping on."
            else warn "Emby started with hardware tone mapping off. Turn on 'Enable Hardware Accelerated Tone Mapping' on Emby's Tone Mapping tab."; fi
        elif [ -n "$mode_log" ]; then
            warn "This detection log shows Emby running with hardware acceleration off (mode $mode_log). If Emby was restarted by this script, check its settings under Transcoding."
        fi
    fi
fi

# ── Summary ─────────────────────────────────────────────────────────────────
line="════════════════════════════════════════════════════════════════════"
echo ""
echo "  ${G}${line}${N}"
if [ "$CHANGED" = 1 ] || [ "$GPU_CHANGED" = 1 ]; then
    echo "   ${B}All done! $APP now uses your GPU for transcoding.${N}"
else
    echo "   ${B}All good! $APP was already set up to use your GPU.${N}"
fi
echo "  ${G}${line}${N}"
printf '    %-9s %s\n' "GPU" "$GPU_PRETTY"
printf '    %-9s %s\n' "Method" "$(accel_name "$GPU_ACCEL")"
printf '    %-9s %s\n' "HDR" "$TM_SUMMARY"
echo ""
warn "Emby only uses the GPU with an Emby Premiere subscription. Without one, it keeps transcoding on the CPU."

if [ "${#TODO_LIST[@]}" -gt 0 ]; then
    echo ""
    echo "  ${B}${Y}Still to do by hand:${N}"
    for item in "${TODO_LIST[@]}"; do _wrap "    • " "$item"; done
fi
echo ""
echo "  ${B}Check that it works:${N}"
say "1. Play a video in $APP and choose a lower quality (for example 720p) in the player."
say "2. Open Emby's dashboard while it plays: the stream's transcoding details should show a hardware codec."
detail "Your settings are in Emby's server settings under Transcoding (reload the page if it was already open)."
echo ""
