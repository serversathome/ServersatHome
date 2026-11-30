#!/usr/bin/env bash
# ============================================================================
# Hardware transcoding for Jellyfin or Emby, set up automatically, for a
# server that is already running in Docker (the GPU step of arr-complete.sh
# on its own, extended to Emby).
#
# Jellyfin: any image named "jellyfin" (linuxserver, official, hotio, ...).
# Emby: emby/embyserver (official) or linuxserver/emby. Emby detects its own
# hardware codecs, so for Emby the script gives the container the GPU and
# switches hardware acceleration on; Emby picks the codecs. Emby only uses
# the GPU with an Emby Premiere subscription.
#
# What it does, in order:
#   1. Finds your Jellyfin container (any image whose name is "jellyfin":
#      linuxserver, the official jellyfin/jellyfin, hotio, ...).
#   2. Detects a GPU (NVIDIA, Intel or AMD, dedicated or integrated).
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
#      encoding.xml while the container is briefly stopped. No Jellyfin
#      login or API key needed; every other setting in the file is kept and
#      a backup is left next to it.
#
# Intel on the linuxserver image: if full HDR tone mapping (OpenCL) is
# missing, the script says how to add linuxserver's jellyfin-opencl-intel mod.
#
# Safe to re-run. Nothing is changed without asking (unless --yes).
# Set NO_COLOR=1 for plain output.
#
# Works on any Linux host that runs Jellyfin in Docker: TrueNAS SCALE,
# Ubuntu, Debian, a Proxmox VM (with the GPU passed through) or a Proxmox
# LXC (with /dev/dri passed in). Needs bash, python3 and Docker.
#
# Run as root on the Docker host (TrueNAS shell, or any Linux Docker host):
#   sudo su -c "wget -O jellyfin-hw-transcoding.sh https://raw.githubusercontent.com/serversathome/ServersatHome/refs/heads/main/jellyfin-hw-transcoding.sh && bash jellyfin-hw-transcoding.sh"
#
# Options:
#   --container NAME   the Jellyfin or Emby container (asked if there are several)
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
command -v docker  >/dev/null 2>&1 || die "Docker isn't installed on this machine. Run this script where your media server's container runs (inside the VM or LXC on Proxmox)."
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

# ── 1. The media server container ───────────────────────────────────────────
# Any container whose image repository is called "jellyfin", "emby" or
# "embyserver" (tag and registry ignored), so Jellyseerr, Jellystat, EmbyStat
# and friends are not offered.
echo ""
echo "${B}Media server hardware transcoding setup${N}"
detail "Finds your GPU and sets Jellyfin or Emby up to use it. Nothing is changed without asking first."

# app_of_image <image> -> jellyfin | emby | (nothing)
app_of_image() {
    python3 -c '
import re, sys
repo = re.sub(r":[^/]*$", "", re.sub(r"@.*$", "", sys.argv[1])).rsplit("/", 1)[-1].lower()
print({"jellyfin": "jellyfin", "emby": "emby", "embyserver": "emby"}.get(repo, ""))' "$1"
}
step 1 "Finding your media server"
if [ -z "$CONTAINER" ]; then
    mapfile -t CANDIDATES < <(docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.State}}' | while IFS=$'\t' read -r n img st; do
        kind=$(app_of_image "$img"); [ -n "$kind" ] && printf '%s\t%s\t%s\t%s\n' "$n" "$img" "$st" "${kind^}"
    done)
    case "${#CANDIDATES[@]}" in
        0) die "No Jellyfin or Emby container found on this host (no container uses an image named jellyfin, emby or embyserver). If yours has a different image, run the script with --container NAME." ;;
        1) CONTAINER="${CANDIDATES[0]%%$'\t'*}" ;;
        *)
            say "There are several media server containers here:"
            for i in "${!CANDIDATES[@]}"; do
                IFS=$'\t' read -r n img st kind <<<"${CANDIDATES[$i]}"
                printf '    %d) %-20s %-9s %s%s%s\n' "$(( i + 1 ))" "$n" "$kind" "$D" "$img, $st" "$N"
            done
            [ "$ASSUME_YES" = 1 ] && die "There are several media server containers; pick one with --container NAME."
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
    "C_CFGDIR": env.get("JELLYFIN_CONFIG_DIR", ""), "C_MOUNTS": json.dumps(mounts),
    "C_MODS": env.get("DOCKER_MODS", ""), "C_GIDLIST": env.get("GIDLIST", ""),
}
for k, v in out.items():
    print(k + "=" + shlex.quote(str(v)))')
    [ -n "$facts" ] || die "Could not read 'docker inspect $CONTAINER'."
    eval "$facts"
}
inspect_container
JELLYFIN_IMAGE="$C_IMAGE"
APP_KIND=$(app_of_image "$C_IMAGE")
if [ -z "$APP_KIND" ]; then
    case "${CONTAINER,,}" in *emby*) APP_KIND=emby ;; *jellyfin*) APP_KIND=jellyfin ;; esac
fi
[ -n "$APP_KIND" ] || die "Couldn't tell whether '$CONTAINER' ($C_IMAGE) is Jellyfin or Emby. This script supports Jellyfin images and the emby/embyserver and linuxserver/emby images."
APP="${APP_KIND^}"
# The official Emby image runs Emby as UID/GID with extra groups from the
# GIDLIST variable; group_add doesn't reach Emby's process there.
EMBY_OFFICIAL=0
[ "$APP_KIND" = emby ] && [[ "$C_IMAGE" != *linuxserver* ]] && EMBY_OFFICIAL=1
# Log line each server prints once it has started and loaded its settings.
if [ "$APP_KIND" = emby ]; then APP_READY="All entry points have started"; else APP_READY="Startup complete"; fi
ok "Found ${B}$APP${N} in container ${B}$CONTAINER${N}$([ "$C_STATE" = running ] || echo " (currently $C_STATE)")"
detail "Image: $JELLYFIN_IMAGE"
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
FF=/usr/lib/jellyfin-ffmpeg/ffmpeg; VI=/usr/lib/jellyfin-ffmpeg/vainfo
[ -x "$FF" ] || { echo "no jellyfin-ffmpeg at $FF in this image"; exit 3; }
[ -x "$VI" ] || VI=$(command -v vainfo)
timeout 60 "$VI" --display drm --device "$RENDER" 2>&1 | sed 's/^/vainfo: /'
QSV=0
timeout 60 "$FF" -v error -init_hw_device vaapi=va:"$RENDER" -init_hw_device qsv=qs@va -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1 && { echo qsv=1; QSV=1; }
timeout 60 "$FF" -v error -init_hw_device vaapi=va:"$RENDER" -init_hw_device opencl=ocl@va -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1 && echo opencl=1
# Real encodes, with the rate control Jellyfin uses (VBR). vainfo lists an
# encoder profile whether or not it works: low-power (VDEnc) encoding on
# older Intel generations needs the i915 HuC firmware, and only an actual
# encode shows whether it is there.
enc_test() {  # enc_test <h264|hevc|av1> <low_power 0|1>
    if [ "$QSV" = 1 ]; then
        timeout 90 "$FF" -v error -init_hw_device vaapi=va:"$RENDER" -init_hw_device qsv=qs@va -filter_hw_device qs \
            -f lavfi -i "testsrc2=s=320x240:r=25:d=0.4" -vf "format=nv12,hwupload=extra_hw_frames=64" \
            -c:v "${1}_qsv" -preset veryfast -low_power "$2" -b:v 2M -maxrate 2M -bufsize 4M -f null - >/dev/null 2>&1
    else
        timeout 90 "$FF" -v error -init_hw_device vaapi=va:"$RENDER" -filter_hw_device va \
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
if timeout 90 "$FF" -v error -y -f lavfi -i "testsrc2=s=320x240:r=25:d=0.4" -pix_fmt yuv420p10le -c:v libx265 \
     -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc \
     -x265-params "log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
     "$T/hdr10.mp4" >/dev/null 2>&1; then
    timeout 60 "$FF" -v error -init_hw_device vaapi=va:"$RENDER" -hwaccel vaapi -hwaccel_device va -hwaccel_output_format vaapi \
        -i "$T/hdr10.mp4" -vf "tonemap_vaapi=format=nv12:p=bt709:t=bt709:m=bt709" -f null - >/dev/null 2>&1 && echo vpp_tonemap=1
else echo vpp_untested=1; fi
rm -rf "$T"; exit 0
EOF
)
PROBE_NVIDIA=$(cat <<'EOF'
set +e
FF=/usr/lib/jellyfin-ffmpeg/ffmpeg; T=$(mktemp -d); cd "$T" || exit 1
[ -x "$FF" ] || { echo "no jellyfin-ffmpeg at $FF in this image"; exit 3; }
SRC="-f lavfi -i testsrc2=s=320x240:r=25:d=0.4"
enc() { timeout 60 "$FF" -v error -y $SRC -c:v "$1" -f null - >/dev/null 2>&1; }
mk()  { local f="$1"; shift; timeout 90 "$FF" -v error -y $SRC "$@" "$f" >/dev/null 2>&1 && [ -s "$f" ]; }
dec() { timeout 60 "$FF" -v error -c:v "$1" -i "$2" -f null - >/dev/null 2>&1; }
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
    say "Running a quick test with Jellyfin's own ffmpeg in a temporary container. This takes a minute or so, and nothing is left behind."
    case "$GPU_VENDOR" in
        nvidia) out=$(timeout 900 docker run --rm -u 0 --gpus all -e NVIDIA_DRIVER_CAPABILITIES=all --entrypoint /bin/bash "$JELLYFIN_IMAGE" -c "$PROBE_NVIDIA" 2>&1) ;;
        *)      out=$(timeout 900 docker run --rm -u 0 --device /dev/dri:/dev/dri -e RENDER="$GPU_RENDER" --entrypoint /bin/bash "$JELLYFIN_IMAGE" -c "$PROBE_VAAPI" 2>&1) ;;
    esac
    rc=$?
    if [ $rc -ne 0 ]; then
        GPU_NOTE="The GPU test couldn't run (exit code $rc): $(printf '%s' "$out" | grep -v '^vainfo:' | tail -2 | tr '\n' ' ')"
        [ "$GPU_VENDOR" = nvidia ] && GPU_NOTE+=" Is the NVIDIA Container Toolkit installed? To fix: $NVIDIA_DRIVER_HINT."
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
if [ "$APP_KIND" = emby ]; then
    # Emby runs its own hardware detection (ffdetect) every time it starts and
    # turns on the codecs it finds, so there is nothing to measure here.
    step 3 "How Emby will use your GPU"
    say "Emby tests your GPU itself each time it starts and picks the best codecs, so this script only needs to give Emby the GPU and switch hardware acceleration on."
    note "Emby only uses the GPU for transcoding with an Emby Premiere subscription. Without one, the settings are saved but Emby keeps transcoding on the CPU."
    GPU_ACCEL="auto"
else
    step 3 "Testing what your GPU can do"
    probe_gpu || die "$GPU_NOTE Nothing was changed."
fi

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
gidlist_has_gpu() {  # 0 if every GPU GID is in the container's GIDLIST
    local g; IFS=, read -ra gs <<<"$GIDS"
    for g in "${gs[@]}"; do [[ ",$C_GIDLIST," == *,$g,* ]] || return 1; done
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
    MOD="${MOD:-}" MOD_VALUE="${MOD_VALUE:-}" EMBY_OFFICIAL="$EMBY_OFFICIAL" GIDLIST_VALUE="$(gidlist_value)" \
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
def ensure_mod(mod, value):
    ensure_joined("DOCKER_MODS", [mod], "|", value)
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
            test_cmd="/usr/lib/jellyfin-ffmpeg/ffmpeg -v error -f lavfi -i testsrc2=s=320x240:r=25:d=0.2 -c:v ${c}_nvenc -f null -"
        else
            test_cmd="/usr/lib/jellyfin-ffmpeg/ffmpeg -v error -init_hw_device cuda=cu -f lavfi -i nullsrc=s=64x64:d=0.1 -f null -"
        fi
    else
        # linuxserver images run Jellyfin as "abc"; others as the image's USER.
        if docker exec "$CONTAINER" id abc >/dev/null 2>&1; then user=(-u abc)
        elif [ -n "$C_USER" ]; then user=(-u "$C_USER"); fi
        test_cmd="/usr/lib/jellyfin-ffmpeg/ffmpeg -v error -init_hw_device vaapi=va:$GPU_RENDER -f lavfi -i nullsrc=s=64x64:d=0.1 -f null -"
    fi
    JF_USER_ARGS=("${user[@]}")
    VERIFY_OUT=$(timeout 120 docker exec "${user[@]}" "$CONTAINER" sh -c "$test_cmd" 2>&1)
}
JF_USER_ARGS=()
# The temporary test container skips the image's startup scripts, so add-ons
# installed at startup (linuxserver's DOCKER_MODS, e.g. jellyfin-opencl-intel)
# are missing there. OpenCL is therefore also checked in the real container.
opencl_in_container() {
    timeout 120 docker exec "${JF_USER_ARGS[@]}" "$CONTAINER" /usr/lib/jellyfin-ffmpeg/ffmpeg -v error \
        -init_hw_device vaapi=va:"$GPU_RENDER" -init_hw_device opencl=ocl@va -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - >/dev/null 2>&1
}

step 4 "Giving $APP access to the GPU"
if [ "$GPU_VENDOR" = nvidia ]; then HAS_GPU=$C_NVIDIA; else HAS_GPU=$C_DRI; fi
# Official Emby image: the device alone isn't enough, GIDLIST needs the groups.
[ "$EMBY_OFFICIAL" = 1 ] && [ "$GPU_VENDOR" != nvidia ] && [ "$HAS_GPU" = 1 ] && ! gidlist_has_gpu && HAS_GPU=0
# Full HDR tone mapping (HLG, Dolby Vision) needs OpenCL. linuxserver's image
# leaves Intel's OpenCL runtime out and offers it as a mod, installed when the
# container starts. It is added in the same compose edit as the GPU lines, or
# on its own when the GPU is already set up. (The test container skips the
# startup scripts, so a mod that is already set is checked further down.)
OPENCL_MOD="linuxserver/mods:jellyfin-opencl-intel"
WANT_MOD=0
[ "$GPU_VENDOR" = intel ] && [ "$GPU_TONEMAP" != 1 ] && [[ "$JELLYFIN_IMAGE" == *linuxserver/jellyfin* ]] \
    && [[ "$C_MODS" != *jellyfin-opencl-intel* ]] && WANT_MOD=1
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
    PATCHED="$(dirname "$TARGET")/.$(basename "$TARGET").hw-transcoding.tmp"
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
        [ "$WANT_MOD" = 1 ] && echo "" && detail "The DOCKER_MODS line adds Intel's OpenCL runtime (a linuxserver add-on), so HLG and Dolby Vision HDR videos are tone mapped too, not only HDR10. Jellyfin's first start takes a minute longer while it installs."
        compose_args "$PATCHED"
        "${COMPOSE[@]}" "${COMPOSE_ARGS[@]}" config -q 2>"$WORK_DIR/config.err" \
            || manual_exit "The updated compose file didn't pass Docker Compose's check: $(head -3 "$WORK_DIR/config.err" | tr '\n' ' ')"
        if [ "$HAS_GPU" = 1 ]; then
            QUESTION="Add this line and recreate the $APP container? $APP restarts, and anything playing will stop. A backup of the compose file is kept."
        else
            QUESTION="Add these lines and recreate the $APP container? $APP restarts, and anything playing will stop. A backup of the compose file is kept."
        fi
    else
        say "$TARGET already has these settings; the container just hasn't been recreated since."
        QUESTION="Recreate the $APP container now? $APP restarts, and anything playing will stop."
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
            || { [ -n "${BACKUP:-}" ] && cat "$BACKUP" > "$TARGET"; cat "$WORK_DIR/up.log" >&2; die "Docker Compose couldn't recreate the container. ${BACKUP:+The compose file was put back as it was. }Start $APP again with: ${COMPOSE[*]} -p $C_PROJECT up -d $C_SERVICE"; }
        # The container may have a new name if compose names it; find it by its labels.
        newname=$(docker ps --filter "label=com.docker.compose.project=$C_PROJECT" --filter "label=com.docker.compose.service=$C_SERVICE" --format '{{.Names}}' | head -1)
        [ -n "$newname" ] && CONTAINER="$newname"
        inspect_container
        if [ "$HAS_GPU" = 0 ]; then ok "Container recreated with access to the GPU."; else ok "Container recreated."; fi
        if [ "$WANT_MOD" = 1 ]; then
            MOD_ADDED=1
            # The mod installs before Jellyfin starts; OpenCL is checked once it has.
            wait_for "the OpenCL add-on to install and Jellyfin to start" 300 bash -c "docker logs --since $since $(printf '%q' "$CONTAINER") 2>&1 | grep -q '$APP_READY'" \
                || warn "Jellyfin hasn't finished starting yet; the OpenCL check below may fail until it has."
        fi
    fi
fi
[ "$C_STATE" = running ] || { docker start "$CONTAINER" >/dev/null && inspect_container; }
[ "$C_STATE" = running ] || die "'$CONTAINER' isn't running ($C_STATE). Start it, then run this script again."

if [ "$APP_KIND" = emby ]; then
    # Emby checks the GPU itself at startup; there may be no shell in its
    # image to test with, so the container's configuration is checked instead.
    if [ "$GPU_VENDOR" = nvidia ]; then gpu_ok=$C_NVIDIA; else gpu_ok=$C_DRI; fi
    [ "$EMBY_OFFICIAL" = 1 ] && [ "$GPU_VENDOR" != nvidia ] && ! gidlist_has_gpu && gpu_ok=0
    if [ "$gpu_ok" = 1 ]; then
        ok "The container is set up with the GPU$([ "$EMBY_OFFICIAL" = 1 ] && [ "$GPU_VENDOR" != nvidia ] && echo " and the right groups in GIDLIST"). Emby detects it when it starts."
    else
        manual_exit "The container still doesn't have the GPU set up after recreating it."
    fi
elif verify_in_container; then
    ok "Checked from inside the container: Jellyfin can use the GPU."
else
    detail "Error: $(printf '%s' "$VERIFY_OUT" | tail -2 | tr '\n' ' ')"
    if [ "$GPU_VENDOR" = nvidia ]; then
        manual_exit "The GPU is passed through, but NVENC doesn't work inside '$CONTAINER'. Usually the container is missing the 'video' capability: set NVIDIA_DRIVER_CAPABILITIES=all in its environment."
    else
        manual_exit "The GPU is passed through, but Jellyfin isn't allowed to open $GPU_RENDER inside '$CONTAINER'. It needs to be in the group(s) that own the device (GID $GIDS)."
    fi
fi
if [ "$APP_KIND" = jellyfin ] && [ "$GPU_VENDOR" != nvidia ] && [ "$GPU_TONEMAP" != 1 ]; then
    if opencl_in_container; then
        GPU_TONEMAP=1
        if [ "$MOD_ADDED" = 1 ]; then ok "The OpenCL add-on is installed: full HDR tone mapping is available."
        else ok "OpenCL works inside the container, so full HDR tone mapping is available too."; fi
    elif [ "$MOD_ADDED" = 1 ]; then
        warn "The OpenCL add-on was added, but OpenCL doesn't work in the container yet. Jellyfin is set up without full tone mapping for now; the summary says what to check."
    fi
fi

# ── 5. Transcoding settings ─────────────────────────────────────────────────
# Both servers keep the transcoding page in encoding.xml in their config
# folder: Jellyfin's $JELLYFIN_CONFIG_DIR (/config/config in the official
# image, /config in linuxserver's), Emby's <programdata>/config (/config/config
# in both Emby images). The folder is found on the host through the
# container's volumes, so nothing has to run inside the container, and the
# file is edited while the server is stopped (a running server would
# overwrite it), changing only the hardware fields.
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
    onoff() { [[ ",$GPU_ENC," == *,$1,* ]] && echo on || echo off; }
    echo ""
    warn "$1"
    echo ""
    if [ "$APP_KIND" = emby ]; then
        say "You can set these by hand in Emby's server settings, under Transcoding:"
        printf '    %-44s %s\n' "Enable hardware acceleration when available" "Yes"
        printf '    %-44s %s\n' "Enable hardware encoding" "on"
        printf '    %-44s %s\n' "HDR tone mapping (Tone Mapping tab)" "hardware"
        exit 1
    fi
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
CFG_HOST=""
for d in ${C_CFGDIR:+"$C_CFGDIR"} /config/config /config; do
    h=$(host_path "$d")
    [ -n "$h" ] && [ -f "$h/system.xml" ] && { CFG_HOST="$h"; break; }
done
[ -n "$CFG_HOST" ] || settings_by_hand "Couldn't find $APP's config folder on a volume this script can reach."
ENC_FILE="$CFG_HOST/encoding.xml"
detail "Settings file: $ENC_FILE"

# edit_encoding <in-file (may be missing)> <out-file> -> prints "now" and
# "new" summaries; exit 1 when nothing would change.
edit_encoding() {
    APP_KIND="$APP_KIND" ACCEL="$GPU_ACCEL" VENDOR="$GPU_VENDOR" RENDER="$GPU_RENDER" DEC="$GPU_DEC" ENC="$GPU_ENC" LP="$GPU_LP" \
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
if e["APP_KIND"] == "emby":
    # Emby: HardwareAccelerationMode 0 = No, 1 = Yes (Emby uses the codecs its
    # own detection found), 2 = Advanced (a hand-picked codec list, kept as is).
    # Tone mapping: EnableHardwareToneMapping on the GPU when supported;
    # EnableSoftwareToneMapping (CPU) is left as the user set it.
    MODES = {"0": "No", "1": "Yes (Emby picks the codecs)", "2": "Advanced (your own codec list)"}
    def emby_rows():
        mode = get("HardwareAccelerationMode") or "0"
        hw_tm, sw_tm = on("EnableHardwareToneMapping"), on("EnableSoftwareToneMapping")
        tm = "GPU, with CPU fallback" if hw_tm and sw_tm else "On the GPU" if hw_tm else "CPU only" if sw_tm else "Off"
        return [("Hardware acceleration", MODES.get(mode, mode)),
                ("Hardware encoding", "On" if on("EnableHardwareEncoding") else "Off"),
                ("HDR tone mapping", tm)]
    now = emby_rows()
    if (get("HardwareAccelerationMode") or "0") != "2": put("HardwareAccelerationMode", "1")
    put("EnableHardwareEncoding", True)
    put("EnableHardwareToneMapping", True)
    for (label, before), (_, after) in zip(now, emby_rows()):
        print(f"{label}\t{before}\t{after}")
    if not changed: sys.exit(1)
    ET.indent(root, space="  ")
    ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
    sys.exit(0)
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
[ "$rc" -le 1 ] || settings_by_hand "$APP's settings file couldn't be read: $(cat "$WORK_DIR/enc.err")"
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
    ok "$APP is already set up this way, so nothing needs changing."
else
    confirm "Apply these settings? $APP will be stopped for a few seconds while they're saved, and anything playing will stop. A backup of the old settings is kept." \
        || { echo ""; say "Okay, nothing was changed."; exit 0; }
    echo ""
    since=$(date +%s)
    say "Stopping $APP..."
    docker stop -t 60 "$CONTAINER" >/dev/null || die "Couldn't stop '$CONTAINER'. Nothing was changed."
    BACKUP=""
    if [ -f "$ENC_FILE" ]; then
        BACKUP="$ENC_FILE.bak-$(date +%Y%m%d-%H%M%S)"
        cp -p "$ENC_FILE" "$BACKUP"
        cat "$NEW_ENC" > "$ENC_FILE"          # cat > keeps the file's owner and mode
    else
        cp "$NEW_ENC" "$ENC_FILE"
        chown --reference="$CFG_HOST/system.xml" "$ENC_FILE"; chmod --reference="$CFG_HOST/system.xml" "$ENC_FILE"
    fi
    ok "Settings saved."
    [ -n "$BACKUP" ] && detail "Backup of the old settings: $BACKUP"
    say "Starting $APP..."
    if ! docker start "$CONTAINER" >/dev/null; then
        [ -n "$BACKUP" ] && cat "$BACKUP" > "$ENC_FILE"
        docker start "$CONTAINER" >/dev/null
        die "$APP didn't start with the new settings, so ${BACKUP:+the old settings were put back and }it was started again."
    fi
    CHANGED=1
    # The server logs $APP_READY once it has loaded its configuration; a file
    # it could not read would be reset to defaults, so read it back.
    wait_for "$APP to finish starting" 240 bash -c "docker logs --since $since $(printf '%q' "$CONTAINER") 2>&1 | grep -q '$APP_READY'" \
        || todo "$APP hasn't finished starting after 4 minutes. Check its log with: docker logs $CONTAINER"
    if [ "$APP_KIND" = emby ]; then
        mode_now=$(python3 -c 'import sys, xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).getroot().findtext("HardwareAccelerationMode") or "")' "$ENC_FILE" 2>/dev/null)
        if [ "$mode_now" = 1 ] || [ "$mode_now" = 2 ]; then
            ok "Emby is back up with hardware acceleration switched on."
        else
            todo "After restarting, Emby's hardware acceleration reads '${mode_now:-unknown}'. Set 'Enable hardware acceleration when available' to Yes in Emby's server settings under Transcoding."
        fi
    else
        accel_now=$(python3 -c 'import sys, xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).getroot().findtext("HardwareAccelerationType") or "")' "$ENC_FILE" 2>/dev/null)
        if [ "$accel_now" = "$GPU_ACCEL" ]; then
            ok "Jellyfin is back up and using $(accel_name "$GPU_ACCEL")."
        else
            todo "After restarting, Jellyfin's settings show '${accel_now:-unknown}' instead of '$GPU_ACCEL'. Set it in Dashboard > Playback > Transcoding."
        fi
    fi
fi

# ── Summary ─────────────────────────────────────────────────────────────────
line="════════════════════════════════════════════════════════════════════"
echo ""
echo "  ${G}${line}${N}"
if [ "$CHANGED" = 1 ]; then
    echo "   ${B}All done! $APP now uses your GPU for transcoding.${N}"
else
    echo "   ${B}All good! $APP was already set up to use your GPU.${N}"
fi
echo "  ${G}${line}${N}"
printf '    %-9s %s\n' "GPU" "$GPU_PRETTY"
printf '    %-9s %s\n' "Method" "$(accel_name "$GPU_ACCEL")"
if [ "$APP_KIND" = emby ]; then
    printf '    %-9s %s\n' "HDR" "Tone mapped on the GPU when it supports it"
    echo ""
    warn "Emby only uses the GPU with an Emby Premiere subscription. Without one, it keeps transcoding on the CPU."
else
    printf '    %-9s %s\n' "Decodes" "$(decode_summary)"
    printf '    %-9s %s\n' "Encodes" "$(codec_names "$GPU_ENC")"
    printf '    %-9s %s\n' "HDR" "$(gpu_tonemap_summary)"
fi

# Full HDR tone mapping needs OpenCL. linuxserver's image leaves Intel's
# OpenCL runtime out and offers it as a mod (installed at container start).
if [ "$APP_KIND" = emby ]; then
    :   # Emby handles tone mapping with its own detection
elif [ "$GPU_VENDOR" = intel ] && [ "$GPU_TONEMAP" != 1 ]; then
    echo ""
    echo "  ${B}${Y}💡 Tip: get full HDR tone mapping${N}"
    if [[ "$JELLYFIN_IMAGE" == *linuxserver/jellyfin* ]]; then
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
say "1. Play a video in $APP and choose a lower quality (for example 720p) in the player."
if [ "$APP_KIND" = emby ]; then
    say "2. Open Emby's dashboard while it plays: the stream's transcoding details should show a hardware codec."
    detail "Your settings are in Emby's server settings under Transcoding (reload the page if it was already open)."
else
    say "2. Open Dashboard > Activity, or Playback Info in the player: it should say it's transcoding with hardware acceleration."
    detail "Your settings are in Dashboard > Playback > Transcoding (reload the page if it was already open)."
fi
echo ""
