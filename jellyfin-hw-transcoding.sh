#!/usr/bin/env bash
# ============================================================================
# Jellyfin hardware transcoding, set up automatically, for a Jellyfin that is
# already running in Docker (the GPU step of arr-complete.sh on its own).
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
#   5. Signs in to Jellyfin (admin login or an API key) and sets
#      Dashboard > Playback > Transcoding to exactly what the GPU can do:
#      acceleration type, device, decode codecs, 10-bit, HEVC/AV1 encode,
#      Intel low-power encoders and HDR tone mapping. Then reads it back.
#
# Safe to re-run. Nothing is changed without asking (unless --yes).
#
# Run as root on the Docker host (TrueNAS shell, or any Linux Docker host):
#   sudo su -c "wget -O jellyfin-hw-transcoding.sh https://raw.githubusercontent.com/serversathome/ServersatHome/refs/heads/main/jellyfin-hw-transcoding.sh && bash jellyfin-hw-transcoding.sh"
#
# Options:
#   --container NAME   the Jellyfin container (asked if there are several)
#   --url URL          Jellyfin's URL from this host (default: found from the
#                      container's published port)
#   --yes              answer yes to every question (non-interactive; needs
#                      JELLYFIN_API_KEY, or JELLYFIN_USER and JELLYFIN_PASS)
# Environment: JELLYFIN_API_KEY, or JELLYFIN_USER + JELLYFIN_PASS, skip the
# sign-in questions.
# ============================================================================

# shellcheck disable=SC2015
set -uo pipefail

# ── Helpers ─────────────────────────────────────────────────────────────────
info() { echo ">>> $*"; }
ok()   { echo "    ✔ $*"; }
warn() { echo "⚠️  $*"; }
die()  { echo "❌ $*" >&2; exit 1; }
declare -a TODO_LIST=()
todo() { TODO_LIST+=("$*"); warn "$*"; }

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

CONTAINER=""; JELLYFIN_URL=""; ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --container) CONTAINER="${2:-}"; shift 2 ;;
        --container=*) CONTAINER="${1#*=}"; shift ;;
        --url) JELLYFIN_URL="${2:-}"; shift 2 ;;
        --url=*) JELLYFIN_URL="${1#*=}"; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        -h|--help) usage ;;
        *) die "Unknown option '$1' (see --help)." ;;
    esac
done
JELLYFIN_URL="${JELLYFIN_URL%/}"

# confirm <question>  -> 0 for yes
confirm() {
    local a
    [ "$ASSUME_YES" = 1 ] && { echo "$1 (yes/no): yes (--yes)"; return 0; }
    read -rp "$1 (yes/no): " a
    [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# wait_for <description> <timeout-seconds> <command...>
wait_for() {
    local what="$1" timeout="$2"; shift 2
    local waited=0
    echo "Waiting for $what (up to ${timeout}s)..." >&2
    until "$@" >/dev/null 2>&1; do
        sleep 5; waited=$(( waited + 5 ))
        if [ "$waited" -ge "$timeout" ]; then warn "Timed out waiting for $what." >&2; return 1; fi
        [ $(( waited % 30 )) -eq 0 ] && echo "    ... still waiting (${waited}s of ${timeout}s)" >&2
    done
    return 0
}

# http <method> <url> [body] [extra curl args...] — body on stdout, status in
# a file (survives $(...)), read with http_code / http_ok.
HTTP_STATUS_FILE=$(mktemp); HTTP_BODY_FILE=$(mktemp); HTTP_ERR_FILE=$(mktemp)
WORK_DIR=$(mktemp -d)
JELLYFIN_TOKEN=""; JF_SESSION=0
cleanup() {
    # A session made from a username/password is signed out again; an API key is left alone.
    if [ "$JF_SESSION" = 1 ] && [ -n "$JELLYFIN_TOKEN" ]; then jf_api POST /Sessions/Logout >/dev/null 2>&1; fi
    rm -rf "$HTTP_STATUS_FILE" "$HTTP_BODY_FILE" "$HTTP_ERR_FILE" "$WORK_DIR"
}
trap cleanup EXIT
http() {
    local method="$1" url="$2" body="${3-}"
    shift $(( $# < 3 ? $# : 3 ))
    local out
    : > "$HTTP_ERR_FILE"
    if [ -n "$body" ]; then
        printf '%s' "$body" > "$HTTP_BODY_FILE"
        out=$(curl -sS -m 60 -X "$method" "$url" --data-binary "@$HTTP_BODY_FILE" "$@" -w $'\n%{http_code}' 2>"$HTTP_ERR_FILE")
    else
        out=$(curl -sS -m 60 -X "$method" "$url" "$@" -w $'\n%{http_code}' 2>"$HTTP_ERR_FILE")
    fi
    printf '%s' "${out##*$'\n'}" > "$HTTP_STATUS_FILE"
    printf '%s' "${out%$'\n'*}"
}
http_code() {
    local code err
    code=$(cat "$HTTP_STATUS_FILE" 2>/dev/null)
    if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then printf '%s' "$code"; return; fi
    err=$(tr -d '\r' < "$HTTP_ERR_FILE" 2>/dev/null | grep -v '^$' | head -1 | cut -c1-160)
    printf 'no response: %s' "${err:-curl produced no output}"
}
http_ok() { [[ "$(cat "$HTTP_STATUS_FILE" 2>/dev/null)" =~ ^2[0-9][0-9]$ ]]; }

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
jbuild() { python3 -c 'import json, os, sys; print(json.dumps(eval(sys.argv[1])))' "$1"; }

JF_AUTH='MediaBrowser Client="jellyfin-hw-transcoding", Device="docker-host", DeviceId="jellyfin-hw-transcoding-script", Version="1.0.0"'
jf_api() {  # jf_api <method> <path> [json] [extra curl args]
    local method="$1" path="$2" body="${3-}"; shift $(( $# < 3 ? $# : 3 ))
    local auth="$JF_AUTH"; [ -n "$JELLYFIN_TOKEN" ] && auth="$JF_AUTH, Token=\"$JELLYFIN_TOKEN\""
    http "$method" "$JELLYFIN_URL$path" "$body" -H "Authorization: $auth" -H 'Content-Type: application/json' "$@"
}

# ── Pre-flight ──────────────────────────────────────────────────────────────
[ "$(id -u)" -eq 0 ] || die "Run this script as root (sudo su)."
command -v docker  >/dev/null 2>&1 || die "docker not found."
command -v python3 >/dev/null 2>&1 || die "python3 not found."
command -v curl    >/dev/null 2>&1 || die "curl not found."
docker info >/dev/null 2>&1 || die "Cannot talk to the Docker daemon (on TrueNAS: enable the Apps service)."

# ── 1. The Jellyfin container ───────────────────────────────────────────────
# Any container whose image repository is called "jellyfin" (tag and
# registry ignored), so Jellyseerr, Jellystat and friends are not offered.
info "Jellyfin container"
if [ -z "$CONTAINER" ]; then
    mapfile -t CANDIDATES < <(docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.State}}' | python3 -c '
import re, sys
for line in sys.stdin:
    name, image, state = line.rstrip("\n").split("\t")
    repo = re.sub(r"@.*$", "", image)
    repo = re.sub(r":[^/]*$", "", repo)
    if repo.rsplit("/", 1)[-1].lower() == "jellyfin":
        print(f"{name}\t{image}\t{state}")')
    case "${#CANDIDATES[@]}" in
        0) die "No Jellyfin container found (no container runs an image named 'jellyfin'). Pass it with --container NAME." ;;
        1) CONTAINER="${CANDIDATES[0]%%$'\t'*}" ;;
        *)
            echo "Several Jellyfin containers found:"
            for i in "${!CANDIDATES[@]}"; do
                IFS=$'\t' read -r n img st <<<"${CANDIDATES[$i]}"
                printf '  %d) %-20s %-45s %s\n' "$(( i + 1 ))" "$n" "$img" "$st"
            done
            [ "$ASSUME_YES" = 1 ] && die "Several Jellyfin containers; pick one with --container NAME."
            while :; do
                read -rp "Which one [1-${#CANDIDATES[@]}]: " pick
                if [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le "${#CANDIDATES[@]}" ]; then
                    CONTAINER="${CANDIDATES[$(( pick - 1 ))]%%$'\t'*}"; break
                fi
            done ;;
    esac
fi
docker inspect "$CONTAINER" >/dev/null 2>&1 || die "No container named '$CONTAINER'."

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
url = ""
if h.get("NetworkMode") == "host":
    url = "http://localhost:8096"
else:
    for b in (ns.get("Ports") or {}).get("8096/tcp") or []:
        ip = b.get("HostIp") or ""
        url = "http://" + ("localhost" if ip in ("", "0.0.0.0", "::") else ("[" + ip + "]" if ":" in ip else ip)) + ":" + b["HostPort"]
        break
    if not url:
        for n in (ns.get("Networks") or {}).values():
            if n.get("IPAddress"):
                url = "http://" + n["IPAddress"] + ":8096"; break
out = {
    "C_IMAGE": cfg.get("Image", ""), "C_STATE": (c.get("State") or {}).get("Status", ""),
    "C_DRI": int(dri), "C_NVIDIA": int(nvidia),
    "C_NV_CAPS": ",".join(nv_caps), "C_NV_ENVCAPS": env.get("NVIDIA_DRIVER_CAPABILITIES", ""),
    "C_GROUPS": ",".join(str(g) for g in (h.get("GroupAdd") or [])), "C_USER": cfg.get("User", ""),
    "C_PROJECT": labels.get("com.docker.compose.project", ""), "C_SERVICE": labels.get("com.docker.compose.service", ""),
    "C_WORKDIR": labels.get("com.docker.compose.project.working_dir", ""),
    "C_FILES": labels.get("com.docker.compose.project.config_files", ""),
    "C_ENVFILES": labels.get("com.docker.compose.project.environment_file", ""),
    "C_URL": url,
}
for k, v in out.items():
    print(k + "=" + shlex.quote(str(v)))')
    [ -n "$facts" ] || die "Could not read 'docker inspect $CONTAINER'."
    eval "$facts"
}
inspect_container
JELLYFIN_IMAGE="$C_IMAGE"
echo "    Container: $CONTAINER ($JELLYFIN_IMAGE, $C_STATE)"
[ -n "$C_PROJECT" ] && echo "    Compose:   project '$C_PROJECT', service '$C_SERVICE' (${C_FILES:-no compose file recorded})"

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
        GPU_NOTE="render node $GPU_RENDER is not a character device; cannot pass it to Jellyfin"
        GPU_VENDOR="none"
    fi
    if [ "$GPU_VENDOR" != "none" ]; then
        dev=$(basename "$(readlink -f "/sys/class/drm/${GPU_RENDER##*/}/device" 2>/dev/null)" 2>/dev/null)
        GPU_NAME=$(lspci -s "$dev" 2>/dev/null | sed 's/^[0-9a-f:.]* [^:]*: //' | head -1)
        [ -z "$GPU_NOTE" ] || GPU_NOTE="an NVIDIA GPU is also present but its driver is not loaded ($NVIDIA_DRIVER_HINT); the ${GPU_VENDOR^^} GPU is used instead"
    fi
}
detect_gpu
info "GPU"
GPU_DRI_NODES=$(find /dev/dri -maxdepth 1 -name 'card*' -o -name 'renderD*' 2>/dev/null | sed 's|.*/||' | sort | tr '\n' ' ')
GPU_DISPLAYS=$(lspci 2>/dev/null | grep -iE 'vga|3d|display' | sed 's/^/      /')
echo "    Checked: nvidia-smi, render nodes under /dev/dri, PCI display adapters"
echo "    /dev/dri: ${GPU_DRI_NODES:-(absent)}"
echo "    Display adapters (lspci):"; echo "${GPU_DISPLAYS:-      (none listed)}"
case "$GPU_VENDOR" in
    none)
        echo "    Result: no usable GPU."
        if [ -n "$GPU_DISPLAYS" ] && ! printf '%s\n' "$GPU_DISPLAYS" | grep -viE '1234:1111|qemu|bochs|virtio|vmware|hyper-v|microsoft corporation|red hat' | grep -q .; then
            echo "    Every display adapter is a virtual one, so this host is a VM and the physical GPU"
            echo "    has not been passed through. Pass it to the VM (PCI passthrough; a renderD* node"
            echo "    then appears under /dev/dri) and re-run this script."
        elif [[ "$GPU_DRI_NODES" == *card* ]]; then
            echo "    A display device exists but no renderD* node: its driver is not loaded or the GPU"
            echo "    has no video engine Jellyfin can use."
        fi
        [ -n "$GPU_NOTE" ] && echo "    $GPU_NOTE"
        echo "    Nothing was changed; Jellyfin keeps its current transcoding settings."
        exit 0 ;;
    nvidia) echo "    Result: NVIDIA ${GPU_NAME:-GPU} (NVENC/NVDEC)${GPU_NOTE:+; note: $GPU_NOTE}" ;;
    *)      echo "    Result: ${GPU_VENDOR^^} ${GPU_NAME:-GPU} via $GPU_RENDER${GPU_NOTE:+; note: $GPU_NOTE}" ;;
esac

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
    if [ "$GPU_TONEMAP" = 1 ] && [ "$GPU_VPP" = 1 ]; then echo "on (OpenCL, plus Intel VPP for HDR10)"
    elif [ "$GPU_TONEMAP" = 1 ]; then echo "on (OpenCL/CUDA)"
    elif [ "$GPU_VPP" = 1 ]; then echo "HDR10 only, via the Intel driver (VPP); no OpenCL runtime in this image, so HLG/Dolby Vision are not tone mapped"
    else echo "off (no OpenCL runtime in this image and no driver tone mapping)"; fi
}
probe_gpu() {
    local out rc
    echo "    Measuring what the $GPU_VENDOR GPU can decode/encode with Jellyfin's ffmpeg in a throwaway"
    echo "    container (docker run --rm $JELLYFIN_IMAGE; nothing stays behind)..."
    case "$GPU_VENDOR" in
        nvidia) out=$(timeout 900 docker run --rm -u 0 --gpus all -e NVIDIA_DRIVER_CAPABILITIES=all --entrypoint /bin/bash "$JELLYFIN_IMAGE" -c "$PROBE_NVIDIA" 2>&1) ;;
        *)      out=$(timeout 900 docker run --rm -u 0 --device /dev/dri:/dev/dri -e RENDER="$GPU_RENDER" --entrypoint /bin/bash "$JELLYFIN_IMAGE" -c "$PROBE_VAAPI" 2>&1) ;;
    esac
    rc=$?
    if [ $rc -ne 0 ]; then
        GPU_NOTE="GPU probe container failed (exit $rc): $(printf '%s' "$out" | grep -v '^vainfo:' | tail -2 | tr '\n' ' ')"
        [ "$GPU_VENDOR" = nvidia ] && GPU_NOTE+=" Is the NVIDIA Container Toolkit installed? ($NVIDIA_DRIVER_HINT)"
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
    for c in dedupe(enc):
        if flags.get("encfail_" + c):
            notes.append(c + " encode is listed by the driver but a test encode failed; hardware " + c + " encoding stays off")
    bad_lp = [c for c in dedupe(lp) if not flags.get("lpok_" + c)]
    if bad_lp:
        notes.append("low-power " + "/".join(bad_lp) + " encoding is listed by the driver but a test encode failed (i915 HuC firmware not loaded?); the normal encoder is used instead")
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
    local note
    while IFS= read -r note; do [ -n "$note" ] && warn "GPU: $note"; done < <(printf '%s' "$parsed" | jpy "'\n'.join(d['notes'])")
    if [ -z "$GPU_DEC" ] && [ -z "$GPU_ENC" ]; then
        GPU_NOTE="The $GPU_VENDOR GPU exposed no decoders or encoders to Jellyfin's ffmpeg${GPU_DRIVER:+ (driver: $GPU_DRIVER)}. Probe output: $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
        return 1
    fi
    case "$GPU_VENDOR" in
        nvidia) GPU_ACCEL="nvenc"; GPU_TONEMAP=1 ;;   # CUDA tone mapping is available wherever NVENC is
        intel)  if [ "$(printf '%s' "$parsed" | jpy "d['qsv']")" = "1" ]; then GPU_ACCEL="qsv"; else GPU_ACCEL="vaapi"; fi
                GPU_TONEMAP=$(printf '%s' "$parsed" | jpy "d['opencl']"); GPU_VPP=$(printf '%s' "$parsed" | jpy "d['vpp']") ;;
        amd)    GPU_ACCEL="vaapi"; GPU_TONEMAP=$(printf '%s' "$parsed" | jpy "d['opencl']") ;;
    esac
    local tenbit=""
    [ "$GPU_HEVC10" = 1 ] && tenbit+=", 10-bit HEVC"
    [ "$GPU_VP9_10" = 1 ] && tenbit+=", 10-bit VP9"
    [ "$GPU_REXT10" = 1 ] && tenbit+=", HEVC RExt 10-bit"
    [ "$GPU_REXT12" = 1 ] && tenbit+=", HEVC RExt 12-bit"
    ok "GPU probe finished. The throwaway container found:"
    [ -n "$GPU_DRIVER" ] && echo "      driver:            $GPU_DRIVER"
    echo "      hardware decode:   ${GPU_DEC:-none}${tenbit}"
    echo "      hardware encode:   ${GPU_ENC:-none}${GPU_LP:+ (Intel low-power: $GPU_LP)}"
    echo "      acceleration:      $GPU_ACCEL"
    echo "      HDR tone mapping:  $(gpu_tonemap_summary)"
}
info "Probing the GPU"
probe_gpu || die "$GPU_NOTE Nothing was changed."

# ── 4. GPU passthrough into the Jellyfin container ─────────────────────────
# Intel / AMD: /dev/dri plus the groups that own the render and card nodes
# (the official image runs Jellyfin as a non-root user that needs them; the
# linuxserver image fixes group membership itself, the group_add is harmless).
# NVIDIA: a GPU device reservation. The capabilities list includes "video",
# which Docker turns into NVIDIA_DRIVER_CAPABILITIES; without it NVENC/NVDEC
# are missing inside the container even though nvidia-smi works.
RENDER_GID=""; VIDEO_GID=""
if [ "$GPU_VENDOR" != nvidia ]; then
    RENDER_GID=$(stat -c '%g' "$GPU_RENDER")
    card_node=$(find "/sys/class/drm/${GPU_RENDER##*/}/device/drm" -maxdepth 1 -name 'card*' 2>/dev/null | head -1)
    VIDEO_GID=$(stat -c '%g' "/dev/dri/${card_node##*/}" 2>/dev/null || echo "$RENDER_GID")
fi
GIDS="$RENDER_GID"; [ -n "$VIDEO_GID" ] && [ "$VIDEO_GID" != "$RENDER_GID" ] && GIDS+=",$VIDEO_GID"

manual_snippet() {
    if [ "$GPU_VENDOR" = nvidia ]; then
        cat <<EOF
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu, compute, utility, video]
EOF
        echo "    (docker run: --gpus 'all,\"capabilities=compute,utility,video\"')"
    else
        echo "    devices:"
        echo "      - /dev/dri:/dev/dri"
        echo "    group_add:"
        local g; IFS=, read -ra g <<<"$GIDS"; for x in "${g[@]}"; do echo "      - \"$x\""; done
        echo "    (docker run: --device /dev/dri:/dev/dri$(for x in "${g[@]}"; do printf ' --group-add %s' "$x"; done))"
    fi
}
manual_exit() {
    echo ""
    warn "$1"
    echo "    Add this to the Jellyfin service and recreate the container:"
    manual_snippet
    echo "    Then re-run this script to set the transcoding options."
    exit 1
}

# patch_compose <file> <service> <out>  ->  0 patched, 1 already there, 2 cannot (reason on stderr)
# A careful text edit rather than a YAML round trip, so comments and layout
# survive: it only appends keys or list items inside the service's block.
patch_compose() {
    MODE="$GPU_VENDOR" GIDS="$GIDS" python3 - "$@" <<'PY'
import os, re, sys
path, svc, out = sys.argv[1:4]
mode, gids = os.environ["MODE"], [g for g in os.environ["GIDS"].split(",") if g]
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
if mode == "nvidia":
    if "deploy" in keys:
        i, _ = keys["deploy"]
        text = "\n".join(lines[i:end])
        if "nvidia" in text or "gpu" in text: sys.exit(1)
        fail("the service already has a 'deploy:' section; add the GPU reservation to it by hand")
    if "runtime" in keys: fail("the service uses 'runtime:'; add NVIDIA_DRIVER_CAPABILITIES=all and NVIDIA_VISIBLE_DEVICES=all by hand")
    s = lambda n: " " * (child + step * n)
    tail.extend([s(0) + "deploy:", s(1) + "resources:", s(2) + "reservations:", s(3) + "devices:",
                 s(4) + "- driver: nvidia", s(4) + "  count: all", s(4) + "  capabilities: [gpu, compute, utility, video]"])
else:
    ensure_list("devices", ["/dev/dri:/dev/dri"], lambda items, w: any(re.match(r"/dev/dri(/|:|$)", x) for x in items))
    ensure_list("group_add", [f'"{g}"' for g in gids], lambda items, w: w.strip('"') in items)
if not inserts and not tail: sys.exit(1)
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
    VERIFY_OUT=$(timeout 120 docker exec "${user[@]}" "$CONTAINER" sh -c "$test_cmd" 2>&1)
}

info "GPU passthrough into '$CONTAINER'"
if [ "$GPU_VENDOR" = nvidia ]; then HAS_GPU=$C_NVIDIA; else HAS_GPU=$C_DRI; fi
if [ "$HAS_GPU" = 1 ]; then
    ok "the container already has the GPU passed through"
else
    echo "    The container does not have the $GPU_VENDOR GPU passed through yet."
    [[ "$C_PROJECT" == ix-* ]] && manual_exit "'$CONTAINER' is a TrueNAS catalog app ($C_PROJECT); its compose file is managed by TrueNAS. Edit the app (Apps > Jellyfin > Edit > GPU Configuration), tick the GPU, save, and re-run this script."
    [ -n "$C_PROJECT" ] || manual_exit "'$CONTAINER' was not started with Docker Compose, so there is no file to edit."
    command -v docker >/dev/null && docker compose version >/dev/null 2>&1 || manual_exit "'docker compose' is not available on this host."
    IFS=, read -ra COMPOSE_FILES <<<"$C_FILES"
    TARGET=""
    for f in "${COMPOSE_FILES[@]}"; do
        [ -f "$f" ] || continue
        grep -qE "^[[:space:]]+[\"']?${C_SERVICE}[\"']?:[[:space:]]*(#.*)?$" "$f" && { TARGET="$f"; break; }
    done
    [ -n "$TARGET" ] || manual_exit "The compose file recorded for '$CONTAINER' (${C_FILES:-none}) is not on this host (a Portainer stack keeps it inside Portainer; edit the stack there)."
    PATCHED="$WORK_DIR/compose.patched"
    reason=$(patch_compose "$TARGET" "$C_SERVICE" "$PATCHED" 2>&1); rc=$?
    case $rc in
        0) ;;
        1) PATCHED="" ;;   # already in the file: the container just was not recreated since
        *) manual_exit "Could not edit $TARGET safely: $reason" ;;
    esac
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
    if [ -n "$PATCHED" ]; then
        echo "    Proposed change to $TARGET:"
        diff -u "$TARGET" "$PATCHED" | tail -n +3 | sed 's/^/      /'
        compose_args "$PATCHED"
        docker compose "${COMPOSE_ARGS[@]}" config -q 2>"$WORK_DIR/config.err" \
            || manual_exit "The edited compose file does not validate: $(head -3 "$WORK_DIR/config.err" | tr '\n' ' ')"
    else
        echo "    $TARGET already has the passthrough; the container only needs recreating."
    fi
    confirm "Apply this and recreate '$CONTAINER' (Jellyfin restarts; playing streams stop)?" \
        || manual_exit "Left unchanged at your request."
    if [ -n "$PATCHED" ]; then
        BACKUP="$TARGET.bak-$(date +%Y%m%d-%H%M%S)"
        cp -p "$TARGET" "$BACKUP"
        cat "$PATCHED" > "$TARGET"   # cat > keeps the file's owner and mode
        ok "compose file updated (previous version: $BACKUP)"
    fi
    compose_args "$TARGET"
    docker compose "${COMPOSE_ARGS[@]}" up -d --no-deps "$C_SERVICE" \
        || { [ -n "${BACKUP:-}" ] && cat "$BACKUP" > "$TARGET"; die "docker compose up failed; ${BACKUP:+the compose file was restored from $BACKUP and }Jellyfin may need starting by hand: docker compose -p $C_PROJECT up -d $C_SERVICE"; }
    # The container may have a new name if compose names it; find it by its labels.
    newname=$(docker ps --filter "label=com.docker.compose.project=$C_PROJECT" --filter "label=com.docker.compose.service=$C_SERVICE" --format '{{.Names}}' | head -1)
    [ -n "$newname" ] && CONTAINER="$newname"
    inspect_container
    ok "'$CONTAINER' recreated with the GPU"
fi
[ "$C_STATE" = running ] || { docker start "$CONTAINER" >/dev/null && inspect_container; }
[ "$C_STATE" = running ] || die "'$CONTAINER' is not running ($C_STATE); start it and re-run."

if verify_in_container; then
    ok "Jellyfin's ffmpeg inside '$CONTAINER' can use the GPU"
else
    echo "    $(printf '%s' "$VERIFY_OUT" | tail -2 | tr '\n' ' ')"
    if [ "$GPU_VENDOR" = nvidia ]; then
        manual_exit "The GPU is passed through but NVENC/CUDA does not work inside '$CONTAINER'. Usually NVIDIA_DRIVER_CAPABILITIES lacks 'video' (set it to 'all' in the container's environment)."
    else
        manual_exit "The GPU is passed through but Jellyfin's user cannot open $GPU_RENDER inside '$CONTAINER' (group permissions; group_add needs GID(s) $GIDS)."
    fi
fi

# ── 5. Sign in to Jellyfin ──────────────────────────────────────────────────
info "Signing in to Jellyfin"
jf_up() { curl -fs -m 5 "$1/System/Info/Public" -o /dev/null; }
if [ -z "$JELLYFIN_URL" ]; then
    JELLYFIN_URL="$C_URL"
    [ -n "$JELLYFIN_URL" ] && wait_for "Jellyfin at $JELLYFIN_URL" 180 jf_up "$JELLYFIN_URL" || JELLYFIN_URL=""
    if [ -z "$JELLYFIN_URL" ]; then
        [ "$ASSUME_YES" = 1 ] && die "Could not reach Jellyfin from this host; pass --url."
        while :; do
            read -rp "Jellyfin URL from this host (e.g. http://localhost:8096): " JELLYFIN_URL
            JELLYFIN_URL="${JELLYFIN_URL%/}"; jf_up "$JELLYFIN_URL" && break
            echo "    No Jellyfin answers at $JELLYFIN_URL/System/Info/Public."
        done
    fi
else
    wait_for "Jellyfin at $JELLYFIN_URL" 180 jf_up "$JELLYFIN_URL" || die "No Jellyfin answers at $JELLYFIN_URL."
fi
pub=$(http GET "$JELLYFIN_URL/System/Info/Public")
echo "    $JELLYFIN_URL: $(printf '%s' "$pub" | jpy "d.get('ServerName','Jellyfin') + ' ' + d.get('Version','')")"
[ "$(printf '%s' "$pub" | jpy "d.get('StartupWizardCompleted')")" = "False" ] \
    && die "Jellyfin's setup wizard has not been completed yet; finish it at $JELLYFIN_URL and re-run."

jf_login() {  # uses JELLYFIN_USER / JELLYFIN_PASS
    local res
    res=$(JELLYFIN_TOKEN="" jf_api POST /Users/AuthenticateByName "$(jbuild '{"Username": os.environ["JELLYFIN_USER"], "Pw": os.environ["JELLYFIN_PASS"]}')")
    http_ok || { warn "Sign-in failed (HTTP $(http_code))."; return 1; }
    [ "$(printf '%s' "$res" | jpy "d['User']['Policy']['IsAdministrator']")" = True ] \
        || { warn "$JELLYFIN_USER is not a Jellyfin administrator."; return 1; }
    JELLYFIN_TOKEN=$(printf '%s' "$res" | jpy "d['AccessToken']"); JF_SESSION=1
}
jf_check_key() {
    JELLYFIN_TOKEN="$JELLYFIN_API_KEY"
    jf_api GET /System/Configuration/encoding >/dev/null
    http_ok || { warn "That API key was refused (HTTP $(http_code))."; JELLYFIN_TOKEN=""; return 1; }
}
export JELLYFIN_USER="${JELLYFIN_USER:-}" JELLYFIN_PASS="${JELLYFIN_PASS:-}"
JELLYFIN_API_KEY="${JELLYFIN_API_KEY:-}"
if [ -n "$JELLYFIN_API_KEY" ]; then jf_check_key || die "JELLYFIN_API_KEY was refused."
elif [ -n "$JELLYFIN_USER" ] && [ -n "$JELLYFIN_PASS" ]; then jf_login || die "Could not sign in as $JELLYFIN_USER."
else
    [ "$ASSUME_YES" = 1 ] && die "--yes needs JELLYFIN_API_KEY, or JELLYFIN_USER and JELLYFIN_PASS, in the environment."
    while [ -z "$JELLYFIN_TOKEN" ]; do
        echo "  1) Admin username and password"
        echo "  2) API key (Jellyfin: Dashboard > API Keys > +)"
        read -rp "How should the script sign in? [1]: " how
        if [ "${how:-1}" = 2 ]; then
            read -rsp "  API key: " JELLYFIN_API_KEY; echo
            jf_check_key || true
        else
            read -rp "  Username: " JELLYFIN_USER
            read -rsp "  Password: " JELLYFIN_PASS; echo
            export JELLYFIN_USER JELLYFIN_PASS
            jf_login || true
        fi
    done
fi
ok "signed in"

# ── 6. Transcoding settings ─────────────────────────────────────────────────
# Jellyfin keeps the whole encoding configuration as one object: read it,
# change only the hardware fields, write it back, read it back.
info "Jellyfin transcoding settings"
cfg=$(jf_api GET /System/Configuration/encoding)
http_ok || die "Could not read the encoding settings (HTTP $(http_code))."
body=$(printf '%s' "$cfg" | ACCEL="$GPU_ACCEL" VENDOR="$GPU_VENDOR" RENDER="$GPU_RENDER" DEC="$GPU_DEC" ENC="$GPU_ENC" LP="$GPU_LP" \
    HEVC10="$GPU_HEVC10" VP9_10="$GPU_VP9_10" REXT10="$GPU_REXT10" REXT12="$GPU_REXT12" TONEMAP="$GPU_TONEMAP" VPP="$GPU_VPP" python3 -c '
import json, os, sys
d = json.load(sys.stdin)
e = os.environ
dec = [c for c in e["DEC"].split(",") if c]; enc = [c for c in e["ENC"].split(",") if c]; lp = [c for c in e["LP"].split(",") if c]
d["HardwareAccelerationType"] = e["ACCEL"]
d["HardwareDecodingCodecs"] = dec
d["EnableDecodingColorDepth10Hevc"] = e["HEVC10"] == "1" and "hevc" in dec
d["EnableDecodingColorDepth10Vp9"] = e["VP9_10"] == "1" and "vp9" in dec
d["EnableDecodingColorDepth10HevcRext"] = e["REXT10"] == "1"
d["EnableDecodingColorDepth12HevcRext"] = e["REXT12"] == "1"
d["EnableHardwareEncoding"] = "h264" in enc
d["AllowHevcEncoding"] = "hevc" in enc
d["AllowAv1Encoding"] = "av1" in enc
d["EnableTonemapping"] = e["TONEMAP"] == "1"
d["EnableVppTonemapping"] = e["VENDOR"] == "intel" and e["VPP"] == "1"
d["PreferSystemNativeHwDecoder"] = True
d["EnableEnhancedNvdecDecoder"] = e["VENDOR"] == "nvidia"
d["EnableIntelLowPowerH264HwEncoder"] = e["VENDOR"] == "intel" and "h264" in lp
d["EnableIntelLowPowerHevcHwEncoder"] = e["VENDOR"] == "intel" and "hevc" in lp
if e["VENDOR"] in ("intel", "amd"):
    d["VaapiDevice"] = e["RENDER"]
if e["VENDOR"] == "intel":
    d["QsvDevice"] = e["RENDER"]
print(json.dumps(d))')
[ -n "$body" ] || die "Could not build the encoding settings from what the server returned."
summarize() { jpy "f\"acceleration={d.get('HardwareAccelerationType')}, device={d.get('QsvDevice') or d.get('VaapiDevice') or '-'}, decode={','.join(d.get('HardwareDecodingCodecs') or []) or '-'}, hw encode={d.get('EnableHardwareEncoding')}, HEVC encode={d.get('AllowHevcEncoding')}, AV1 encode={d.get('AllowAv1Encoding')}, tone mapping={d.get('EnableTonemapping')}, VPP tone mapping={d.get('EnableVppTonemapping')}\""; }
echo "    Now:  $(printf '%s' "$cfg" | summarize)"
echo "    New:  $(printf '%s' "$body" | summarize)"
if [ "$(printf '%s' "$cfg" | summarize)" = "$(printf '%s' "$body" | summarize)" ]; then
    ok "Jellyfin already uses these settings; nothing to change"
else
    confirm "Apply the new transcoding settings?" || { echo "Left unchanged."; exit 0; }
    jf_api POST /System/Configuration/encoding "$body" >/dev/null
    http_ok || die "Saving the encoding settings returned HTTP $(http_code); set $GPU_ACCEL in Dashboard > Playback > Transcoding."
    # The server answers 204 before anything is checked; the read back is the proof.
    readback=$(jf_api GET /System/Configuration/encoding)
    accel_now=$(printf '%s' "$readback" | jpy "d.get('HardwareAccelerationType')")
    if [ "$accel_now" = "$GPU_ACCEL" ]; then
        ok "hardware transcoding set to $GPU_ACCEL (${GPU_NAME:-$GPU_VENDOR})"
        echo "    Jellyfin reports: $(printf '%s' "$readback" | summarize)"
        echo "    (Dashboard > Playback > Transcoding; reload the page if it was already open.)"
    else
        todo "Jellyfin accepted the settings but reads back acceleration '${accel_now:-?}' instead of '$GPU_ACCEL'; set it in Dashboard > Playback > Transcoding."
    fi
fi
if [ "$GPU_TONEMAP" != 1 ] && [ "$GPU_VPP" != 1 ]; then
    warn "No tone mapping is available on this GPU/driver, so HDR video is transcoded without it (colors look washed out on SDR screens)."
elif [ "$GPU_TONEMAP" != 1 ]; then
    echo "    HDR10 is tone mapped by the Intel driver (VPP). The image has no OpenCL runtime, so HLG and Dolby Vision content is transcoded without tone mapping."
fi

# ── Summary ─────────────────────────────────────────────────────────────────
echo ""
echo "═══════════════════════════════════════════════════════════════"
echo " Jellyfin transcoding: $GPU_ACCEL on ${GPU_NAME:-$GPU_VENDOR}"
echo "   decode [${GPU_DEC:-none}], encode [${GPU_ENC:-none}], HDR tone mapping $(gpu_tonemap_summary)"
echo "═══════════════════════════════════════════════════════════════"
if [ "${#TODO_LIST[@]}" -gt 0 ]; then
    echo "  Finish by hand:"
    for item in "${TODO_LIST[@]}"; do echo "   - $item"; done
fi
echo "  Test it: play something and force a lower quality; Dashboard > Activity shows"
echo "  the transcode, and the playback info overlay should say the codec is hardware."
