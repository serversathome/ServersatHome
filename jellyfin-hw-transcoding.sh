#!/usr/bin/env bash
# ============================================================================
# Jellyfin hardware transcoding, set up automatically, for a Jellyfin that is
# already running, in Docker or installed directly on the machine (the
# jellyfin package, run as a systemd service). It is also the GPU step of
# arr-complete.sh.
#
# What it does, in order:
#   1. Finds Jellyfin: a container (any image whose name is "jellyfin":
#      linuxserver, the official jellyfin/jellyfin, hotio, ...) or the
#      jellyfin service. With several, it asks which.
#   2. Detects every GPU (NVIDIA, Intel or AMD, dedicated or integrated).
#      Jellyfin transcodes on one: with several, it asks which (or --gpu),
#      recommending the one Jellyfin already uses, else NVIDIA, then a
#      dedicated Intel GPU (Arc), then Intel's graphics in the CPU, then AMD.
#      With several NVIDIA cards, only the chosen one is given to Jellyfin.
#   3. Measures what that GPU can really decode and encode, with Jellyfin's
#      own ffmpeg, in a throwaway container from your Jellyfin image
#      (docker run --rm: nothing stays behind).
#   4. Checks that the Jellyfin container can see the GPU. If it cannot and it
#      was started with Docker Compose (Dockge, plain compose), it offers to
#      add the passthrough to the compose file (a backup is kept) and
#      recreates the container. Otherwise it prints exactly what to add.
#      What it adds is read from this host, never assumed:
#        Intel / AMD: group_add with the GIDs that own this host's render
#                     and card nodes (each commented with its device), and
#                     devices: /dev/dri.
#        NVIDIA:      runtime: nvidia plus NVIDIA_VISIBLE_DEVICES and
#                     NVIDIA_DRIVER_CAPABILITIES=all in environment: when
#                     Docker has the nvidia runtime (TrueNAS does once the
#                     NVIDIA driver is on); a deploy: GPU reservation if not.
#   5. Sets Dashboard > Playback > Transcoding to exactly what the GPU can
#      do (acceleration type, device, decode codecs, 10-bit, HEVC/AV1 encode,
#      Intel low-power encoders, HDR tone mapping) by editing Jellyfin's
#      encoding.xml while Jellyfin is briefly stopped. No Jellyfin
#      login or API key needed; every other setting in the file is kept and
#      a backup is left next to it.
#
# Installed Jellyfin (no container): steps 3 and 4 work on the machine
# itself. The test runs Jellyfin's ffmpeg directly; for Intel/AMD the
# jellyfin user is added to the groups that own the GPU's devices (usermod);
# with several NVIDIA cards a systemd drop-in sets CUDA_VISIBLE_DEVICES to
# the chosen one. Then Jellyfin's ffmpeg is run as the jellyfin user to check.
#
# Intel on the linuxserver image: if full HDR tone mapping (OpenCL) is
# missing, the script says how to add linuxserver's jellyfin-opencl-intel mod.
# Installed Jellyfin: it suggests the intel-opencl-icd package.
#
# Safe to re-run. Nothing is changed without asking (unless --yes).
# Set NO_COLOR=1 for plain output.
#
# Works on any Linux machine that runs Jellyfin: TrueNAS SCALE, Ubuntu,
# Debian, a Proxmox VM (with the GPU passed through) or a Proxmox LXC (with
# /dev/dri passed in). Needs bash and python3, plus Docker for a container.
#
# Run as root where Jellyfin runs (TrueNAS shell, or any Linux machine):
#   sudo su -c "wget -O jellyfin-hw-transcoding.sh https://raw.githubusercontent.com/serversathome/ServersatHome/refs/heads/main/jellyfin-hw-transcoding.sh && bash jellyfin-hw-transcoding.sh"
#
# Options:
#   --container NAME   the Jellyfin container (asked if there are several)
#   --native           Jellyfin installed directly on this machine (the
#                      jellyfin systemd service) instead of a container
#   --gpu ID           the GPU to use when there are several, e.g. renderD129
#                      (Intel/AMD) or nvidia1 (NVIDIA); asked if not given
#   --yes              answer yes to every question (non-interactive; with
#                      several GPUs it takes the recommended one)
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

CONTAINER=""; ASSUME_YES=0; GPU_CHOICE=""; FORCE_NATIVE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --container) CONTAINER="${2:-}"; shift 2 ;;
        --container=*) CONTAINER="${1#*=}"; shift ;;
        --native) FORCE_NATIVE=1; shift ;;
        --gpu) GPU_CHOICE="${2:-}"; shift 2 ;;
        --gpu=*) GPU_CHOICE="${1#*=}"; shift ;;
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

WORK_DIR=$(mktemp -d)
PATCHED=""
trap 'rm -rf "$WORK_DIR"; [ -n "$PATCHED" ] && rm -f "$PATCHED"' EXIT

# jpy '<python expression over d>' — evaluate against JSON on stdin.
jpy() {
    python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
try:
    r = eval(sys.argv[1])
except Exception:
    sys.exit(0)
if r is None:
    sys.exit(0)
print(r if not isinstance(r, (dict, list)) else json.dumps(r))' "$1"
}

# Friendly names for what the script prints.
codec_names() {  # "h264,hevc" -> "H.264, HEVC"
    local c out=()
    IFS=, read -ra cs <<<"$1"
    for c in "${cs[@]}"; do
        case "$c" in
            h264) out+=("H.264") ;; hevc) out+=("HEVC") ;; mpeg2video) out+=("MPEG-2") ;;
            vc1) out+=("VC-1") ;; vp8) out+=("VP8") ;; vp9) out+=("VP9") ;; av1) out+=("AV1") ;;
            "") ;; *) out+=("$c") ;;
        esac
    done
    [ "${#out[@]}" -gt 0 ] || { echo "none"; return; }
    local IFS=$'\x1f'; local joined="${out[*]}"; echo "${joined//$'\x1f'/, }"
}
accel_name() {
    case "$1" in
        qsv) echo "Intel Quick Sync (QSV)" ;; vaapi) echo "VA-API" ;; nvenc) echo "NVIDIA NVENC" ;;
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
command -v python3 >/dev/null 2>&1 || die "python3 isn't installed. Install it (Ubuntu/Debian/Proxmox: apt install python3) and run this script again."
# Jellyfin can run in a Docker container or be installed directly on this
# machine (the jellyfin systemd service, e.g. from Jellyfin's apt repository,
# also inside a Proxmox LXC). Docker is only needed for a container.
DOCKER_OK=0
command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && DOCKER_OK=1
NATIVE_OK=0
command -v systemctl >/dev/null 2>&1 && systemctl cat jellyfin.service >/dev/null 2>&1 && NATIVE_OK=1
# Docker Compose v2 (docker compose) or the older standalone docker-compose.
COMPOSE=()
if [ "$DOCKER_OK" = 1 ]; then
    if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then COMPOSE=(docker-compose); fi
fi
# In an LXC container (common on Proxmox) /sys shows the host's GPU even when
# /dev/dri has not been passed into the container.
IN_LXC=0
{ [ "$(systemd-detect-virt -c 2>/dev/null)" = lxc ] || grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; } && IN_LXC=1

# ── 1. Finding Jellyfin ─────────────────────────────────────────────────────
# Containers: any whose image repository is called "jellyfin" (tag and
# registry ignored), so Jellyseerr, Jellystat and friends are not offered.
# Installed on this machine: the jellyfin systemd service.
echo ""
echo "${B}Jellyfin hardware transcoding setup${N}"
detail "Finds your GPU, tests what it can do, and sets Jellyfin up to use it. Nothing is changed without asking first."

step 1 "Finding Jellyfin"
MODE=""
if [ "$FORCE_NATIVE" = 1 ]; then
    [ "$NATIVE_OK" = 1 ] || die "--native: there's no jellyfin service (jellyfin.service) on this machine."
    MODE=native
elif [ -n "$CONTAINER" ]; then
    MODE=docker
else
    CANDIDATES=()
    if [ "$DOCKER_OK" = 1 ]; then
        mapfile -t CANDIDATES < <(docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.State}}' | python3 -c '
import re, sys
for line in sys.stdin:
    name, image, state = line.rstrip("\n").split("\t")
    repo = re.sub(r"@.*$", "", image)
    repo = re.sub(r":[^/]*$", "", repo)
    if repo.rsplit("/", 1)[-1].lower() == "jellyfin":
        print(f"docker\t{name}\t{image}\t{state}")')
    fi
    [ "$NATIVE_OK" = 1 ] && CANDIDATES+=("native"$'\t'"jellyfin"$'\t'"installed on this machine (jellyfin service)"$'\t'"$(systemctl is-active jellyfin 2>/dev/null)")
    case "${#CANDIDATES[@]}" in
        0) if [ "$DOCKER_OK" = 1 ]; then
               die "No Jellyfin found: no container uses an image named 'jellyfin', and there's no jellyfin service on this machine. If your container has a different image, run the script with --container NAME."
           elif command -v docker >/dev/null 2>&1; then
               die "No jellyfin service on this machine, and Docker isn't answering, so containers couldn't be checked. Start Docker (Ubuntu/Debian: systemctl start docker; TrueNAS: enable the Apps service) and run this script again."
           else
               die "No Jellyfin found on this machine: no jellyfin service, and Docker isn't installed. Run this script where Jellyfin runs (inside the VM or LXC on Proxmox)."
           fi ;;
        1) pick=1 ;;
        *)
            say "There are several Jellyfin installs here:"
            for i in "${!CANDIDATES[@]}"; do
                IFS=$'\t' read -r kind n img st <<<"${CANDIDATES[$i]}"
                if [ "$kind" = native ]; then printf '    %d) %-20s %s%s%s\n' "$(( i + 1 ))" "Jellyfin" "$D" "$img, $st" "$N"
                else printf '    %d) %-20s %s%s%s\n' "$(( i + 1 ))" "$n" "$D" "container: $img, $st" "$N"; fi
            done
            [ "$ASSUME_YES" = 1 ] && die "There are several Jellyfin installs; pick one with --container NAME or --native."
            while :; do
                read -rp "    Which one should be set up? [1-${#CANDIDATES[@]}] " pick
                if [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le "${#CANDIDATES[@]}" ]; then break; fi
            done ;;
    esac
    IFS=$'\t' read -r MODE CONTAINER _ _ <<<"${CANDIDATES[$(( pick - 1 ))]}"
fi
if [ "$MODE" = docker ]; then
    command -v docker >/dev/null 2>&1 || die "Docker isn't installed on this machine. Run this script where Jellyfin's container runs (inside the VM or LXC on Proxmox)."
    [ "$DOCKER_OK" = 1 ] || die "Docker isn't answering. Start it (Ubuntu/Debian: systemctl start docker; TrueNAS: enable the Apps service) and run this script again."
    docker inspect "$CONTAINER" >/dev/null 2>&1 || die "There is no container called '$CONTAINER'."
fi

# native_facts -> N_USER, N_STATE, N_FFMPEG, CFG_HOST (the settings folder)
# and C_NV_ENVDEV (a CUDA_VISIBLE_DEVICES already set for the service), read
# from the service's settings: systemd, then /etc/default/jellyfin (Debian,
# Ubuntu) or /etc/sysconfig/jellyfin (Fedora), then the usual folders.
native_facts() {
    local envs d
    N_USER=$(systemctl show -p User --value jellyfin 2>/dev/null); N_USER=${N_USER:-jellyfin}
    N_STATE=$(systemctl is-active jellyfin 2>/dev/null)
    envs="$(systemctl show -p Environment --value jellyfin 2>/dev/null | tr ' ' '\n'; grep -hE '^[A-Z_]+=' /etc/default/jellyfin /etc/sysconfig/jellyfin 2>/dev/null)"
    N_CFGDIR=$(printf '%s\n' "$envs" | sed -n 's/^JELLYFIN_CONFIG_DIR=//p' | tr -d '"'"'" | tail -1)
    N_FFMPEG=$(printf '%s\n' "$envs" | sed -n 's/.*--ffmpeg=\([^ "'"'"']*\).*/\1/p' | tail -1)
    N_FFMPEG=${N_FFMPEG:-/usr/lib/jellyfin-ffmpeg/ffmpeg}
    C_NV_ENVDEV=$(printf '%s\n' "$envs" | sed -n 's/^CUDA_VISIBLE_DEVICES=//p' | tr -d '"'"'" | tail -1)
    C_NV_IDS=""
    CFG_HOST=""
    for d in ${N_CFGDIR:+"$N_CFGDIR"} /etc/jellyfin /var/lib/jellyfin/config /var/lib/jellyfin; do
        [ -f "$d/system.xml" ] && { CFG_HOST="$d"; break; }
    done
}
if [ "$MODE" = native ]; then
    native_facts
    ok "Found ${B}Jellyfin installed on this machine${N} (service jellyfin, runs as user $N_USER)$([ "$N_STATE" = active ] || echo ", currently ${N_STATE:-stopped}")"
    [ -x "$N_FFMPEG" ] || die "Jellyfin's ffmpeg isn't at $N_FFMPEG. Jellyfin needs its own ffmpeg build: install the jellyfin-ffmpeg package (on Debian/Ubuntu it comes with the jellyfin package) and run this script again."
    detail "Jellyfin's ffmpeg: $N_FFMPEG"
    [ -n "$CFG_HOST" ] && detail "Settings folder: $CFG_HOST"
fi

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
# Which GPUs exactly: device paths (Intel/AMD) and NVIDIA card IDs.
dri_paths = [d.get("PathOnHost") or "" for d in (h.get("Devices") or [])]
dri_paths += [m["src"] for m in mounts if m["src"].startswith("/dev/dri")]
if h.get("Privileged"): dri_paths.append("privileged")
nv_ids = [i for r in (h.get("DeviceRequests") or []) if r.get("Driver") == "nvidia" or "gpu" in [x for g in (r.get("Capabilities") or []) for x in g] for i in (r.get("DeviceIDs") or [])]
out = {
    "C_IMAGE": cfg.get("Image", ""), "C_STATE": (c.get("State") or {}).get("Status", ""),
    "C_DRI": int(dri), "C_NVIDIA": int(nvidia),
    "C_NV_CAPS": ",".join(nv_caps), "C_NV_ENVCAPS": env.get("NVIDIA_DRIVER_CAPABILITIES", ""),
    "C_GROUPS": ",".join(str(g) for g in (h.get("GroupAdd") or [])), "C_USER": cfg.get("User", ""),
    "C_PROJECT": labels.get("com.docker.compose.project", ""), "C_SERVICE": labels.get("com.docker.compose.service", ""),
    "C_WORKDIR": labels.get("com.docker.compose.project.working_dir", ""),
    "C_FILES": labels.get("com.docker.compose.project.config_files", ""),
    "C_ENVFILES": labels.get("com.docker.compose.project.environment_file", ""),
    "C_CFGDIR": env.get("JELLYFIN_CONFIG_DIR", ""), "C_MOUNTS": json.dumps(mounts),
    "C_MODS": env.get("DOCKER_MODS", ""),
    "C_DRI_PATHS": ",".join(x for x in dri_paths if x),
    "C_NV_IDS": ",".join(nv_ids), "C_NV_ENVDEV": env.get("NVIDIA_VISIBLE_DEVICES", ""),
}
for k, v in out.items():
    print(k + "=" + shlex.quote(str(v)))')
    [ -n "$facts" ] || die "Could not read 'docker inspect $CONTAINER'."
    eval "$facts"
}
JELLYFIN_IMAGE=""; C_MOUNTS="[]"; C_CFGDIR=""
if [ "$MODE" = docker ]; then
    inspect_container
    JELLYFIN_IMAGE="$C_IMAGE"
    ok "Found ${B}$CONTAINER${N}$([ "$C_STATE" = running ] || echo " (currently $C_STATE)")"
    detail "Image: $JELLYFIN_IMAGE"
    [ -n "$C_PROJECT" ] && detail "Started by Docker Compose: ${C_FILES:-compose file not recorded}"
fi

# Stopping, starting and reading the log, for a container or the service.
srv_stop()  { if [ "$MODE" = docker ]; then docker stop -t 60 "$CONTAINER" >/dev/null; else systemctl stop jellyfin; fi; }
srv_start() { if [ "$MODE" = docker ]; then docker start "$CONTAINER" >/dev/null; else systemctl start jellyfin; fi; }
# srv_started_since <epoch> -> 0 once Jellyfin has logged "Startup complete" since then
srv_started_since() {
    if [ "$MODE" = docker ]; then docker logs --since "$1" "$CONTAINER" 2>&1 | grep -q 'Startup complete'
    else
        journalctl -u jellyfin --since "@$1" --no-pager 2>/dev/null | grep -q 'Startup complete' \
            || find /var/log/jellyfin -maxdepth 1 -name '*.log' -newermt "@$1" -exec grep -lq 'Startup complete' {} + 2>/dev/null
    fi
}
if [ "$MODE" = docker ]; then SRV_LOG_HINT="docker logs $CONTAINER"; SRV_WHAT="'$CONTAINER'"
else SRV_LOG_HINT="journalctl -u jellyfin"; SRV_WHAT="the jellyfin service"; fi

# ── 2. GPU detection ────────────────────────────────────────────────────────
#   NVIDIA : needs the NVIDIA driver on the host (TrueNAS: Apps > Settings >
#            Install NVIDIA Drivers) and the NVIDIA container toolkit.
#   Intel / AMD : the render node under /dev/dri, plus the groups that own it.
# Every usable GPU is listed; Jellyfin transcodes on one. With several, the
# user picks (or --gpu). The recommended one is the GPU Jellyfin already uses
# (on a re-run), else NVIDIA, then a dedicated Intel GPU (Arc), then Intel's
# graphics built into the CPU (always PCI 00:02.0), then AMD.
GPU_VENDOR="none"; GPU_NAME=""; GPU_RENDER=""; GPU_NOTE=""; GPU_ID=""; GPU_NV_UUID=""
NVIDIA_DRIVER_HINT="install the NVIDIA driver and the NVIDIA Container Toolkit (on TrueNAS: turn on 'Install NVIDIA Drivers' under Apps > Settings)"
US=$'\x1f'   # field separator for GPU records (fields can be empty)
GPUS=()      # vendor US id US render US nvidia-uuid US pci US kind US name
find_gpus() {
    local node vendor pci name kind idx uuid bus missing=""
    if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
        while IFS=, read -r idx uuid name bus; do
            idx=${idx// /}; uuid=${uuid// /}; bus=${bus// /}; name=${name#"${name%%[![:space:]]*}"}
            [ -n "$uuid" ] && GPUS+=("nvidia${US}nvidia${idx}${US}${US}${uuid}${US}${bus}${US}card${US}${name}")
        done < <(nvidia-smi --query-gpu=index,uuid,name,pci.bus_id --format=csv,noheader 2>/dev/null)
    elif lspci 2>/dev/null | grep -iE 'vga|3d|display' | grep -qi nvidia; then
        GPU_NOTE="An NVIDIA GPU is in the PCI list but its driver is not loaded: $NVIDIA_DRIVER_HINT, then re-run this script."
    fi
    for node in /sys/class/drm/renderD*; do
        [ -r "$node/device/vendor" ] || continue
        case "$(cat "$node/device/vendor")" in 0x8086) vendor=intel ;; 0x1002) vendor=amd ;; *) continue ;; esac
        if [ ! -c "/dev/dri/${node##*/}" ]; then missing+="${missing:+ }/dev/dri/${node##*/}"; continue; fi
        pci=$(basename "$(readlink -f "$node/device" 2>/dev/null)" 2>/dev/null)
        name=$(lspci -s "$pci" 2>/dev/null | sed 's/^[0-9a-f:.]* [^:]*: //' | head -1)
        kind=""
        if [ "$vendor" = intel ]; then if [[ "$pci" == *:00:02.0 ]]; then kind=integrated; else kind=dedicated; fi; fi
        GPUS+=("${vendor}${US}${node##*/}${US}/dev/dri/${node##*/}${US}${US}${pci}${US}${kind}${US}${name}")
    done
    if [ "${#GPUS[@]}" -eq 0 ] && [ -n "$missing" ]; then
        if [ "$IN_LXC" = 1 ]; then
            GPU_NOTE="This is an LXC container: the host has a GPU, but $missing hasn't been passed into this container. On Proxmox: select the LXC, then Resources > Add > Device Passthrough, add ${missing%% *} (and /dev/dri/card0), restart the LXC and run this script again."
        else
            GPU_NOTE="A GPU is listed, but $missing doesn't exist on this machine, so Jellyfin can't use it."
        fi
    fi
}
# gpu_fields <record> -> sets g_vendor g_id g_render g_uuid g_pci g_kind g_name
gpu_fields() { IFS="$US" read -r g_vendor g_id g_render g_uuid g_pci g_kind g_name <<<"$1"; }
gpu_label() {   # a line for the list: name, kind, ID
    gpu_fields "$1"
    local what
    case "$g_vendor:$g_kind" in
        intel:integrated) what="built into the CPU" ;; intel:dedicated) what="graphics card" ;;
        nvidia:*) what="graphics card" ;; *) what="" ;;
    esac
    printf '%s%s  %s(%s, PCI %s)%s' "$(pretty_gpu "${g_name:-${g_vendor^^} GPU}" "$g_vendor")" "${what:+, $what}" "$D" "$g_id" "${g_pci##*0000:}" "$N"
}
# The GPU Jellyfin uses now (on a re-run): its saved device for Intel/AMD,
# or the NVIDIA card the container is given. Read from the host side only.
saved_gpu_id() {
    local saved accel dev pinned rec
    saved=$(python3 - "$C_MOUNTS" "$C_CFGDIR" "${MODE/docker/}${CFG_HOST:+:$CFG_HOST}" <<'PY'
import json, os, sys, xml.etree.ElementTree as ET
mounts, cfgdir, native = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
if native.startswith("native:"):   # installed Jellyfin: the folder itself
    mounts, cfgdir = [{"src": native[7:], "dst": "/n"}], "/n"
def host(d):
    d, best = d.rstrip("/"), None
    for m in mounts:
        dst = m["dst"].rstrip("/")
        if m["src"] and (d == dst or d.startswith(dst + "/")) and (best is None or len(dst) > len(best["dst"].rstrip("/"))): best = m
    return best["src"].rstrip("/") + d[len(best["dst"].rstrip("/")):] if best else None
for d in [x for x in (cfgdir, "/config/config", "/config") if x]:
    h = host(d)
    if h and os.path.isfile(os.path.join(h, "system.xml")):
        try: r = ET.parse(os.path.join(h, "encoding.xml")).getroot()
        except (OSError, ET.ParseError): break
        print((r.findtext("HardwareAccelerationType") or "") + "\t" + (r.findtext("QsvDevice") or r.findtext("VaapiDevice") or ""))
        break
PY
)
    accel=${saved%%$'\t'*}; dev=${saved#*$'\t'}
    pinned=${C_NV_IDS%%,*}; [ -n "$pinned" ] || pinned=$C_NV_ENVDEV
    for rec in "${GPUS[@]}"; do
        gpu_fields "$rec"
        case "$accel" in
            qsv|vaapi) [ -n "$dev" ] && [ "$g_render" = "$dev" ] && { echo "$g_id"; return; } ;;
            nvenc) if [ "$g_vendor" = nvidia ]; then
                       case "$pinned" in ""|all|none|void) echo "$g_id"; return ;; esac
                       if [ "$pinned" = "$g_uuid" ] || [ "$pinned" = "${g_id#nvidia}" ]; then echo "$g_id"; return; fi
                   fi ;;
        esac
    done
}
gpu_rank() {   # lower is better
    gpu_fields "$1"
    [ -n "$SAVED_GPU" ] && [ "$g_id" = "$SAVED_GPU" ] && { echo 0; return; }
    case "$g_vendor:$g_kind" in nvidia:*) echo 1 ;; intel:dedicated) echo 2 ;; intel:*) echo 3 ;; *) echo 4 ;; esac
}
find_gpus
step 2 "Looking for a GPU"
GPU_DRI_NODES=$(find /dev/dri -maxdepth 1 -name 'card*' -o -name 'renderD*' 2>/dev/null | sed 's|.*/||' | sort | tr '\n' ' ')
GPU_DISPLAYS=$(lspci 2>/dev/null | grep -iE 'vga|3d|display' | sed 's/^[0-9a-f:.]* //')
if [ "${#GPUS[@]}" -eq 0 ]; then
    warn "No GPU that Jellyfin can use was found, so Jellyfin will keep transcoding on the CPU."
    if [ -n "$GPU_DISPLAYS" ] && ! printf '%s\n' "$GPU_DISPLAYS" | grep -viE '1234:1111|qemu|bochs|virtio|vmware|hyper-v|microsoft corporation|red hat' | grep -q .; then
        say "This looks like a virtual machine whose real GPU hasn't been passed through. Pass the GPU to the VM (on Proxmox: Hardware > Add > PCI Device), then run this script again."
    elif [[ "$GPU_DRI_NODES" == *card* ]]; then
        say "There is a display device, but no video engine Jellyfin can use: its driver isn't loaded, or the GPU can't encode video."
    fi
    [ -n "$GPU_NOTE" ] && say "$GPU_NOTE"
    echo ""
    detail "What was checked: nvidia-smi, /dev/dri (${GPU_DRI_NODES:-empty}), and the PCI display adapters:"
    printf '%s\n' "${GPU_DISPLAYS:-(none)}" | sed "s/^/      ${D}/; s/\$/${N}/"
    echo ""
    say "Nothing was changed."
    exit 0
fi
SAVED_GPU=$(saved_gpu_id)
# The recommended GPU: lowest rank, first found on a tie.
best=0; best_rank=9
for i in "${!GPUS[@]}"; do r=$(gpu_rank "${GPUS[$i]}"); [ "$r" -lt "$best_rank" ] && { best=$i; best_rank=$r; }; done
pick=""
if [ -n "$GPU_CHOICE" ]; then
    for i in "${!GPUS[@]}"; do
        gpu_fields "${GPUS[$i]}"
        if [ "$GPU_CHOICE" = "$g_id" ] || [ "$GPU_CHOICE" = "$g_render" ]; then pick=$i; break; fi
    done
    [ -n "$pick" ] || die "--gpu $GPU_CHOICE doesn't match a GPU here. The GPUs are: $(for r in "${GPUS[@]}"; do gpu_fields "$r"; printf '%s ' "$g_id"; done)"
elif [ "${#GPUS[@]}" -eq 1 ]; then
    pick=0
else
    say "This machine has ${#GPUS[@]} GPUs. Jellyfin transcodes on one of them:"
    for i in "${!GPUS[@]}"; do
        gpu_fields "${GPUS[$i]}"
        mark=""
        [ "$i" = "$best" ] && mark=" ${G}(recommended)${N}"
        [ -n "$SAVED_GPU" ] && [ "$g_id" = "$SAVED_GPU" ] && mark=" ${G}(used by Jellyfin now)${N}"
        printf '    %d) %s%s\n' "$(( i + 1 ))" "$(gpu_label "${GPUS[$i]}")" "$mark"
    done
    if [ "$ASSUME_YES" = 1 ]; then
        pick=$best
        gpu_fields "${GPUS[$pick]}"
        detail "Using the recommended one (--yes). To choose another, run the script with --gpu ID, e.g. --gpu $g_id."
    else
        while :; do
            read -rp "    Which GPU should Jellyfin use? [1-${#GPUS[@]}] (Enter for $(( best + 1 ))) " ans
            [ -z "$ans" ] && { pick=$best; break; }
            if [[ "$ans" =~ ^[0-9]+$ ]] && [ "$ans" -ge 1 ] && [ "$ans" -le "${#GPUS[@]}" ]; then pick=$(( ans - 1 )); break; fi
        done
    fi
fi
gpu_fields "${GPUS[$pick]}"
GPU_VENDOR=$g_vendor; GPU_ID=$g_id; GPU_RENDER=$g_render; GPU_NV_UUID=$g_uuid; GPU_NAME=$g_name
# Several NVIDIA cards: the container is given only the chosen one (by its
# ID), so Jellyfin, which uses the first card it sees, can't end up on another.
NV_COUNT=0; for r in "${GPUS[@]}"; do [[ "$r" == nvidia${US}* ]] && NV_COUNT=$(( NV_COUNT + 1 )); done
NV_PIN=""; [ "$GPU_VENDOR" = nvidia ] && [ "$NV_COUNT" -gt 1 ] && NV_PIN="$GPU_NV_UUID"
[ -n "$GPU_NOTE" ] && [ "$GPU_VENDOR" != nvidia ] && GPU_NOTE="an NVIDIA GPU is also present but its driver is not loaded ($NVIDIA_DRIVER_HINT), so it isn't offered"
GPU_PRETTY=$(pretty_gpu "${GPU_NAME:-${GPU_VENDOR^^} GPU}" "$GPU_VENDOR")
if [ "${#GPUS[@]}" -gt 1 ]; then ok "Using ${B}$GPU_PRETTY${N}"; else ok "Found ${B}$GPU_PRETTY${N}"; fi
if [ "$GPU_VENDOR" != nvidia ]; then detail "Device: $GPU_RENDER"
elif [ -n "$NV_PIN" ]; then detail "Card: $GPU_ID ($GPU_NV_UUID); only this card will be given to Jellyfin"; fi
[ -n "$GPU_NOTE" ] && note "$GPU_NOTE"

# ── 3. What can the GPU really do? ──────────────────────────────────────────
# Measured with Jellyfin's own ffmpeg in a one-off container from the same
# image as your Jellyfin:
#   Intel / AMD : vainfo lists the VA-API profiles (VLD = decode, EncSlice =
#                 encode, EncSliceLP = Intel low-power encode); ffmpeg then
#                 checks QSV (Intel) and OpenCL (HDR tone mapping), runs a
#                 real encode per codec, normal and low-power, and tries the
#                 driver's own HDR10 tone mapping (VPP) on a generated clip.
#   NVIDIA      : ffmpeg encodes a test pattern with h264/hevc/av1_nvenc and
#                 decodes generated clips with the *_cuvid decoders (NVDEC),
#                 including 10-bit HEVC and VP9.
GPU_ACCEL=""; GPU_DEC=""; GPU_ENC=""; GPU_HEVC10=0; GPU_VP9_10=0; GPU_REXT10=0; GPU_REXT12=0; GPU_LP=""; GPU_TONEMAP=0; GPU_VPP=0; GPU_DRIVER=""
PROBE_VAAPI=$(cat <<'EOF'
set +e
FF=${FF:-/usr/lib/jellyfin-ffmpeg/ffmpeg}; VI=$(dirname "$FF")/vainfo
[ -x "$FF" ] || { echo "no jellyfin-ffmpeg at $FF"; exit 3; }
[ -x "$VI" ] || VI=$(command -v vainfo)
timeout 60 "$VI" --display drm --device "$RENDER" 2>&1 | sed 's/^/vainfo: /'
QSV=0
timeout 60 "$FF" -nostdin -v error -init_hw_device vaapi=va:"$RENDER" -init_hw_device qsv=qs@va -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1 && { echo qsv=1; QSV=1; }
timeout 60 "$FF" -nostdin -v error -init_hw_device vaapi=va:"$RENDER" -init_hw_device opencl=ocl@va -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1 && echo opencl=1
# Real encodes, with the rate control Jellyfin uses (VBR). vainfo lists an
# encoder profile whether or not it works: low-power (VDEnc) encoding on
# older Intel generations needs the i915 HuC firmware, and only an actual
# encode shows whether it is there.
enc_test() {  # enc_test <h264|hevc|av1> <low_power 0|1>
    if [ "$QSV" = 1 ]; then
        timeout 90 "$FF" -nostdin -v error -init_hw_device vaapi=va:"$RENDER" -init_hw_device qsv=qs@va -filter_hw_device qs \
            -f lavfi -i "testsrc2=s=320x240:r=25:d=0.4" -vf "format=nv12,hwupload=extra_hw_frames=64" \
            -c:v "${1}_qsv" -preset veryfast -low_power "$2" -b:v 2M -maxrate 2M -bufsize 4M -f null - >/dev/null 2>&1
    else
        timeout 90 "$FF" -nostdin -v error -init_hw_device vaapi=va:"$RENDER" -filter_hw_device va \
            -f lavfi -i "testsrc2=s=320x240:r=25:d=0.4" -vf "format=nv12,hwupload" \
            -c:v "${1}_vaapi" -low_power "$2" -b:v 2M -maxrate 2M -f null - >/dev/null 2>&1
    fi
}
for c in h264 hevc av1; do
    if enc_test "$c" 0; then echo "encok_$c=1"; else echo "encfail_$c=1"; fi
    enc_test "$c" 1 && echo "lpok_$c=1"
done
# Driver (VPP) tone mapping: tonemap_vaapi needs a real HDR10 input with
# mastering-display metadata, so make a tiny one with libx265 first. This is
# the filter chain Jellyfin uses for "Enable VPP Tone mapping".
T=$(mktemp -d)
if timeout 90 "$FF" -nostdin -v error -y -f lavfi -i "testsrc2=s=320x240:r=25:d=0.4" -pix_fmt yuv420p10le -c:v libx265 \
     -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc \
     -x265-params "log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
     "$T/hdr10.mp4" >/dev/null 2>&1; then
    timeout 60 "$FF" -nostdin -v error -init_hw_device vaapi=va:"$RENDER" -hwaccel vaapi -hwaccel_device va -hwaccel_output_format vaapi \
        -i "$T/hdr10.mp4" -vf "tonemap_vaapi=format=nv12:p=bt709:t=bt709:m=bt709" -f null - >/dev/null 2>&1 && echo vpp_tonemap=1
else echo vpp_untested=1; fi
rm -rf "$T"; exit 0
EOF
)
PROBE_NVIDIA=$(cat <<'EOF'
set +e
FF=${FF:-/usr/lib/jellyfin-ffmpeg/ffmpeg}; T=$(mktemp -d); cd "$T" || exit 1
[ -x "$FF" ] || { echo "no jellyfin-ffmpeg at $FF"; exit 3; }
SRC="-f lavfi -i testsrc2=s=320x240:r=25:d=0.4"
enc() { timeout 60 "$FF" -nostdin -v error -y $SRC -c:v "$1" -f null - >/dev/null 2>&1; }
mk()  { local f="$1"; shift; timeout 90 "$FF" -nostdin -v error -y $SRC "$@" "$f" >/dev/null 2>&1 && [ -s "$f" ]; }
dec() { timeout 60 "$FF" -nostdin -v error -c:v "$1" -i "$2" -f null - >/dev/null 2>&1; }
for c in h264 hevc av1; do enc "${c}_nvenc" && echo "enc_$c=1"; done
mk h264.mp4 -c:v libx264 -pix_fmt yuv420p && dec h264_cuvid h264.mp4 && echo dec_h264=1
mk hevc.mp4 -c:v libx265 -pix_fmt yuv420p -x265-params log-level=none && dec hevc_cuvid hevc.mp4 && echo dec_hevc=1
mk hevc10.mp4 -c:v libx265 -pix_fmt yuv420p10le -x265-params log-level=none && dec hevc_cuvid hevc10.mp4 && echo dec_hevc10=1
mk vp9.webm -c:v libvpx-vp9 -pix_fmt yuv420p && dec vp9_cuvid vp9.webm && echo dec_vp9=1
mk vp9_10.webm -c:v libvpx-vp9 -pix_fmt yuv420p10le -profile:v 2 && dec vp9_cuvid vp9_10.webm && echo dec_vp9_10=1
mk vp8.webm -c:v libvpx -pix_fmt yuv420p && dec vp8_cuvid vp8.webm && echo dec_vp8=1
mk mpeg2.mpg -c:v mpeg2video -pix_fmt yuv420p && dec mpeg2_cuvid mpeg2.mpg && echo dec_mpeg2video=1
if mk av1.mkv -c:v libsvtav1 -pix_fmt yuv420p -preset 12 || mk av1.mkv -c:v libaom-av1 -pix_fmt yuv420p -cpu-used 8; then
    dec av1_cuvid av1.mkv && echo dec_av1=1
else echo av1_untested=1; fi
rm -rf "$T"; exit 0
EOF
)
gpu_tonemap_summary() {
    if [ "$GPU_TONEMAP" = 1 ]; then echo "Full (HDR10, HLG and Dolby Vision)"
    elif [ "$GPU_VPP" = 1 ]; then echo "HDR10 only (through Intel's driver)"
    else echo "Not available"; fi
}
# "H.264, HEVC (incl. 10-bit), VP9 (incl. 10-bit)"
decode_summary() {
    local list; list=$(codec_names "$GPU_DEC")
    [ "$GPU_HEVC10" = 1 ] && list=${list/HEVC/HEVC (incl. 10-bit)}
    [ "$GPU_VP9_10" = 1 ] && list=${list/VP9/VP9 (incl. 10-bit)}
    if [ "$GPU_REXT12" = 1 ]; then list+=", HEVC RExt (10/12-bit)"
    elif [ "$GPU_REXT10" = 1 ]; then list+=", HEVC RExt (10-bit)"; fi
    echo "$list"
}
probe_gpu() {
    local out rc
    if [ "$MODE" = native ]; then
        # Installed Jellyfin: run its ffmpeg directly (as root, to measure the
        # GPU; step 4 then checks Jellyfin's own user can use it).
        say "Running a quick test with Jellyfin's own ffmpeg. This takes a minute or so, and nothing is left behind."
        if [ "$GPU_VENDOR" = nvidia ]; then
            out=$(timeout 900 env FF="$N_FFMPEG" ${NV_PIN:+CUDA_VISIBLE_DEVICES=$NV_PIN} bash -c "$PROBE_NVIDIA" 2>&1 </dev/null)
        else
            out=$(timeout 900 env FF="$N_FFMPEG" RENDER="$GPU_RENDER" bash -c "$PROBE_VAAPI" 2>&1 </dev/null)
        fi
    else
    say "Running a quick test with Jellyfin's own ffmpeg in a temporary container. This takes a minute or so, and nothing is left behind."
    case "$GPU_VENDOR" in
        nvidia) out=$(timeout 900 docker run --rm -u 0 --gpus "${NV_PIN:+device=}${NV_PIN:-all}" -e NVIDIA_DRIVER_CAPABILITIES=all --entrypoint /bin/bash "$JELLYFIN_IMAGE" -c "$PROBE_NVIDIA" 2>&1) ;;
        *)      out=$(timeout 900 docker run --rm -u 0 --device /dev/dri:/dev/dri -e RENDER="$GPU_RENDER" --entrypoint /bin/bash "$JELLYFIN_IMAGE" -c "$PROBE_VAAPI" 2>&1) ;;
    esac
    fi
    rc=$?
    if [ $rc -ne 0 ]; then
        GPU_NOTE="The GPU test couldn't run (exit code $rc): $(printf '%s' "$out" | grep -v '^vainfo:' | tail -2 | tr '\n' ' ')"
        if [ "$GPU_VENDOR" = nvidia ] && [ "$MODE" = docker ]; then GPU_NOTE+=" Is the NVIDIA Container Toolkit installed? To fix: $NVIDIA_DRIVER_HINT."
        elif [ "$GPU_VENDOR" = nvidia ]; then GPU_NOTE+=" Is the NVIDIA driver installed and working (nvidia-smi)?"; fi
        return 1
    fi
    local parsed
    parsed=$(printf '%s\n' "$out" | VENDOR="$GPU_VENDOR" python3 -c '
import json, os, re, sys
lines = sys.stdin.read().splitlines()
flags = {l.split("=")[0]: 1 for l in lines if re.fullmatch(r"[a-z0-9_]+=1", l)}
dec, enc, lp = [], [], []
hevc10 = vp9_10 = rext10 = rext12 = 0
driver = ""
if os.environ["VENDOR"] == "nvidia":
    dec = [c for c in ("h264", "hevc", "vp8", "vp9", "av1", "mpeg2video") if flags.get("dec_" + c)]
    if "h264" in dec: dec.append("vc1")            # NVDEC has decoded VC-1 on every generation that has NVDEC
    if "av1_untested" in flags and flags.get("enc_av1"): dec.append("av1")   # AV1 encode implies AV1 decode
    enc = [c for c in ("h264", "hevc", "av1") if flags.get("enc_" + c)]
    hevc10, vp9_10 = flags.get("dec_hevc10", 0), flags.get("dec_vp9_10", 0)
else:
    for l in lines:
        m = re.match(r"vainfo:\s*VAProfile(\S+)\s*:\s*VAEntrypoint(\S+)", l)
        dm = re.search(r"vainfo:.*Driver version:\s*(.*)", l)
        if dm: driver = dm.group(1).strip()
        if not m: continue
        prof, ep = m.groups()
        if ep == "VLD":
            if prof.startswith("H264"): dec.append("h264")
            elif prof in ("HEVCMain", "HEVCMain10"): dec.append("hevc"); hevc10 |= prof == "HEVCMain10"
            elif prof.startswith("HEVC"): rext10 |= prof in ("HEVCMain422_10", "HEVCMain444", "HEVCMain444_10"); rext12 |= prof in ("HEVCMain12", "HEVCMain422_12", "HEVCMain444_12")
            elif prof in ("VP9Profile0", "VP9Profile2"): dec.append("vp9"); vp9_10 |= prof == "VP9Profile2"
            elif prof == "AV1Profile0": dec.append("av1")
            elif prof.startswith("MPEG2"): dec.append("mpeg2video")
            elif prof.startswith("VC1"): dec.append("vc1")
            elif prof.startswith("VP8"): dec.append("vp8")
        elif ep in ("EncSlice", "EncSliceLP"):
            c = "h264" if prof.startswith("H264") else "hevc" if prof == "HEVCMain" else "av1" if prof == "AV1Profile0" else None
            if c:
                enc.append(c)
                if ep == "EncSliceLP": lp.append(c)
dedupe = lambda xs: sorted(set(xs), key=["h264", "hevc", "mpeg2video", "vc1", "vp8", "vp9", "av1"].index)
notes = []
if os.environ["VENDOR"] != "nvidia":
    pretty = {"h264": "H.264", "hevc": "HEVC", "av1": "AV1"}
    for c in dedupe(enc):
        if flags.get("encfail_" + c):
            notes.append("warn:The driver says it can encode " + pretty[c] + ", but a test encode failed, so " + pretty[c] + " hardware encoding stays off.")
    bad_lp = [c for c in dedupe(lp) if not flags.get("lpok_" + c) and not flags.get("encfail_" + c)]
    if bad_lp:
        notes.append("info:Low-power " + " and ".join(pretty[c] for c in bad_lp) + " encoding is not available here (it needs the Intel HuC firmware). Jellyfin uses the regular encoder instead, which works fine: nothing to do.")
    enc = [c for c in enc if not flags.get("encfail_" + c)]
    lp = [c for c in lp if flags.get("lpok_" + c)]
print(json.dumps({"dec": dedupe(dec), "enc": dedupe(enc), "lp": dedupe(lp), "hevc10": int(bool(hevc10)), "vp9_10": int(bool(vp9_10)),
                  "rext10": int(bool(rext10)), "rext12": int(bool(rext12)), "qsv": flags.get("qsv", 0), "opencl": flags.get("opencl", 0),
                  "vpp": flags.get("vpp_tonemap", 0), "driver": driver, "notes": notes}))')
    GPU_DEC=$(printf '%s' "$parsed" | jpy "','.join(d['dec'])")
    GPU_ENC=$(printf '%s' "$parsed" | jpy "','.join(d['enc'])")
    GPU_LP=$(printf '%s' "$parsed" | jpy "','.join(d['lp'])")
    GPU_HEVC10=$(printf '%s' "$parsed" | jpy "d['hevc10']"); GPU_VP9_10=$(printf '%s' "$parsed" | jpy "d['vp9_10']")
    GPU_REXT10=$(printf '%s' "$parsed" | jpy "d['rext10']"); GPU_REXT12=$(printf '%s' "$parsed" | jpy "d['rext12']")
    GPU_DRIVER=$(printf '%s' "$parsed" | jpy "d['driver']")
    GPU_NOTES=$(printf '%s' "$parsed" | jpy "'\n'.join(d['notes'])")
    if [ -z "$GPU_DEC" ] && [ -z "$GPU_ENC" ]; then
        GPU_NOTE="The GPU didn't offer any video decoders or encoders to Jellyfin's ffmpeg${GPU_DRIVER:+ (driver: $GPU_DRIVER)}. Test output: $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
        return 1
    fi
    case "$GPU_VENDOR" in
        nvidia) GPU_ACCEL="nvenc"; GPU_TONEMAP=1 ;;   # CUDA tone mapping is available wherever NVENC is
        intel)  if [ "$(printf '%s' "$parsed" | jpy "d['qsv']")" = "1" ]; then GPU_ACCEL="qsv"; else GPU_ACCEL="vaapi"; fi
                GPU_TONEMAP=$(printf '%s' "$parsed" | jpy "d['opencl']"); GPU_VPP=$(printf '%s' "$parsed" | jpy "d['vpp']") ;;
        amd)    GPU_ACCEL="vaapi"; GPU_TONEMAP=$(printf '%s' "$parsed" | jpy "d['opencl']") ;;
    esac
    print_capabilities
    local n
    while IFS= read -r n; do
        case "$n" in info:*) note "${n#info:}" ;; warn:*) warn "${n#warn:}" ;; esac
    done <<<"$GPU_NOTES"
    [ -n "$GPU_DRIVER" ] && detail "Driver: $GPU_DRIVER"
    return 0
}
print_capabilities() {
    ok "Test finished. Your GPU can:"
    printf '      %-8s %s\n' "Decode" "$(decode_summary)"
    printf '      %-8s %s\n' "Encode" "$(codec_names "$GPU_ENC")"
    printf '      %-8s %s\n' "HDR" "$(gpu_tonemap_summary)"
    say "Jellyfin will use: ${B}$(accel_name "$GPU_ACCEL")${N}"
}
step 3 "Testing what your GPU can do"
probe_gpu || die "$GPU_NOTE Nothing was changed."

# ── 4. GPU passthrough into the Jellyfin container ─────────────────────────
# Intel / AMD: /dev/dri plus the groups that own the render and card nodes
# (the official image runs Jellyfin as a non-root user that needs them; the
# linuxserver image fixes group membership itself, the group_add is harmless).
# Everything comes from this host: the GIDs are the groups that own its own
# render and card nodes, and each one is commented with the device it opens.
# NVIDIA: "runtime: nvidia" plus NVIDIA_VISIBLE_DEVICES / NVIDIA_DRIVER_
# CAPABILITIES=all when Docker has the nvidia runtime registered (TrueNAS does
# once its NVIDIA driver is on); otherwise a GPU device reservation whose
# capabilities include "video". Without "video" NVENC/NVDEC are missing
# inside the container even though nvidia-smi works.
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
          - NVIDIA_VISIBLE_DEVICES=${NV_PIN:-all}
          - NVIDIA_DRIVER_CAPABILITIES=all
EOF
        echo ""
        detail "(Add the two NVIDIA_ lines to your existing environment: list rather than making a second one.)"
        detail "Started with docker run instead? Use: --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=${NV_PIN:-all} -e NVIDIA_DRIVER_CAPABILITIES=all"
    elif [ "$GPU_VENDOR" = nvidia ]; then
        cat <<EOF
        deploy:
          resources:
            reservations:
              devices:
                - driver: nvidia
                  $(if [ -n "$NV_PIN" ]; then echo "device_ids: [\"$NV_PIN\"]"; else echo "count: all"; fi)
                  capabilities: [gpu, compute, utility, video]
EOF
        echo ""
        if [ -n "$NV_PIN" ]; then detail "Started with docker run instead? Use: --gpus '\"device=$NV_PIN,capabilities=compute,utility,video\"'"
        else detail "Started with docker run instead? Use: --gpus 'all,\"capabilities=compute,utility,video\"'"; fi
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
manual_exit() {
    echo ""
    warn "$1"
    echo ""
    say "To fix it, add this under the Jellyfin service in its compose file, then recreate the container:"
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
    MOD="${MOD:-}" MOD_VALUE="${MOD_VALUE:-}" NV_PIN="$NV_PIN" RENDER="$GPU_RENDER" CARD="$CARD_NODE" python3 - "$@" <<'PY'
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
def ensure_mod(mod, value):
    """DOCKER_MODS must include mod: appended with | to an existing value, else set to value."""
    if "environment" in keys:
        have, _, _, style = env_block()
        if "DOCKER_MODS" in have:
            cur, j = have["DOCKER_MODS"]
            if mod in cur.split("|"): return
            l = lines[j]
            comment = re.search(r"\s+#.*$", l)
            new = f"{cur}|{mod}" if cur else mod
            lines[j] = " " * ind(l) + (f"- DOCKER_MODS={new}" if style == "list" else f"DOCKER_MODS: {new}") + (comment.group(0) if comment else "")
            changed.append(j)
            return
    ensure_env({"DOCKER_MODS": value})
if os.environ["PASSTHROUGH"] != "1":
    pass
elif mode == "nvidia" and os.environ["NV_RUNTIME"] == "1" and "deploy" not in keys:
    if "runtime" in keys:
        if keys["runtime"][1].split("#")[0].strip().strip("\"'") != "nvidia":
            fail(f"the service already sets 'runtime: {keys['runtime'][1]}'; change it to nvidia by hand")
    else:
        tail.append(" " * child + "runtime: nvidia")
    pin = os.environ["NV_PIN"]
    if pin and "environment" in keys:
        # Several NVIDIA cards: point an existing NVIDIA_VISIBLE_DEVICES at the chosen one.
        have, _, _, style = env_block()
        if "NVIDIA_VISIBLE_DEVICES" in have and have["NVIDIA_VISIBLE_DEVICES"][0] != pin:
            j = have["NVIDIA_VISIBLE_DEVICES"][1]; l = lines[j]
            comment = re.search(r"\s+#.*$", l)
            lines[j] = " " * ind(l) + (f"- NVIDIA_VISIBLE_DEVICES={pin}" if style == "list" else f"NVIDIA_VISIBLE_DEVICES: {pin}") + (comment.group(0) if comment else "")
            changed.append(j)
    ensure_env({"NVIDIA_VISIBLE_DEVICES": pin or "all", "NVIDIA_DRIVER_CAPABILITIES": "all"})
elif mode == "nvidia":
    pin = os.environ["NV_PIN"]
    if "deploy" in keys:
        i, _ = keys["deploy"]
        text = "\n".join(lines[i:end])
        if not ("nvidia" in text or "gpu" in text):
            fail("the service already has a 'deploy:' section; add the GPU reservation to it by hand")
        if pin:
            # Several NVIDIA cards: reserve only the chosen one.
            hit = next((j for j in range(i, end) if re.match(r"\s*(count|device_ids)\s*:", lines[j])), None)
            if hit is None: fail("the GPU reservation has neither 'count:' nor 'device_ids:'; set device_ids to the chosen card by hand")
            new = " " * ind(lines[hit]) + f'device_ids: ["{pin}"]'
            if lines[hit].split("#")[0].rstrip() != new: lines[hit] = new; changed.append(hit)
    elif "runtime" in keys: fail("the service uses 'runtime:'; add NVIDIA_DRIVER_CAPABILITIES=all and NVIDIA_VISIBLE_DEVICES=all by hand")
    else:
        s = lambda n: " " * (child + step * n)
        which = f'  device_ids: ["{pin}"]' if pin else "  count: all"
        tail.extend([s(0) + "deploy:", s(1) + "resources:", s(2) + "reservations:", s(3) + "devices:",
                     s(4) + "- driver: nvidia", s(4) + which, s(4) + "  capabilities: [gpu, compute, utility, video]"])
else:
    ensure_list("group_add", [f'"{g}"  # {note}' for g, note in gid_notes], lambda items, w: w.split("#")[0].strip().strip('"') in items)
    whole = lambda x: re.match(r"/dev/dri/?(:|$)", x)
    if "devices" not in keys:
        ensure_list("devices", ["/dev/dri:/dev/dri"], lambda items, w: False)
    elif not any(whole(x) for x in block("devices")[0]):
        # The file lists single devices: add the chosen GPU's, if missing.
        want = [f"{d}:{d}" for d in (os.environ["RENDER"], os.environ["CARD"]) if d]
        ensure_list("devices", want, lambda items, w: any(x.split(":")[0] == w.split(":")[0] for x in items))
if os.environ["MOD"]: ensure_mod(os.environ["MOD"], os.environ["MOD_VALUE"] or os.environ["MOD"])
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

# verify_in_container -> 0 if Jellyfin's ffmpeg inside the real container can
# open the GPU (as the user Jellyfin runs as, so group permissions count).
verify_in_container() {
    local user=() test_cmd
    if [ "$GPU_VENDOR" = nvidia ]; then
        local c=h264; [[ ",$GPU_ENC," == *,h264,* ]] || c="${GPU_ENC%%,*}"
        if [ -n "$c" ]; then
            test_cmd="/usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -v error -f lavfi -i testsrc2=s=320x240:r=25:d=0.2 -c:v ${c}_nvenc -f null -"
        else
            test_cmd="/usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -v error -init_hw_device cuda=cu -f lavfi -i nullsrc=s=64x64:d=0.1 -f null -"
        fi
    else
        # linuxserver images run Jellyfin as "abc"; others as the image's USER.
        if docker exec "$CONTAINER" id abc >/dev/null 2>&1; then user=(-u abc)
        elif [ -n "$C_USER" ]; then user=(-u "$C_USER"); fi
        test_cmd="/usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -v error -init_hw_device vaapi=va:$GPU_RENDER -f lavfi -i nullsrc=s=64x64:d=0.1 -f null -"
    fi
    JF_USER_ARGS=("${user[@]}")
    VERIFY_OUT=$(timeout 120 docker exec "${user[@]}" "$CONTAINER" sh -c "$test_cmd" 2>&1)
}
JF_USER_ARGS=()
# The temporary test container skips the image's startup scripts, so add-ons
# installed at startup (linuxserver's DOCKER_MODS, e.g. jellyfin-opencl-intel)
# are missing there. OpenCL is therefore also checked in the real container.
opencl_in_container() {
    timeout 120 docker exec "${JF_USER_ARGS[@]}" "$CONTAINER" /usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -v error \
        -init_hw_device vaapi=va:"$GPU_RENDER" -init_hw_device opencl=ocl@va -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1
}

# gpu_in_container -> 0 if the container is given the chosen GPU: all of
# /dev/dri or the chosen render node (Intel/AMD); for NVIDIA with several
# cards, exactly the chosen card.
gpu_in_container() {
    if [ "$GPU_VENDOR" = nvidia ]; then
        [ "$C_NVIDIA" = 1 ] || return 1
        [ -n "$NV_PIN" ] || return 0
        local pinned=${C_NV_IDS:-$C_NV_ENVDEV}
        [ "$pinned" = "$GPU_NV_UUID" ] || [ "$pinned" = "${GPU_ID#nvidia}" ]
    else
        [[ ",$C_DRI_PATHS," =~ ,(/dev/dri/?|privileged|$GPU_RENDER), ]]
    fi
}
step 4 "Giving Jellyfin access to the GPU"
NEED_RESTART=0; MOD_ADDED=0
if [ "$MODE" = docker ]; then
if gpu_in_container; then HAS_GPU=1; else HAS_GPU=0; fi
# Full HDR tone mapping (HLG, Dolby Vision) needs OpenCL. linuxserver's image
# leaves Intel's OpenCL runtime out and offers it as a mod, installed when the
# container starts. It is added in the same compose edit as the GPU lines, or
# on its own when the GPU is already set up. (The test container skips the
# startup scripts, so a mod that is already set is checked further down.)
OPENCL_MOD="linuxserver/mods:jellyfin-opencl-intel"
WANT_MOD=0
[ "$GPU_VENDOR" = intel ] && [ "$GPU_TONEMAP" != 1 ] && [[ "$JELLYFIN_IMAGE" == *linuxserver/jellyfin* ]] \
    && [[ "$C_MODS" != *jellyfin-opencl-intel* ]] && WANT_MOD=1
GPU_CHANGED=0
if [ "$HAS_GPU" = 1 ]; then ok "The container already has access to the GPU."
elif [ "$GPU_VENDOR" = nvidia ] && [ "$C_NVIDIA" = 1 ]; then say "The Jellyfin container is given NVIDIA cards, but not only the chosen one ($GPU_ID)."
else say "The Jellyfin container can't see the chosen GPU yet."; fi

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
        say "In the TrueNAS UI go to Apps > Jellyfin > Edit > GPU Configuration, select your GPU, save, then run this script again."
        exit 1
    fi
    manual_exit "$WHY"
fi
[ -n "$WHY" ] && WANT_MOD=0   # the summary explains how to add it by hand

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
MOD_ADDED=0
if [ "$HAS_GPU" = 0 ] || [ "$WANT_MOD" = 1 ]; then
    # Next to the real file, not in /tmp: Docker installed as a snap (Ubuntu)
    # can't read the host's /tmp. Removed on exit.
    PATCHED="$(dirname "$TARGET")/.$(basename "$TARGET").jellyfin-hw-transcoding.tmp"
    MOD_ARG=""; MOD_VALUE_ARG=""
    if [ "$WANT_MOD" = 1 ]; then MOD_ARG="$OPENCL_MOD"; MOD_VALUE_ARG="${C_MODS:+$C_MODS|}$OPENCL_MOD"; fi
    reason=$(PASSTHROUGH=$(( 1 - HAS_GPU )) MOD="$MOD_ARG" MOD_VALUE="$MOD_VALUE_ARG" patch_compose "$TARGET" "$C_SERVICE" "$PATCHED" 2>&1); rc=$?
    case $rc in
        0) ;;
        1) rm -f "$PATCHED"; PATCHED="" ;;   # already in the file: the container just was not recreated since
        *) rm -f "$PATCHED"; PATCHED=""
           [ "$HAS_GPU" = 0 ] && manual_exit "The compose file couldn't be updated automatically ($reason)."
           note "The tone mapping add-on couldn't be added to the compose file automatically ($reason). The summary shows the line to add by hand."
           WANT_MOD=0 ;;
    esac
fi
if [ "$HAS_GPU" = 0 ] || [ "$WANT_MOD" = 1 ]; then
    if [ -n "$PATCHED" ]; then
        if [ "$HAS_GPU" = 1 ]; then
            say "For full HDR tone mapping, one line can be added to ${B}$TARGET${N}:"
        else
            say "These lines will be added to ${B}$TARGET${N}:"
        fi
        echo ""
        diff "$TARGET" "$PATCHED" | sed -n 's/^> //p' | sed "s/^/    ${G}+ /; s/\$/${N}/"
        echo ""
        [ "$WANT_MOD" = 1 ] && detail "The DOCKER_MODS line adds Intel's OpenCL runtime (a linuxserver add-on), so HLG and Dolby Vision HDR videos are tone mapped too, not only HDR10. Jellyfin's first start takes a minute longer while it installs."
        compose_args "$PATCHED"
        "${COMPOSE[@]}" "${COMPOSE_ARGS[@]}" config -q 2>"$WORK_DIR/config.err" \
            || manual_exit "The updated compose file didn't pass Docker Compose's check: $(head -3 "$WORK_DIR/config.err" | tr '\n' ' ')"
        if [ "$HAS_GPU" = 1 ]; then
            QUESTION="Add this line and recreate the Jellyfin container? Jellyfin restarts, and anything playing will stop. A backup of the compose file is kept."
        else
            QUESTION="Add these lines and recreate the Jellyfin container? Jellyfin restarts, and anything playing will stop. A backup of the compose file is kept."
        fi
    else
        say "$TARGET already has these settings; the container just hasn't been recreated since."
        QUESTION="Recreate the Jellyfin container now? Jellyfin restarts, and anything playing will stop."
    fi
    RECREATE=1
    if ! confirm "$QUESTION"; then
        [ "$HAS_GPU" = 0 ] && manual_exit "Okay, nothing was changed."
        echo ""; say "Okay, skipping full HDR tone mapping."
        rm -f "$PATCHED"; PATCHED=""; RECREATE=0; WANT_MOD=0
    fi
    if [ "$RECREATE" = 1 ]; then
        if [ -n "$PATCHED" ]; then
            BACKUP="$TARGET.bak-$(date +%Y%m%d-%H%M%S)"
            cp -p "$TARGET" "$BACKUP"
            cat "$PATCHED" > "$TARGET"   # cat > keeps the file's owner and mode
            ok "Compose file updated."
            detail "Backup: $BACKUP"
        fi
        compose_args "$TARGET"
        since=$(date +%s)
        say "Recreating the container..."
        "${COMPOSE[@]}" "${COMPOSE_ARGS[@]}" up -d --no-deps "$C_SERVICE" >"$WORK_DIR/up.log" 2>&1 \
            || { [ -n "${BACKUP:-}" ] && cat "$BACKUP" > "$TARGET"; cat "$WORK_DIR/up.log" >&2; die "Docker Compose couldn't recreate the container. ${BACKUP:+The compose file was put back as it was. }Start Jellyfin again with: ${COMPOSE[*]} -p $C_PROJECT up -d $C_SERVICE"; }
        # The container may have a new name if compose names it; find it by its labels.
        newname=$(docker ps --filter "label=com.docker.compose.project=$C_PROJECT" --filter "label=com.docker.compose.service=$C_SERVICE" --format '{{.Names}}' | head -1)
        [ -n "$newname" ] && CONTAINER="$newname"
        inspect_container
        if [ "$HAS_GPU" = 0 ]; then ok "Container recreated with access to the GPU."; else ok "Container recreated."; fi
        GPU_CHANGED=1   # the GPU lines or the OpenCL add-on were applied
        if [ "$WANT_MOD" = 1 ]; then
            MOD_ADDED=1
            # The mod installs before Jellyfin starts; OpenCL is checked once it has.
            wait_for "the OpenCL add-on to install and Jellyfin to start" 300 bash -c "docker logs --since $since $(printf '%q' "$CONTAINER") 2>&1 | grep -q 'Startup complete'" \
                || warn "Jellyfin hasn't finished starting yet; the OpenCL check below may fail until it has."
        fi
    fi
fi
[ "$C_STATE" = running ] || { docker start "$CONTAINER" >/dev/null && inspect_container; }
[ "$C_STATE" = running ] || die "'$CONTAINER' isn't running ($C_STATE). Start it, then run this script again."

if verify_in_container; then
    ok "Checked from inside the container: Jellyfin can use the GPU."
    if [ -n "$NV_PIN" ]; then
        seen=$(timeout 60 docker exec "$CONTAINER" nvidia-smi --query-gpu=uuid --format=csv,noheader 2>/dev/null | tr -d ' ' | paste -sd, -)
        if [ "$seen" = "$NV_PIN" ]; then ok "Jellyfin sees only the chosen card ($GPU_ID)."
        elif [ -n "$seen" ]; then warn "Jellyfin sees these NVIDIA cards: $seen, not only the chosen one ($NV_PIN). It uses the first one it sees."
        else detail "(Couldn't list the cards inside the container to confirm which one Jellyfin sees.)"; fi
    fi
else
    detail "Error: $(printf '%s' "$VERIFY_OUT" | tail -2 | tr '\n' ' ')"
    if [ "$GPU_VENDOR" = nvidia ]; then
        manual_exit "The GPU is passed through, but NVENC doesn't work inside '$CONTAINER'. Usually the container is missing the 'video' capability: set NVIDIA_DRIVER_CAPABILITIES=all in its environment."
    else
        manual_exit "The GPU is passed through, but Jellyfin isn't allowed to open $GPU_RENDER inside '$CONTAINER'. It needs to be in the group(s) that own the device (GID $GIDS)."
    fi
fi
if [ "$GPU_VENDOR" != nvidia ] && [ "$GPU_TONEMAP" != 1 ]; then
    if opencl_in_container; then
        GPU_TONEMAP=1
        if [ "$MOD_ADDED" = 1 ]; then ok "The OpenCL add-on is installed: full HDR tone mapping is available."
        else ok "OpenCL works inside the container, so full HDR tone mapping is available too."; fi
    elif [ "$MOD_ADDED" = 1 ]; then
        warn "The OpenCL add-on was added, but OpenCL doesn't work in the container yet. Jellyfin is set up without full tone mapping for now; the summary says what to check."
    fi
fi

else
# ── Installed Jellyfin: the jellyfin user needs the GPU's groups ────────────
# A service has no compose file: for Intel/AMD, Jellyfin's user must be in
# the groups that own the render and card nodes; NVIDIA's device nodes are
# open to every user. With several NVIDIA cards, a systemd drop-in sets
# CUDA_VISIBLE_DEVICES so Jellyfin (which uses the first card it sees) gets
# the chosen one. Then Jellyfin's ffmpeg is run as that user to check.
GPU_CHANGED=0
native_run() { timeout 120 runuser -u "$N_USER" -- env ${NV_PIN:+CUDA_VISIBLE_DEVICES=$NV_PIN} "$@" </dev/null; }
if [ "$GPU_VENDOR" = nvidia ]; then
    if [ -z "$NV_PIN" ]; then
        ok "NVIDIA cards need no extra access for a service; the driver handles it."
    elif [ "$C_NV_ENVDEV" = "$NV_PIN" ]; then
        ok "The jellyfin service already uses only the chosen card ($GPU_ID)."
    else
        DROPIN=/etc/systemd/system/jellyfin.service.d/hw-transcoding.conf
        say "Jellyfin uses the first NVIDIA card it sees. To make it use $GPU_ID, the jellyfin service gets CUDA_VISIBLE_DEVICES=$NV_PIN, in a small systemd file: $DROPIN"
        if confirm "Add it? Jellyfin restarts at the end, and anything playing will stop."; then
            mkdir -p "$(dirname "$DROPIN")"
            printf '# Added by jellyfin-hw-transcoding.sh: the NVIDIA card Jellyfin transcodes on.\n[Service]\nEnvironment=CUDA_VISIBLE_DEVICES=%s\n' "$NV_PIN" > "$DROPIN"
            systemctl daemon-reload
            ok "The jellyfin service now uses only $GPU_ID."
            NEED_RESTART=1; GPU_CHANGED=1
        else
            todo "Jellyfin may transcode on another NVIDIA card. To pin it to $GPU_ID: put 'Environment=CUDA_VISIBLE_DEVICES=$NV_PIN' under [Service] in $DROPIN, then run: systemctl daemon-reload && systemctl restart jellyfin"
        fi
    fi
else
    # Groups that own the chosen GPU's devices, unless the device is open to everyone.
    user_gids=" $(id -G "$N_USER" 2>/dev/null) "
    missing=(); names=()
    for node in "$GPU_RENDER" "$CARD_NODE"; do
        [ -n "$node" ] && [ -e "$node" ] || continue
        [ "$(( 0$(stat -c '%a' "$node") & 6 ))" -eq 6 ] && continue
        gid=$(stat -c '%g' "$node")
        [[ "$user_gids" == *" $gid "* ]] && continue
        [[ " ${missing[*]} " == *" $gid "* ]] && continue
        missing+=("$gid")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        ok "The $N_USER user is already allowed to use $GPU_RENDER."
    elif [ "$IN_LXC" = 1 ] && [[ " ${missing[*]} " == *" 65534 "* ]]; then
        warn "$GPU_RENDER belongs to 'nobody' inside this LXC, so no group can open it. That happens when an unprivileged LXC gets the device without a group."
        say "On Proxmox: select the LXC, then Resources, edit the Device Passthrough for $GPU_RENDER and set its GID to the render group's GID inside the LXC ($(getent group render | cut -d: -f3 || echo 'see: getent group render')). Restart the LXC and run this script again."
        exit 1
    else
        for gid in "${missing[@]}"; do gname=$(getent group "$gid" | cut -d: -f1); names+=("${gname:-$gid}"); done
        say "The $N_USER user isn't in the group(s) that own $GPU_RENDER: $(for i in "${!missing[@]}"; do printf '%s%s (%s)' "$([ "$i" -gt 0 ] && echo ', ')" "${names[$i]}" "${missing[$i]}"; done)."
        GROUP_LIST=$(IFS=,; echo "${names[*]}")
        if confirm "Add the $N_USER user to $GROUP_LIST? Jellyfin restarts at the end so it picks up the new groups, and anything playing will stop."; then
            usermod -aG "$GROUP_LIST" "$N_USER" || die "Couldn't add $N_USER to $GROUP_LIST. Run: usermod -aG $GROUP_LIST $N_USER"
            ok "$N_USER is now in $GROUP_LIST."
            NEED_RESTART=1; GPU_CHANGED=1
        else
            echo ""
            say "Okay. To do it by hand: usermod -aG $GROUP_LIST $N_USER && systemctl restart jellyfin. Then run this script again to finish the setup."
            exit 1
        fi
    fi
fi
# Check: Jellyfin's ffmpeg, run as the jellyfin user (with any new groups),
# can open the GPU.
if [ "$GPU_VENDOR" = nvidia ]; then
    c=h264; [[ ",$GPU_ENC," == *,h264,* ]] || c="${GPU_ENC%%,*}"
    if [ -n "$c" ]; then check=("$N_FFMPEG" -nostdin -v error -f lavfi -i testsrc2=s=320x240:r=25:d=0.2 -c:v "${c}_nvenc" -f null -)
    else check=("$N_FFMPEG" -nostdin -v error -init_hw_device cuda=cu -f lavfi -i nullsrc=s=64x64:d=0.1 -f null -); fi
else
    check=("$N_FFMPEG" -nostdin -v error -init_hw_device "vaapi=va:$GPU_RENDER" -f lavfi -i nullsrc=s=64x64:d=0.1 -f null -)
fi
if VERIFY_OUT=$(native_run "${check[@]}" 2>&1); then
    ok "Checked as the $N_USER user: Jellyfin's ffmpeg can use the GPU."
else
    verify_rc=$?
    detail "Error: $(printf '%s' "$VERIFY_OUT" | tail -2 | tr '\n' ' ')"
    if [ "$verify_rc" = 124 ]; then
        die "Jellyfin's ffmpeg didn't finish within 2 minutes when run as the $N_USER user, so it hung rather than being refused the GPU. Try running it by hand to see where it stops: runuser -u $N_USER -- ${check[*]}"
    elif [ "$GPU_VENDOR" = nvidia ]; then
        die "Jellyfin's ffmpeg can't use the NVIDIA card as the $N_USER user. Check that the NVIDIA driver works (nvidia-smi) and that /dev/nvidia* are readable by everyone."
    else
        die "Jellyfin's ffmpeg can't open $GPU_RENDER as the $N_USER user. Check its groups (id $N_USER) against the device's group (ls -l $GPU_RENDER)."
    fi
fi
fi   # MODE

# ── 5. Transcoding settings ─────────────────────────────────────────────────
# Dashboard > Playback > Transcoding is stored in encoding.xml in Jellyfin's
# config directory ($JELLYFIN_CONFIG_DIR: /config/config in the official
# image, /config in linuxserver's). The file is edited on the host through the
# container's volume while Jellyfin is stopped (a running Jellyfin would
# overwrite it), changing only the hardware fields.
step 5 "Updating Jellyfin's transcoding settings"
settings_by_hand() {
    onoff() { [[ ",$GPU_ENC," == *,$1,* ]] && echo on || echo off; }
    echo ""
    warn "$1"
    echo ""
    say "You can set these by hand in Jellyfin under Dashboard > Playback > Transcoding:"
    printf '    %-26s %s\n' "Hardware acceleration" "$(accel_name "$GPU_ACCEL")"
    [ -n "$GPU_RENDER" ] && printf '    %-26s %s\n' "Device" "$GPU_RENDER"
    printf '    %-26s %s\n' "Hardware decoding" "$(decode_summary)"
    printf '    %-26s %s\n' "Hardware encoding" "$(onoff h264)"
    printf '    %-26s %s\n' "Allow HEVC encoding" "$(onoff hevc)"
    printf '    %-26s %s\n' "Allow AV1 encoding" "$(onoff av1)"
    [ "$GPU_VPP" = 1 ] && printf '    %-26s %s\n' "Enable VPP tone mapping" "on"
    printf '    %-26s %s\n' "Enable tone mapping" "$([ "$GPU_TONEMAP" = 1 ] && echo on || echo off)"
    exit 1
}
if [ "$MODE" = native ]; then
    [ -n "$CFG_HOST" ] || settings_by_hand "Couldn't find Jellyfin's settings folder (with system.xml) in ${N_CFGDIR:+$N_CFGDIR, }/etc/jellyfin or /var/lib/jellyfin."
else
CFG_IN=""
for d in ${C_CFGDIR:+"$C_CFGDIR"} /config/config /config; do
    docker exec "$CONTAINER" test -f "$d/system.xml" 2>/dev/null && { CFG_IN="$d"; break; }
done
[ -n "$CFG_IN" ] || settings_by_hand "Couldn't find Jellyfin's config folder inside '$CONTAINER'."
# Host path of that directory, from the container's mounts (longest match).
CFG_HOST=$(CFG_IN="$CFG_IN" python3 -c '
import json, os, sys
d = os.environ["CFG_IN"].rstrip("/")
best = None
for m in json.loads(sys.argv[1]):
    dst = m["dst"].rstrip("/")
    if m["src"] and (d == dst or d.startswith(dst + "/")) and (best is None or len(dst) > len(best["dst"].rstrip("/"))):
        best = m
if best:
    print(best["src"].rstrip("/") + d[len(best["dst"].rstrip("/")):])' "$C_MOUNTS")
[ -n "$CFG_HOST" ] && [ -f "$CFG_HOST/system.xml" ] \
    || settings_by_hand "Jellyfin's config folder ($CFG_IN) isn't on a volume this script can reach."
fi
ENC_FILE="$CFG_HOST/encoding.xml"
detail "Settings file: $ENC_FILE"

# edit_encoding <in-file (may be missing)> <out-file> -> prints "now" and
# "new" summaries; exit 1 when nothing would change.
edit_encoding() {
    ACCEL="$GPU_ACCEL" VENDOR="$GPU_VENDOR" RENDER="$GPU_RENDER" DEC="$GPU_DEC" ENC="$GPU_ENC" LP="$GPU_LP" \
    HEVC10="$GPU_HEVC10" VP9_10="$GPU_VP9_10" REXT10="$GPU_REXT10" REXT12="$GPU_REXT12" TONEMAP="$GPU_TONEMAP" VPP="$GPU_VPP" \
    python3 - "$@" <<'PY'
import os, sys, xml.etree.ElementTree as ET
src, out = sys.argv[1:3]
XSI, XSD = "http://www.w3.org/2001/XMLSchema-instance", "http://www.w3.org/2001/XMLSchema"
ET.register_namespace("xsi", XSI); ET.register_namespace("xsd", XSD)
if os.path.exists(src) and os.path.getsize(src) > 0:
    try:
        root = ET.parse(src).getroot()
    except ET.ParseError as ex:
        print(f"{src} is not valid XML ({ex})", file=sys.stderr); sys.exit(2)
    if root.tag != "EncodingOptions":
        print(f"{src} has root <{root.tag}>, not <EncodingOptions>", file=sys.stderr); sys.exit(2)
else:
    root = ET.Element("EncodingOptions")
def get(name):
    el = root.find(name)
    if el is None: return None
    if len(el): return ",".join(c.text or "" for c in el)
    return el.text
changed = []
def put(name, value):
    text = ",".join(value) if isinstance(value, list) else (("true" if value else "false") if isinstance(value, bool) else value)
    if (get(name) or "") == text and (root.find(name) is not None): return
    changed.append(name)
    el = root.find(name)
    if el is None: el = ET.SubElement(root, name)
    for c in list(el): el.remove(c)
    if isinstance(value, list):
        el.text = None
        for v in value: ET.SubElement(el, "string").text = v
    else:
        el.text = ("true" if value else "false") if isinstance(value, bool) else value
NAMES = {"h264": "H.264", "hevc": "HEVC", "mpeg2video": "MPEG-2", "vc1": "VC-1", "vp8": "VP8", "vp9": "VP9", "av1": "AV1"}
ACCEL = {"qsv": "Intel Quick Sync (QSV)", "vaapi": "VA-API", "nvenc": "NVIDIA NVENC", "amf": "AMD AMF", "none": "None (software only)"}
on = lambda n: (get(n) or "").lower() == "true"
names = lambda xs: ", ".join(NAMES.get(x, x) for x in xs) or "Off"
def rows():
    acc = get("HardwareAccelerationType") or "none"
    hw = acc != "none"
    ten = [label for flag, label in (("EnableDecodingColorDepth10Hevc", "HEVC"), ("EnableDecodingColorDepth10Vp9", "VP9"),
                                     ("EnableDecodingColorDepth10HevcRext", "HEVC RExt 10-bit"), ("EnableDecodingColorDepth12HevcRext", "HEVC RExt 12-bit")) if on(flag)]
    enc = ["h264"] + [c for c, f in (("hevc", "AllowHevcEncoding"), ("av1", "AllowAv1Encoding")) if on(f)] if on("EnableHardwareEncoding") else []
    lp = [c for c, f in (("h264", "EnableIntelLowPowerH264HwEncoder"), ("hevc", "EnableIntelLowPowerHevcHwEncoder")) if on(f)]
    full, vpp = on("EnableTonemapping"), on("EnableVppTonemapping")
    tm = "Full, with Intel's driver for HDR10" if full and vpp else "Full" if full else "HDR10 only (Intel driver)" if vpp else ""
    r = [("Hardware acceleration", ACCEL.get(acc, acc)),
         ("Hardware decoding", names([c for c in (get("HardwareDecodingCodecs") or "").split(",") if c]) if hw else "Off"),
         ("10-bit decoding", (", ".join(ten) or "Off") if hw else "Off"),
         ("Hardware encoding", names(enc) if hw else "Off")]
    if e["VENDOR"] == "intel": r.append(("Low-power encoding", names(lp) if hw else "Off"))
    r.append(("HDR tone mapping", (tm or "Off") if hw else "Off"))
    return r
e = os.environ
dec = [c for c in e["DEC"].split(",") if c]; enc = [c for c in e["ENC"].split(",") if c]; lp = [c for c in e["LP"].split(",") if c]
now = rows()
put("HardwareAccelerationType", e["ACCEL"])
put("HardwareDecodingCodecs", dec)
put("EnableDecodingColorDepth10Hevc", e["HEVC10"] == "1" and "hevc" in dec)
put("EnableDecodingColorDepth10Vp9", e["VP9_10"] == "1" and "vp9" in dec)
put("EnableDecodingColorDepth10HevcRext", e["REXT10"] == "1")
put("EnableDecodingColorDepth12HevcRext", e["REXT12"] == "1")
put("EnableHardwareEncoding", "h264" in enc)
put("AllowHevcEncoding", "hevc" in enc)
put("AllowAv1Encoding", "av1" in enc)
put("EnableTonemapping", e["TONEMAP"] == "1")
put("EnableVppTonemapping", e["VENDOR"] == "intel" and e["VPP"] == "1")
put("PreferSystemNativeHwDecoder", True)
put("EnableEnhancedNvdecDecoder", e["VENDOR"] == "nvidia")
put("EnableIntelLowPowerH264HwEncoder", e["VENDOR"] == "intel" and "h264" in lp)
put("EnableIntelLowPowerHevcHwEncoder", e["VENDOR"] == "intel" and "hevc" in lp)
if e["VENDOR"] in ("intel", "amd"): put("VaapiDevice", e["RENDER"])
if e["VENDOR"] == "intel": put("QsvDevice", e["RENDER"])
for (label, before), (_, after) in zip(now, rows()):
    print(f"{label}\t{before}\t{after}")
if not changed: sys.exit(1)
ET.indent(root, space="  ")
ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
PY
}

NEW_ENC="$WORK_DIR/encoding.xml"
plan=$(edit_encoding "$ENC_FILE" "$NEW_ENC" 2>"$WORK_DIR/enc.err"); rc=$?
[ "$rc" -le 1 ] || settings_by_hand "Jellyfin's settings file couldn't be read: $(cat "$WORK_DIR/enc.err")"
CHANGED=0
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
    ok "Jellyfin is already set up this way, so nothing needs changing."
    if [ "$NEED_RESTART" = 1 ]; then
        # Step 4 changed the service's groups or NVIDIA card: restart to apply.
        since=$(date +%s)
        say "Restarting Jellyfin so it picks up the GPU access from step 4..."
        systemctl restart jellyfin || todo "Couldn't restart the jellyfin service. Run: systemctl restart jellyfin"
        wait_for "Jellyfin to finish starting" 240 srv_started_since "$since" \
            && ok "Jellyfin is back up." \
            || todo "Jellyfin hasn't finished starting after 4 minutes. Check its log with: $SRV_LOG_HINT"
    fi
else
    confirm "Apply these settings? Jellyfin will be stopped for a few seconds while they're saved, and anything playing will stop. A backup of the old settings is kept." \
        || { echo ""; say "Okay, nothing was changed."; exit 0; }
    echo ""
    since=$(date +%s)
    say "Stopping Jellyfin..."
    srv_stop || die "Couldn't stop $SRV_WHAT. Nothing was changed."
    BACKUP=""
    if [ -f "$ENC_FILE" ]; then
        BACKUP="$ENC_FILE.bak-$(date +%Y%m%d-%H%M%S)"
        cp -p "$ENC_FILE" "$BACKUP"
        cat "$NEW_ENC" > "$ENC_FILE"          # cat > keeps the file's mode
    else
        cp "$NEW_ENC" "$ENC_FILE"
        chmod --reference="$CFG_HOST/system.xml" "$ENC_FILE"
    fi
    # Jellyfin writes system.xml itself, so its owner is the user Jellyfin
    # saves as. Giving encoding.xml the same owner keeps Jellyfin able to
    # save its transcoding page (a root-owned file would silently not save).
    chown --reference="$CFG_HOST/system.xml" "$ENC_FILE" && chmod u+rw "$ENC_FILE" \
        || todo "Couldn't give $ENC_FILE the same owner as system.xml. Run: chown --reference=$CFG_HOST/system.xml $ENC_FILE"
    ok "Settings saved."
    [ -n "$BACKUP" ] && detail "Backup of the old settings: $BACKUP"
    say "Starting Jellyfin..."
    if ! srv_start; then
        [ -n "$BACKUP" ] && cat "$BACKUP" > "$ENC_FILE"
        srv_start
        die "Jellyfin didn't start with the new settings, so ${BACKUP:+the old settings were put back and }it was started again."
    fi
    CHANGED=1
    # Jellyfin logs "Startup complete" once it has loaded its configuration;
    # a file it could not read would be reset to defaults, so read it back.
    wait_for "Jellyfin to finish starting" 240 srv_started_since "$since" \
        || todo "Jellyfin hasn't finished starting after 4 minutes. Check its log with: $SRV_LOG_HINT"
    accel_now=$(python3 -c 'import sys, xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).getroot().findtext("HardwareAccelerationType") or "")' "$ENC_FILE" 2>/dev/null)
    if [ "$accel_now" = "$GPU_ACCEL" ]; then
        ok "Jellyfin is back up and using $(accel_name "$GPU_ACCEL")."
    else
        todo "After restarting, Jellyfin's settings show '${accel_now:-unknown}' instead of '$GPU_ACCEL'. Set it in Dashboard > Playback > Transcoding."
    fi
fi

# ── Summary ─────────────────────────────────────────────────────────────────
line="════════════════════════════════════════════════════════════════════"
echo ""
echo "  ${G}${line}${N}"
if [ "$CHANGED" = 1 ] || [ "$GPU_CHANGED" = 1 ]; then
    echo "   ${B}All done! Jellyfin now uses your GPU for transcoding.${N}"
else
    echo "   ${B}All good! Jellyfin was already using your GPU for transcoding.${N}"
fi
echo "  ${G}${line}${N}"
printf '    %-9s %s\n' "GPU" "$GPU_PRETTY"
printf '    %-9s %s\n' "Method" "$(accel_name "$GPU_ACCEL")"
printf '    %-9s %s\n' "Decodes" "$(decode_summary)"
printf '    %-9s %s\n' "Encodes" "$(codec_names "$GPU_ENC")"
printf '    %-9s %s\n' "HDR" "$(gpu_tonemap_summary)"

# Full HDR tone mapping needs OpenCL. linuxserver's image leaves Intel's
# OpenCL runtime out and offers it as a mod (installed at container start).
if [ "$GPU_VENDOR" = intel ] && [ "$GPU_TONEMAP" != 1 ]; then
    echo ""
    echo "  ${B}${Y}💡 Tip: get full HDR tone mapping${N}"
    if [ "$MODE" = native ]; then
        say "Only HDR10 videos are tone mapped right now (by Intel's driver). HLG and Dolby Vision videos will look washed out when transcoded for SDR screens. Intel's OpenCL runtime fixes that. On Debian/Ubuntu, install it with:"
        echo ""
        echo "        ${B}apt install intel-opencl-icd${N}"
        echo ""
        say "Then run this script again. It'll find OpenCL and turn on full tone mapping."
    elif [[ "$JELLYFIN_IMAGE" == *linuxserver/jellyfin* ]]; then
        MOD="linuxserver/mods:jellyfin-opencl-intel"
        if [[ "$C_MODS" == *jellyfin-opencl-intel* ]]; then
            say "The jellyfin-opencl-intel mod is already set, but OpenCL still doesn't work in the container. The mod installs when the container starts: check 'docker logs $CONTAINER' for errors from it, then run this script again."
        else
            say "Right now only HDR10 videos are tone mapped (by Intel's driver). HLG and Dolby Vision videos will look washed out when transcoded for SDR screens. Intel's OpenCL runtime fixes that; linuxserver offers it as an add-on (a \"mod\")."
            echo ""
            if [ -n "$C_MODS" ]; then
                say "Your container already uses DOCKER_MODS, so add it to the end, separated by a | :"
                echo ""
                echo "        ${B}- DOCKER_MODS=$C_MODS|$MOD${N}"
            else
                say "Add this line under ${B}environment:${N} in ${C_FILES:-the Jellyfin compose file}:"
                echo ""
                echo "        ${B}- DOCKER_MODS=$MOD${N}"
            fi
            echo ""
            say "Then recreate the container (in Dockge: Update, or docker compose up -d) and run this script again. It'll find OpenCL and turn on full tone mapping."
        fi
    else
        say "Only HDR10 videos are tone mapped right now. For HLG and Dolby Vision, Jellyfin needs Intel's OpenCL runtime, which this image ($JELLYFIN_IMAGE) doesn't include. The official jellyfin/jellyfin image has it built in."
    fi
elif [ "$GPU_TONEMAP" != 1 ] && [ "$GPU_VPP" != 1 ]; then
    echo ""
    warn "HDR tone mapping isn't available with this GPU and image, so HDR videos will look washed out when transcoded for SDR screens."
fi

if [ "${#TODO_LIST[@]}" -gt 0 ]; then
    echo ""
    echo "  ${B}${Y}Still to do by hand:${N}"
    for item in "${TODO_LIST[@]}"; do _wrap "    • " "$item"; done
fi
echo ""
echo "  ${B}Check that it works:${N}"
say "1. Play a video in Jellyfin and choose a lower quality (for example 720p) in the player."
say "2. Open Dashboard > Activity, or Playback Info in the player: it should say it's transcoding with hardware acceleration."
detail "Your settings are in Dashboard > Playback > Transcoding (reload the page if it was already open)."
echo ""
