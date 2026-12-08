#!/usr/bin/env bash
# install_tbsdtv-smart
# Version scheme: YYYY-MM-DD_HHMM (script mtime by default; override with
# TBS_SCRIPT_VERSION). No semantic vNN numbers.
# Changes from the previous dated version:
#   - Multi-distro kernel detection: /lib/modules/$KVER/{build,source} first,
#     then distro-specific fallbacks (Debian/Ubuntu, Fedora/RHEL, Arch,
#     openSUSE, Gentoo). Kernel config is found in /boot, build tree or
#     /proc/config.gz.
#   - Headers come from the DISTRO kernel; only TBS-only headers are added and
#     only TBS-specific fields/enums are patched into distro headers.
#     TBS headers are no longer copied wholesale.
#   - Sparse/partial clone: only TBS driver dirs + include/media + include/uapi
#     are downloaded. Falls back to a normal shallow clone if unsupported.
#   - --kver X (build for another installed kernel), --check (diagnose only),
#     --no-install, --source DIR (use a local snapshot), --no-sparse.
#   - --clean now really removes build objects, not only the header overlay.
#   - Safer install: clears only updates/tbs, install -m 0644, vermagic check.
#   - Fixes a pipefail bug that could abort the script while printing build errors.
#   - Secure Boot: detected with mokutil/efivars. Modules are signed
#     automatically when Secure Boot is enabled (or with --sign-always).
#     A local key can be generated and enrolled via MOK; --sign-key/--sign-cert
#     and --no-sign are available for manual control.
# Changes from v21:
#   - Incremental rebuilds: header overlay is kept between runs and files are
#     copied only when their content changed, so unchanged modules are not rebuilt
#   - --clean forces a full rebuild (wipes header overlay + make clean)
#   - Git update uses shallow fetch + checkout -f instead of pull (no conflicts
#     with locally patched sources)
# Changes from v20:
#   - Adaptive parallel build: -j scaled by CPUs and available RAM (cgroup-aware)
#   - JOBS=N / --jobs N override; safe on 1-core and many-core machines
# Changes from v18:
#   - Kernel headers are matched to the RUNNING kernel (uname -r), not the newest
#   - Non-interactive mode: --yes / no TTY skips pauses and uses default answers
#   - ASCII status frames (fixes mojibake in BUILD OK / PARTIAL BUILD banners)
#   - TBS_PERF patches keep *.perf-orig baselines and are reverted automatically
# Changes from v17/v19:
#   - All messages translated to English
#   - Git output: verbose progress (--progress flag)
#   - Pause after each major step (press Enter to continue)
#   - Removed fallback MISSING_DEFINES hardcoded list
#   - Minimum kernel: 7.0+
set -euo pipefail

# Version = date_HHMM. By default use the script file's mtime, so a saved
# edit automatically gets a new version; set TBS_SCRIPT_VERSION to override.
SCRIPT_VERSION="${TBS_SCRIPT_VERSION:-$(date -r "${BASH_SOURCE[0]}" '+%Y-%m-%d_%H%M' 2>/dev/null || date '+%Y-%m-%d_%H%M')}"

DRY_RUN=0
ASSUME_YES=0
CLEAN=0
CHECK_ONLY=0
NO_INSTALL=0
SPARSE=1
SIGN_ALWAYS=0
NO_SIGN=0
SIGN_KEY_ARG=""
SIGN_CERT_ARG=""
SIGN_DIR="${TBS_SIGN_DIR:-/etc/tbs-module-signing}"
JOBS_ARG=""
KVER_ARG=""
SRC_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --yes|-y)  ASSUME_YES=1 ;;
        --clean)   CLEAN=1 ;;
        --check)   CHECK_ONLY=1 ;;
        --no-install) NO_INSTALL=1 ;;
        --no-sparse)  SPARSE=0 ;;
        --sign-always) SIGN_ALWAYS=1 ;;
        --no-sign)     NO_SIGN=1 ;;
        --sign-key)
            [[ $# -ge 2 ]] || { echo "Missing value for --sign-key" >&2; exit 1; }
            SIGN_KEY_ARG="$2"; shift ;;
        --sign-key=*)  SIGN_KEY_ARG="${1#*=}" ;;
        --sign-cert)
            [[ $# -ge 2 ]] || { echo "Missing value for --sign-cert" >&2; exit 1; }
            SIGN_CERT_ARG="$2"; shift ;;
        --sign-cert=*)  SIGN_CERT_ARG="${1#*=}" ;;
        --jobs)
            [[ $# -ge 2 ]] || { echo "Missing value for --jobs" >&2; exit 1; }
            JOBS_ARG="$2"; shift ;;
        --jobs=*)  JOBS_ARG="${1#*=}" ;;
        --kver)
            [[ $# -ge 2 ]] || { echo "Missing value for --kver" >&2; exit 1; }
            KVER_ARG="$2"; shift ;;
        --kver=*)  KVER_ARG="${1#*=}" ;;
        --source)
            [[ $# -ge 2 ]] || { echo "Missing value for --source" >&2; exit 1; }
            SRC_ARG="$2"; shift ;;
        --source=*)  SRC_ARG="${1#*=}" ;;
        --version|-V)
            echo "install_tbsdtv-smart ${SCRIPT_VERSION}"
            exit 0 ;;
        --help|-h)
            echo "install_tbsdtv-smart ${SCRIPT_VERSION}"
            echo "Usage: $0 [--dry-run] [--yes] [--clean] [--check] [--no-install]"
            echo "          [--jobs N] [--kver VERSION] [--source DIR] [--no-sparse]"
            echo "  --jobs N / JOBS=N  parallel compile jobs (default: auto)"
            echo "  --clean            discard build artifacts and rebuild from scratch"
            echo "  --check            detect kernel/headers/config, then exit"
            echo "  --kver VERSION     build for this kernel instead of uname -r"
            echo "  --source DIR       use this TBS source tree/snapshot instead of git"
            echo "  --no-sparse        keep the full TBS tree (default: sparse checkout)"
            echo "  --no-install       build only, do not install modules"
            echo "  --sign-always      sign modules even when Secure Boot is off"
            echo "  --no-sign          never sign modules (even with Secure Boot on)"
            echo "  --sign-key PATH    module signing private key (PEM)"
            echo "  --sign-cert PATH   module signing certificate (PEM)"
            echo "  --yes              non-interactive; use default answers"
            echo "  --version          print script version (date_HHMM) and exit"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done
if [[ -n "$JOBS_ARG" ]]; then
    JOBS="$JOBS_ARG"
fi
if [[ -n "${JOBS:-}" && ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
    echo "Invalid JOBS value: '$JOBS' (expected a positive integer)" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TBS_REPO="https://github.com/tbsdtv/linux_media.git"
TBS_BRANCH="latest"
SRC="${SRC_ARG:-/usr/src/tbs-drivers}"
KVER="${KVER_ARG:-$(uname -r)}"
KMAJ=${KVER%%.*}
KMIN=${KVER#*.}; KMIN=${KMIN%%.*}

DISTRO=unknown
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO="${ID:-unknown}"
fi

install_hint() {
    case "$DISTRO" in
        debian|ubuntu|linuxmint|pop)
            echo "apt install linux-headers-${KVER} build-essential rsync python3 bc flex bison libelf-dev dwarves" ;;
        fedora|rhel|centos|rocky|almalinux)
            echo "dnf install kernel-devel-${KVER} gcc make rsync python3 bc flex bison elfutils-libelf-devel dwarves" ;;
        arch|manjaro|endeavouros)
            echo "pacman -S linux-headers base-devel rsync python bc flex bison libelf pahole" ;;
        opensuse*|sles|sled)
            echo "zypper install kernel-devel kernel-source gcc make rsync python3 bc flex bison libelf-devel dwarves" ;;
        *)
            echo "install kernel headers/devel for ${KVER}, gcc, make, rsync and python3" ;;
    esac
}

# Resolve the kernel build tree and the header tree for the target kernel.
# Debian/Ubuntu: source -> linux-headers-*-common (full include/media),
#                build  -> linux-headers-*-<flavour> (kbuild)
# Fedora/RHEL:   build  -> /usr/src/kernels/$KVER (full headers)
# Arch:          build  -> /usr/src/linux-headers-$KVER
# openSUSE:      build  -> /usr/src/linux-$KVER-obj/...
detect_kernel_paths() {
    local cand
    KBUILD="$(readlink -f "/lib/modules/${KVER}/build" 2>/dev/null || true)"
    if [[ -z "$KBUILD" || ! -d "$KBUILD" ]]; then
        for cand in "/usr/src/kernels/${KVER}" "/usr/src/linux-headers-${KVER}" \
                    "/usr/src/linux-${KVER}" "/usr/src/linux"; do
            [[ -d "$cand" ]] && { KBUILD="$cand"; break; }
        done
    fi
    [[ -n "$KBUILD" && -d "$KBUILD" ]] || \
        error "Kernel build directory not found for ${KVER}. $(install_hint)"

    KSRC="$(readlink -f "/lib/modules/${KVER}/source" 2>/dev/null || true)"
    if [[ -z "$KSRC" || ! -f "$KSRC/include/media/dvb_frontend.h" ]]; then
        KSRC="$KBUILD"
    fi
    if [[ ! -f "$KSRC/include/media/dvb_frontend.h" ]]; then
        # Last resort: search the usual locations, but only use a tree that
        # actually contains the media headers.
        for cand in /usr/src/linux-headers-* /usr/src/kernels/* /usr/src/linux-*; do
            [[ -f "$cand/include/media/dvb_frontend.h" ]] && { KSRC="$cand"; break; }
        done
    fi
    [[ -f "$KSRC/include/media/dvb_frontend.h" ]] || \
        error "Kernel headers for ${KVER} not found (include/media/dvb_frontend.h). $(install_hint)"
    [[ -f "$KSRC/include/uapi/linux/dvb/frontend.h" ]] || \
        error "Kernel uapi headers for ${KVER} not found (include/uapi/linux/dvb/frontend.h). $(install_hint)"
    KHEADERS_COMMON="$KSRC"   # kept for compatibility with older messages

    H1="$KSRC/include/media/dvb_frontend.h"
    H2="$KSRC/include/uapi/linux/dvb/frontend.h"
}

# Kernel config: used for CONFIG_DVB_* checks and CONFIG_DVB_MMAP detection.
detect_kernel_config() {
    local cand
    KCONFIG=""
    for cand in "/boot/config-${KVER}" "$KBUILD/.config" "/lib/modules/${KVER}/config"; do
        [[ -f "$cand" ]] && { KCONFIG="$cand"; break; }
    done
    if [[ -z "$KCONFIG" && -r /proc/config.gz ]]; then
        KCONFIG=/proc/config.gz
    fi
}

config_get() {
    [[ -n "${KCONFIG:-}" ]] || return 1
    case "$KCONFIG" in
        *.gz) zcat "$KCONFIG" 2>/dev/null ;;
        *)    cat "$KCONFIG" 2>/dev/null ;;
    esac
}

config_has() {
    local line
    [[ -n "${KCONFIG:-}" ]] || return 1
    while IFS= read -r line; do
        [[ "$line" == "$1="* ]] && return 0
    done < <(config_get)
    return 1
}

config_val() {
    [[ -n "${KCONFIG:-}" ]] || { echo ""; return 0; }
    # awk reads the whole file, so no SIGPIPE/pipefail surprise.
    config_get | awk -F= -v key="$1" '$1 == key { print $2; found=1 } END { exit !found }'
}

# Secure Boot detection. mokutil is the reliable path on UEFI; the efivars
# fallback is only used when mokutil is absent.
detect_secure_boot() {
    SB_ENABLED=0
    if command -v mokutil >/dev/null 2>&1; then
        if mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'; then
            SB_ENABLED=1
        fi
        return 0
    fi
    if [[ -d /sys/firmware/efi/efivars ]]; then
        local var val
        var="$(ls /sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null | head -1)"
        if [[ -n "$var" ]]; then
            val="$(od -An -t u1 "$var" 2>/dev/null | awk '{print $NF}')"
            [[ "$val" == "1" ]] && SB_ENABLED=1
        fi
    fi
}

BUILD_DIR="$SCRIPT_DIR/tbs-build-tmp"
INSTALL_DIR="${TBS_INSTALL_DIR:-/lib/modules/${KVER}/updates/tbs}"
UPDATES_DIR="${TBS_UPDATES_DIR:-/lib/modules/${KVER}/updates}"
SIGN_KEY="${SIGN_KEY_ARG:-${TBS_SIGN_KEY:-$SIGN_DIR/MOK.key}}"
SIGN_CERT="${SIGN_CERT_ARG:-${TBS_SIGN_CERT:-$SIGN_DIR/MOK.crt}}"
SIGN_CER="${SIGN_CERT%.*}.cer"
LOG="$SCRIPT_DIR/install_tbsdtv-smart.log"

# Directories needed for the build. Keep in sync with kernel-patches.sh.
TARGET_DIRS=("dvb-core" "dvb-frontends" "tuners" "pci/saa716x" "pci/tbsecp3" "pci/tbsci" "pci/tbsmod" "usb/dvb-usb")
SPARSE_PATHS=("include/media" "include/uapi" "drivers/media/dvb-core" \
    "drivers/media/dvb-frontends" "drivers/media/tuners" \
    "drivers/media/pci/saa716x" "drivers/media/pci/tbsecp3" \
    "drivers/media/pci/tbsci" "drivers/media/pci/tbsmod" \
    "drivers/media/usb/dvb-usb")

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*" | tee -a "$LOG"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*" | tee -a "$LOG"; }
error() { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG"; exit 1; }
step()  { echo -e "\n${CYAN}>>> $*${NC}" | tee -a "$LOG"; }
pi()    { echo -e "${BLUE}[PATCH]${NC} $*" | tee -a "$LOG"; }

detect_kernel_paths
detect_kernel_config
if [[ -n "$SRC_ARG" && ! -d "$SRC" ]]; then
    error "Source directory not found: ${SRC}"
fi

# pause(): never block in non-interactive runs or with --yes
pause() {
    [[ "$ASSUME_YES" -eq 1 ]] && return 0
    [[ -t 0 ]] || return 0
    echo -e "${YELLOW}--- Press Enter to continue ---${NC}"
    read -r || true
}

# confirm "PROMPT" default(y|n) - returns 0 for "yes".
# --yes and non-interactive runs fall back to the default answer.
confirm() {
    local prompt="$1" default="${2:-n}" ans
    if [[ "$ASSUME_YES" -eq 1 ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        [[ "$default" == "y" ]]
        return $?
    fi
    read -rp "$prompt" ans || return 1
    ans="${ans:-$default}"
    [[ "${ans,,}" == "y" ]]
}

# Copy SRC over DST only when the content differs, so a repeated run does not
# touch mtimes and kbuild stays incremental. Preserves SRC mtime (cp -p): an
# unchanged header keeps its old timestamp and does not force a rebuild.
sync_file() {
    local src="$1" dst="$2" desc="$3"
    [[ -f "$src" ]] || { warn "Missing source file for '$desc': $src"; return 0; }
    if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
        pi "  Unchanged: $desc"
        return 0
    fi
    [[ -f "${dst}.orig" ]] || cp -p "$dst" "${dst}.orig" 2>/dev/null || true
    cp -p "$src" "$dst"
    info "  Updated: $desc"
}

# Install a Makefile from stdin, only when its content changed (keeps mtimes
# stable between runs so kbuild does not rebuild everything).
write_makefile() {
    local dst="$1" desc="$2" tmp
    tmp=$(mktemp)
    cat > "$tmp"
    if [[ -f "$dst" ]] && cmp -s "$tmp" "$dst"; then
        rm -f "$tmp"
        info "  Unchanged: $desc"
        return 0
    fi
    [[ -f "${dst}.orig" ]] || cp -p "$dst" "${dst}.orig" 2>/dev/null || true
    mv -f "$tmp" "$dst"
    info "  Updated: $desc"
}

# Back up a header once per run (restored by cleanup on EXIT).
backup_header() {
    local f="$1"
    [[ "$DRY_RUN" -eq 1 ]] && return 0
    [[ -f "$f" ]] || return 0
    [[ -f "${f}.orig" ]] || cp -p "$f" "${f}.orig" 2>/dev/null || true
}

# Add ONLY headers that do not exist in the distro kernel. Shared headers
# (dvb_frontend.h, dvb_vb2.h, tuner.h, ...) intentionally come from the distro;
# TBS-specific additions to them are applied by apply_tbs_header_additions().
copy_tbs_only_headers() {
    local src rel dst
    while IFS= read -r -d '' src; do
        rel="${src#"$SRC/include/"}"
        [[ -e "$KSRC/include/$rel" ]] && continue
        dst="$BUILD_DIR/include/$rel"
        [[ -f "$dst" ]] && cmp -s "$src" "$dst" && continue
        mkdir -p "$(dirname "$dst")"
        cp -p "$src" "$dst"
    done < <(find "$SRC/include/media" "$SRC/include/uapi" -type f -print0 2>/dev/null)
}

# Remove build artifacts for the target directories. Used by --clean and when
# the kernel/header set changes, so stale .o/.ko from another kernel are not
# linked into the new modules.
clean_objects() {
    local d
    for d in "${TARGET_DIRS[@]}"; do
        local dir="$SRC/drivers/media/$d"
        [[ -d "$dir" ]] || continue
        find "$dir" -maxdepth 3 \( -name '*.o' -o -name '*.ko' -o -name '*.mod' \
            -o -name '*.mod.c' -o -name '.*.cmd' -o -name 'Module.symvers' \
            -o -name 'modules.order' \) -delete 2>/dev/null || true
    done
}

# ---------------------------------------------------------------------------
# Module signing (Secure Boot / MOK)
#
# Signing is automatic only when Secure Boot is detected. --sign-always signs
# even without Secure Boot (useful before enabling it later); --no-sign skips
# it. The key/cert can be supplied with --sign-key/--sign-cert or placed in
# /etc/tbs-module-signing (override with TBS_SIGN_DIR).
# ---------------------------------------------------------------------------
ensure_signing_key() {
    local provided=0
    [[ -n "$SIGN_KEY_ARG$SIGN_CERT_ARG" ]] && provided=1

    if [[ -f "$SIGN_KEY" && -f "$SIGN_CERT" ]]; then
        return 0
    fi
    if [[ -f "$SIGN_KEY" || -f "$SIGN_CERT" ]]; then
        warn "Both signing key and certificate are required:"
        warn "  key:  $SIGN_KEY"
        warn "  cert: $SIGN_CERT"
        return 1
    fi
    if [[ "$provided" -eq 1 ]]; then
        warn "Signing key/cert not found (paths given explicitly):"
        warn "  key:  $SIGN_KEY"
        warn "  cert: $SIGN_CERT"
        return 1
    fi
    if ! command -v openssl >/dev/null 2>&1; then
        warn "openssl not found - cannot generate a signing key"
        return 1
    fi

    info "Generating a local module signing key in $SIGN_DIR ..."
    mkdir -p "$SIGN_DIR" || { warn "Cannot create $SIGN_DIR"; return 1; }
    chmod 700 "$SIGN_DIR" 2>/dev/null || true
    openssl req -new -x509 -newkey rsa:4096 \
        -keyout "$SIGN_KEY" -out "$SIGN_CERT" -nodes -days 3650 \
        -subj "/CN=TBS module signing/" >/dev/null 2>&1 || {
        warn "Failed to generate signing key"; return 1; }
    chmod 600 "$SIGN_KEY" 2>/dev/null || true
    openssl x509 -in "$SIGN_CERT" -outform DER -out "$SIGN_CER" >/dev/null 2>&1 || true
    info "  Key:  $SIGN_KEY"
    info "  Cert: $SIGN_CERT"
    info "  DER:  $SIGN_CER"
}

sign_installed_modules() {
    local sign_file hash ko count=0
    sign_file="$KBUILD/scripts/sign-file"
    if [[ ! -x "$sign_file" ]]; then
        sign_file="$(ls /usr/lib/linux-kbuild-*/scripts/sign-file 2>/dev/null | sort -V | tail -1)"
    fi
    if [[ -z "$sign_file" || ! -x "$sign_file" ]]; then
        warn "sign-file not found (install linux-kbuild / kernel headers)"
        return 1
    fi

    hash="$(config_val CONFIG_MODULE_SIG_HASH)"
    hash="${hash//\"/}"
    [[ -n "$hash" ]] || hash=sha256

    while IFS= read -r -d '' ko; do
        if "$sign_file" "$hash" "$SIGN_KEY" "$SIGN_CERT" "$ko" >/dev/null 2>&1; then
            count=$((count + 1))
        else
            warn "Failed to sign: $ko"
        fi
    done < <(find "$INSTALL_DIR" -name '*.ko' -print0 2>/dev/null)

    info "Signed $count module(s) with $hash"
    [[ "$count" -gt 0 ]]
}

enroll_signing_key() {
    local cer="$SIGN_CER"
    if ! command -v mokutil >/dev/null 2>&1; then
        warn "mokutil not found - enroll the certificate manually:"
        warn "  $SIGN_CERT"
        return 0
    fi
    if [[ ! -f "$cer" ]]; then
        openssl x509 -in "$SIGN_CERT" -outform DER -out "$cer" >/dev/null 2>&1 || {
            warn "Cannot create DER certificate: $cer"; return 1; }
    fi
    if mokutil --test-key "$cer" >/dev/null 2>&1; then
        info "Signing key is already enrolled in MOK."
        return 0
    fi

    if [[ -t 0 && "$ASSUME_YES" -eq 0 ]]; then
        if confirm "  Enroll the signing key in MOK now? [y/N]: " n; then
            mokutil --import "$cer" || warn "mokutil --import failed"
        else
            warn "Key not enrolled. Run: mokutil --import $cer"
        fi
    else
        warn "Secure Boot is enabled but the key is not enrolled yet."
        warn "  Run: mokutil --import $cer"
    fi
    warn "Reboot and confirm the enrollment in MokManager before the modules can load."
}

# ---------------------------------------------------------------------------
# Parallel build sizing
#
# The script runs on machines with very different core counts and RAM. Jobs are
# the smaller of usable CPUs and what memory can comfortably feed, so a 2-core
# box is not slowed down by oversubscription and a many-core box does not start
# swapping. cgroup CPU/memory limits (containers) are honoured as well.
# Override with JOBS=N or --jobs N.
# ---------------------------------------------------------------------------
cgroup_cpus() {
    local max period quota
    # cgroup v2
    if [[ -r /sys/fs/cgroup/cpu.max ]]; then
        read -r max period < /sys/fs/cgroup/cpu.max 2>/dev/null || true
        if [[ -n "${max:-}" && "$max" != "max" && -n "${period:-}" ]] && (( period > 0 )); then
            printf '%s\n' $(( (max + period - 1) / period ))
            return 0
        fi
    fi
    # cgroup v1
    if [[ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us && -r /sys/fs/cgroup/cpu/cpu.cfs_period_us ]]; then
        quota=$(< /sys/fs/cgroup/cpu/cpu.cfs_quota_us)
        period=$(< /sys/fs/cgroup/cpu/cpu.cfs_period_us)
        if (( quota > 0 && period > 0 )); then
            printf '%s\n' $(( (quota + period - 1) / period ))
            return 0
        fi
    fi
    return 1
}

cgroup_mem_mb() {
    local lim
    # cgroup v2
    if [[ -r /sys/fs/cgroup/memory.max ]]; then
        lim=$(< /sys/fs/cgroup/memory.max)
        if [[ "$lim" =~ ^[0-9]+$ ]]; then
            printf '%s\n' $(( lim / 1048576 ))
            return 0
        fi
    fi
    # cgroup v1 (the "no limit" sentinel is close to 2^63)
    if [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
        lim=$(< /sys/fs/cgroup/memory/memory.limit_in_bytes)
        if [[ "$lim" =~ ^[0-9]+$ ]] && (( lim < 9223372036854771712 )); then
            printf '%s\n' $(( lim / 1048576 ))
            return 0
        fi
    fi
    return 1
}

detect_jobs() {
    local cores mem_mb per_job mem_jobs jobs cg
    cores=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
    [[ "$cores" =~ ^[0-9]+$ ]] && (( cores > 0 )) || cores=1

    cg=$(cgroup_cpus 2>/dev/null || true)
    if [[ "$cg" =~ ^[1-9][0-9]*$ ]] && (( cg < cores )); then
        cores=$cg
    fi

    mem_mb=$(awk '/^MemAvailable:/ {print int($2/1024); exit}' /proc/meminfo 2>/dev/null || true)
    [[ "$mem_mb" =~ ^[0-9]+$ ]] || mem_mb=0
    cg=$(cgroup_mem_mb 2>/dev/null || true)
    if [[ "$cg" =~ ^[1-9][0-9]*$ ]] && { (( mem_mb == 0 )) || (( cg < mem_mb )); }; then
        mem_mb=$cg
    fi

    jobs=$cores
    if [[ -n "${JOBS:-}" ]]; then
        jobs="$JOBS"                      # explicit override, trusted
    elif (( mem_mb > 0 )); then
        per_job=600                       # ~peak MB per gcc/modpost/pahole
        mem_jobs=$(( mem_mb / per_job ))
        (( mem_jobs < 1 )) && mem_jobs=1
        (( jobs > mem_jobs )) && jobs=$mem_jobs
    fi
    (( jobs < 1 )) && jobs=1
    printf '%s %s %s\n' "$jobs" "$cores" "$mem_mb"
}

read -r JOBS CORES MEM_MB <<< "$(detect_jobs)"
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
    error "Invalid jobs value '$JOBS' - expected a positive integer (JOBS=N or --jobs N)"
fi

[[ "$DRY_RUN" -eq 1 ]] && warn "DRY-RUN MODE - no files will be modified"
[[ "$CHECK_ONLY" -eq 1 ]] && warn "CHECK MODE - detection only, no files will be modified"
# Keep one previous log for diagnosing a failed run.
[[ -f "$LOG" ]] && mv -f "$LOG" "${LOG}.1"
echo "=== $(date) | version ${SCRIPT_VERSION} ===" > "$LOG"
echo "  Kernel: $KVER / DryRun: $DRY_RUN" | tee -a "$LOG"

ker_ge() { [[ "$KMAJ" -gt "$1" ]] || { [[ "$KMAJ" -eq "$1" ]] && [[ "$KMIN" -ge "$2" ]]; }; }

apply_sed() {
    local file="$1" desc="$2" expr="$3"
    [[ -f "$file" ]] || { warn "Patch '$desc': file not found: $file"; return 0; }
    if [[ "$DRY_RUN" -eq 1 ]]; then pi "[DRY-RUN] $desc"; return 0; fi
    pi "Applying: $desc"
    sed -i "$expr" "$file" && pi "  OK" || warn "  sed error: $file"
}

apply_sed_if_match() {
    local file="$1" desc="$2" match="$3" expr="$4"
    [[ -f "$file" ]] || { warn "Patch '$desc': file not found: $file"; return 0; }
    grep -q "$match" "$file" 2>/dev/null || { pi "Skipping (already applied): $desc"; return 0; }
    apply_sed "$file" "$desc" "$expr"
}

apply_python_patch() {
    local file="$1" desc="$2" match="$3" pycode="$4"
    [[ -f "$file" ]] || { warn "Patch '$desc': file not found: $file"; return 0; }
    grep -q "$match" "$file" 2>/dev/null || { pi "Skipping (already applied): $desc"; return 0; }
    if [[ "$DRY_RUN" -eq 1 ]]; then pi "[DRY-RUN] $desc"; return 0; fi
    pi "Applying: $desc"
    python3 -c "$pycode" "$file" && pi "  OK" || warn "  python error: $file"
}

# Load patches from separate file
PATCHES_FILE="$SCRIPT_DIR/kernel-patches.sh"
[[ -f "$PATCHES_FILE" ]] || error "Patches file not found: $PATCHES_FILE"
# shellcheck source=kernel-patches.sh
source "$PATCHES_FILE"

# ===========================================================================
cleanup() {
    info "Cleanup - restoring original files..."
    local h1="${H1:-$KHEADERS_COMMON/include/media/dvb_frontend.h}"
    local h2="${H2:-$KHEADERS_COMMON/include/uapi/linux/dvb/frontend.h}"
    local mf="$SRC/drivers/media/dvb-frontends/Makefile"
    local mf_core="$SRC/drivers/media/dvb-core/Makefile"
    local mf_saa="$SRC/drivers/media/pci/saa716x/Makefile"
    local mf_tbs="$SRC/drivers/media/pci/tbsecp3/Makefile"
    local mf_tuners="$SRC/drivers/media/tuners/Makefile"
    local mf_usb="$SRC/drivers/media/usb/dvb-usb/Makefile"
    # Kernel headers: always restore (outside TBS tree)
    [[ -f "${h1}.orig" ]]        && mv "${h1}.orig"        "$h1"        && info "  Restored: dvb_frontend.h"
    [[ -f "${h2}.orig" ]]        && mv "${h2}.orig"        "$h2"        && info "  Restored: frontend.h"
    # TBS Makefiles are generated per run; just drop the backups. The tree is
    # reset by git before the next run (or regenerated for a local snapshot).
    [[ -f "${mf_core}.orig" ]]   && rm "${mf_core}.orig"   && info "  Removed backup: dvb-core/Makefile.orig"
    [[ -f "${mf}.orig" ]]        && rm "${mf}.orig"        && info "  Removed backup: dvb-frontends/Makefile.orig"
    [[ -f "${mf_saa}.orig" ]]    && rm "${mf_saa}.orig"    && info "  Removed backup: saa716x/Makefile.orig"
    [[ -f "${mf_tbs}.orig" ]]    && rm "${mf_tbs}.orig"    && info "  Removed backup: tbsecp3/Makefile.orig"
    [[ -f "${mf_tuners}.orig" ]] && rm "${mf_tuners}.orig" && info "  Removed backup: tuners/Makefile.orig"
    [[ -f "${mf_usb}.orig" ]]    && rm "${mf_usb}.orig"    && info "  Removed backup: usb/dvb-usb/Makefile.orig"
    # Never let the EXIT trap change the script's exit status (last test may be false)
    return 0
}
trap cleanup EXIT


# ===========================================================================
# TBS Hardware Detection (cosmetic only, does not affect build targets)
# ===========================================================================
detect_tbs_cards() {
    local py_script py_out
    py_script=$(mktemp "${TMPDIR:-/tmp}/detect_tbs.XXXXXX.py")

    cat > "$py_script" << 'PYEOF'
import re, os, glob, subprocess, sys

src = sys.argv[1] if len(sys.argv) > 1 else "/usr/src/tbs-drivers"

def _open(p):
    return open(p, encoding="utf-8", errors="replace")

def parse_tbs_pci_map(src_path):
    tbs_map = {}

    # --- TBSECP3 ---
    cards = os.path.join(src_path, "drivers/media/pci/tbsecp3/tbsecp3-cards.c")
    core  = os.path.join(src_path, "drivers/media/pci/tbsecp3/tbsecp3-core.c")

    board_names = {}
    if os.path.exists(cards):
        with _open(cards) as f:
            content = f.read()
        for m in re.finditer(r'\[([A-Z_0-9]+)\]\s*=\s*\{[^}]*?\.name\s*=\s*"([^"]+)"', content, re.DOTALL):
            board_names[m.group(1)] = m.group(2).strip()

    if os.path.exists(core):
        with _open(core) as f:
            content = f.read()
        for m in re.finditer(r'TBSECP3_ID\(([A-Z_0-9]+),0x([0-9a-fA-F]+),0x([0-9a-fA-F]+)\)', content):
            bid, sv, sd = m.groups()
            name = board_names.get(bid, bid)
            key = (0x544d, 0x6178, int(sv, 16), int(sd, 16))
            tbs_map[key] = name

    # --- SAA716x ---
    budget = os.path.join(src_path, "drivers/media/pci/saa716x/saa716x_budget.c")
    if not os.path.exists(budget):
        return tbs_map

    defs = {}
    for h in glob.glob(os.path.join(src_path, "drivers/media/pci/saa716x/*.h")):
        with _open(h) as f:
            for m in re.finditer(r'#define\s+([A-Z_][A-Z0-9_]*)\s+0x([0-9a-fA-F]+)', f.read()):
                defs[m.group(1)] = int(m.group(2), 16)

    defs.setdefault('NXP_SEMICONDUCTOR', 0x1131)
    defs.setdefault('SAA7160', 0x7160)
    defs.setdefault('SAA7161', 0x7161)
    defs.setdefault('SAA7162', 0x7162)

    with _open(budget) as f:
        budget_lines = f.readlines()

    for line in budget_lines:
        m = re.search(
            r'MAKE_ENTRY\(\s*([A-Z_0-9]+)\s*,\s*([A-Z_0-9]+)\s*,\s*([A-Z_0-9]+)\s*,\s*&([a-z_0-9]+)',
            line)
        if not m:
            continue

        sv_n, sd_n, chip_n, cfg_name = m.groups()
        sv = defs.get(sv_n)
        sd = defs.get(sd_n)
        chip = defs.get(chip_n)
        if sv is None or sd is None or chip is None:
            continue

        cm = re.search(r'/\*\s*(.+?)\s*\*/', line)
        model = cm.group(1).strip() if cm else f"{sv_n} {sd_n}"

        tbs_m = re.search(r'tbs(\d+)', cfg_name, re.IGNORECASE)
        if tbs_m:
            clone = f"TBS{tbs_m.group(1)}"
            if clone not in model:
                model += f" ({clone})"

        key = (0x1131, chip, sv, sd)
        tbs_map[key] = model

    return tbs_map

def scan_pci():
    try:
        out = subprocess.check_output(["lspci", "-vmm", "-nn"], text=True)
    except Exception:
        return []

    cards = []
    current = {}
    for line in out.splitlines():
        if line.startswith("Slot:"):
            if current:
                cards.append(current)
            current = {"slot": line[5:].strip()}
        elif line.startswith("Vendor:"):
            m = re.search(r'\[([0-9a-fA-F]{4})\]', line)
            if m: current["vendor"] = int(m.group(1), 16)
        elif line.startswith("Device:"):
            m = re.search(r'\[([0-9a-fA-F]{4})\]', line)
            if m: current["device"] = int(m.group(1), 16)
        elif line.startswith("SVendor:"):
            m = re.search(r'\[([0-9a-fA-F]{4})\]', line)
            if m: current["svendor"] = int(m.group(1), 16)
        elif line.startswith("SDevice:"):
            m = re.search(r'\[([0-9a-fA-F]{4})\]', line)
            if m: current["sdevice"] = int(m.group(1), 16)
        elif line.startswith("Rev:"):
            current["rev"] = line[4:].strip()

    if current:
        cards.append(current)
    return cards

def main():
    try:
        _main_impl()
    except Exception as e:
        print("WARN|Detection error: " + repr(e))

def _main_impl():
    if not os.path.isdir(src):
        print("WARN|TBS sources not found. Skipping detection.")
        sys.exit(0)

    tbs_map = parse_tbs_pci_map(src)
    found = []

    for card in scan_pci():
        v = card.get("vendor")
        d = card.get("device")
        sv = card.get("svendor")
        sd = card.get("sdevice")
        if v is None or d is None or sv is None or sd is None:
            continue

        key = (v, d, sv, sd)
        if key in tbs_map:
            if v == 0x544d:
                family = "TBSECP3"
            elif v == 0x1131:
                family = "SAA716x"
            else:
                print("WARN|Unknown TBS bridge vendor %04x: %s  [PCI %s]" % (v, tbs_map[key], card.get('slot', '?')))
                print("WARN|  No driver module assigned - please update the script.")
                continue
            found.append({
                "family": family,
                "name": tbs_map[key],
                "slot": card.get("slot", "?"),
                "sub": "%04x:%04x" % (sv, sd),
                "rev": card.get("rev", "-")
            })

    if not found:
        print("WARN|No TBS cards detected via lspci.")
        return

    print("INFO|============================================")
    print("INFO|  DETECTED TBS TUNERS: %d" % len(found))
    print("INFO|============================================")

    for c in found:
        print("INFO|Found %s  [PCI %s, subdev %s, rev %s]" % (c['name'], c['slot'], c['sub'], c['rev']))
        print("INFO|  *** TUNER: %s ***" % c['family'])

    print("INFO|Total TBS cards detected: %d" % len(found))

if __name__ == "__main__":
    main()
PYEOF

    step "Detecting TBS cards from source tree..."

    if ! command -v lspci >/dev/null 2>&1; then
        warn "  lspci not found (package: pciutils). Skipping hardware detection."
        rm -f "$py_script"
        return
    fi

    if [[ ! -d "$SRC/drivers/media/pci/tbsecp3" && ! -d "$SRC/drivers/media/pci/saa716x" ]]; then
        warn "  TBS sources not found yet. Skipping hardware detection."
        rm -f "$py_script"
        return
    fi

    py_out=$(python3 "$py_script" "$SRC" 2>>"$LOG" || true)

    while IFS='|' read -r prefix msg; do
        case "$prefix" in
            INFO) info "  $msg" ;;
            WARN) warn "  $msg" ;;
        esac
    done <<< "$py_out"

    rm -f "$py_script"
}

step "Checking kernel version (required: 7.0+)"
ker_ge 7 0 || error "Kernel $KVER is too old. Required: 7.0+"
info "Kernel $KVER - OK"

step "Checking build environment"
echo "  Version:        $SCRIPT_VERSION"   | tee -a "$LOG"
echo "  Distro:         $DISTRO"           | tee -a "$LOG"
echo "  Kernel:         $KVER"            | tee -a "$LOG"
echo "  KBuild:         $KBUILD"          | tee -a "$LOG"
echo "  Headers:        $KSRC"            | tee -a "$LOG"
echo "  Config:         ${KCONFIG:-not found}" | tee -a "$LOG"
echo "  TBS sources:    $SRC"             | tee -a "$LOG"
echo "  Log:            $LOG"             | tee -a "$LOG"
if (( MEM_MB > 0 )); then MEM_TEXT="${MEM_MB} MB"; else MEM_TEXT="unknown"; fi
echo "  Jobs:           $JOBS (cores: $CORES, RAM: $MEM_TEXT)" | tee -a "$LOG"

[[ -d "$KBUILD" ]] || error "Kernel build directory not found: $KBUILD. $(install_hint)"
for cmd in git make gcc rsync python3; do
    command -v "$cmd" &>/dev/null || error "Missing dependency: $cmd. $(install_hint)"
done
for cmd in bc flex bison perl cpio; do
    command -v "$cmd" &>/dev/null || warn "Optional build dependency missing: $cmd"
done

DEPMOD="${TBS_DEPMOD:-$(command -v depmod 2>/dev/null || true)}"
[[ -z "$DEPMOD" && -x /usr/sbin/depmod ]] && DEPMOD=/usr/sbin/depmod
[[ -n "$DEPMOD" ]] || warn "depmod not found - module installation will need it later"

if [[ ! -f "$KBUILD/Module.symvers" ]]; then
    warn "Module.symvers not found in $KBUILD"
    warn "  External modules may link with unresolved symbols. Install the full"
    warn "  kernel headers/devel package for $KVER, or run 'make modules_prepare'."
fi

# Secure Boot detection; signing policy is decided at install time.
detect_secure_boot
if [[ "$SB_ENABLED" -eq 1 ]]; then
    info "Secure Boot: enabled"
    if [[ "$NO_SIGN" -eq 1 ]]; then
        warn "  --no-sign given: installed modules will NOT load under Secure Boot."
    else
        info "  Modules will be signed after installation (local/MOK key)."
    fi
else
    info "Secure Boot: disabled/not detectable"
    if [[ "$SIGN_ALWAYS" -eq 1 ]]; then
        info "  --sign-always: modules will be signed anyway."
    fi
fi

# A built-in dvb-core cannot be replaced by dvb-core.ko.
if [[ -n "$KCONFIG" ]]; then
    if [[ "$(config_val CONFIG_DVB_CORE)" == "y" ]]; then
        warn "CONFIG_DVB_CORE=y in this kernel: TBS dvb-core.ko cannot override it."
        warn "  The build may succeed, but TBS-specific frontend ioctls may be unavailable."
    fi
    if [[ "$(config_val CONFIG_DVB_MMAP)" == "y" ]]; then
        info "CONFIG_DVB_MMAP=y - TBS dvb_vb2.c will be adapted to the 7.x API."
    fi
    # Warn about non-TBS DVB hardware: TBS dvb-core changes the frontend ABI.
    if command -v lspci >/dev/null 2>&1 && lspci -nn 2>/dev/null \
        | grep -qiE 'multimedia|dvb'; then
        info "DVB hardware detected. TBS dvb-core replaces the distro module;"
        info "  other DVB devices may be affected after installation."
    fi
else
    warn "Kernel config not found (tried /boot/config-$KVER, $KBUILD/.config,"
    warn "  /lib/modules/$KVER/config, /proc/config.gz)."
fi

# The TBS core is a frozen 6.5-rc1 tree. Selected upstream 7.x fixes are
# ported in kernel-patches.sh; this line makes the base version visible.
if [[ -f "$SRC/Makefile" ]]; then
    TBS_BASE="$(awk -F' = ' '/^VERSION =/{v=$2} /^PATCHLEVEL =/{p=$2} /^SUBLEVEL =/{s=$2} /^EXTRAVERSION =/{e=$2} END{if (v) print v"."p"."s e}' \
        "$SRC/Makefile" 2>/dev/null || true)"
    [[ -n "$TBS_BASE" ]] && info "TBS dvb-core base: Linux $TBS_BASE (selected 7.x fixes are ported)"
fi

MF="$SRC/drivers/media/dvb-frontends/Makefile"
MF_CORE="$SRC/drivers/media/dvb-core/Makefile"
MF_SAA="$SRC/drivers/media/pci/saa716x/Makefile"
MF_TBS="$SRC/drivers/media/pci/tbsecp3/Makefile"
MF_TUNERS="$SRC/drivers/media/tuners/Makefile"
STALE=0
# Check only kernel headers - TBS Makefiles are not restored after successful run
for f in "${H1}.orig" "${H2}.orig"; do
    [[ -f "$f" ]] && { warn "Leftover from interrupted run: $f"; STALE=1; }
done
if [[ "$STALE" -eq 1 ]]; then
    if ! confirm "  Restore .orig files and continue? [y/N]: " n; then
        error "Aborted. Check .orig files manually."
    fi
    cleanup; trap cleanup EXIT
fi
info "Environment OK."

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    step "Check complete (no files modified)"
    exit 0
fi

pause

step "Fetching/updating TBS sources -> $SRC"

# Restrict the working tree to what the TBS build actually uses. This is a
# local operation only; no commits or pushes are ever made.
apply_sparse() {
    [[ "$SPARSE" -eq 1 ]] || return 0
    git -C "$SRC" sparse-checkout init --cone >/dev/null 2>&1 || return 1
    git -C "$SRC" sparse-checkout set "${SPARSE_PATHS[@]}" >/dev/null 2>&1 || return 1
}

disable_sparse() {
    git -C "$SRC" sparse-checkout disable >/dev/null 2>&1 || true
}

if [[ "$DRY_RUN" -eq 0 ]]; then
    if [[ -n "$SRC_ARG" ]]; then
        # --source means "use this tree as-is"; do not fetch or checkout.
        info "Using provided TBS source snapshot: $SRC (no git update)"
    elif [[ -d "$SRC/.git" ]]; then
        # Revert TBS_PERF patches first: they are re-applied below if TBS_PERF=1.
        perf_restore
        info "Updating existing repository (shallow fetch + hard reset)..."
        git -C "$SRC" fetch --depth=1 --progress origin "$TBS_BRANCH" 2>&1 | tee -a "$LOG"
        # Force the working tree to the fetched tip. Any local modifications
        # (API patches, minimal Makefiles, TBS_PERF) are re-applied or
        # regenerated later in this run, so discarding them here is safe.
        git -C "$SRC" checkout -f -B "$TBS_BRANCH" FETCH_HEAD 2>&1 | tee -a "$LOG"
        if [[ "$SPARSE" -eq 1 ]]; then
            if ! apply_sparse; then
                warn "Sparse checkout failed - restoring the full TBS tree."
                disable_sparse
            fi
        else
            disable_sparse
        fi
    elif [[ -d "$SRC" ]]; then
        info "Using existing TBS source snapshot: $SRC"
        info "  (no git update performed; use --source DIR for another snapshot)"
    else
        info "Cloning TBS repository (this may take a few minutes)..."
        if [[ "$SPARSE" -eq 1 ]]; then
            if git clone --depth=1 --filter=blob:none --sparse \
                    --progress --branch "$TBS_BRANCH" "$TBS_REPO" "$SRC" 2>&1 | tee -a "$LOG"; then
                if ! apply_sparse; then
                    warn "Sparse checkout failed - restoring the full TBS tree."
                    disable_sparse
                fi
            else
                warn "Partial/sparse clone failed - retrying with a normal shallow clone."
                rm -rf "$SRC"
                git clone --depth=1 --progress --branch "$TBS_BRANCH" "$TBS_REPO" "$SRC" 2>&1 | tee -a "$LOG"
            fi
        else
            git clone --depth=1 --progress --branch "$TBS_BRANCH" "$TBS_REPO" "$SRC" 2>&1 | tee -a "$LOG"
        fi
    fi
    info "Sources ready in: $SRC"
else
    info "[DRY-RUN] Skipping git."
fi
pause

# NOTE: apply_kernel_api_patches must run before BUILD_DIR and before overwriting TBS Makefiles
apply_kernel_api_patches
[[ "$DRY_RUN" -eq 1 ]] && { info "Dry-run complete."; exit 0; }
pause

detect_tbs_cards

pause

step "Creating isolated build directory"
BUILD_STAMP="$BUILD_DIR/.kernel-version"
BUILD_ID="${KVER}|${KSRC}"
if [[ "$CLEAN" -eq 1 ]]; then
    info "  --clean: removing build artifacts"
    rm -rf "$BUILD_DIR"
    clean_objects
elif [[ -f "$BUILD_STAMP" && "$(cat "$BUILD_STAMP" 2>/dev/null)" != "$BUILD_ID" ]]; then
    info "  Kernel/headers changed - removing build artifacts"
    rm -rf "$BUILD_DIR"
    clean_objects
fi
mkdir -p "$BUILD_DIR/include"
printf '%s\n' "$BUILD_ID" > "$BUILD_STAMP"
# Base: the distro kernel headers. Shared headers intentionally come from the
# distro; only TBS-only files are added on top.
rsync -a --info=progress2 "$KSRC/include/" "$BUILD_DIR/include/" 2>&1 | tee -a "$LOG"
copy_tbs_only_headers
mkdir -p "$BUILD_DIR/include/media/tuners"
if [[ -d "$SRC/drivers/media/tuners" ]]; then
    find "$SRC/drivers/media/tuners" -name "*.h" \
        -exec cp -p {} "$BUILD_DIR/include/media/tuners/" \; 2>/dev/null || true
    cp -p "$SRC/drivers/media/tuners/tuner-i2c.h" "$BUILD_DIR/include/" 2>/dev/null || true
fi
[[ -d "$SRC/drivers/media/usb" ]] && \
    find "$SRC/drivers/media/usb" -name "*.h" \
        -exec cp -p {} "$BUILD_DIR/include/" \; 2>/dev/null || true
info "Build directory ready."

step "Applying TBS header additions to distro kernel headers"
apply_tbs_header_additions

step "Detecting missing CONFIG_DVB_* defines"
MISSING_DEFINES=""
if [[ -n "$KCONFIG" ]]; then
    while IFS= read -r cfg; do
        config_has "$cfg" && continue
        MISSING_DEFINES+=" -D${cfg}=1"
        info "  Missing: ${cfg}"
    done < <(
        grep -h "obj-\$(CONFIG_DVB" \
            "$SRC/drivers/media/dvb-frontends/Makefile" \
            "$SRC/drivers/media/dvb-core/Makefile" \
            2>/dev/null | grep -oE 'CONFIG_DVB_[A-Za-z0-9_]+' | sort -u
    )
    [[ -z "$MISSING_DEFINES" ]] \
        && info "All CONFIG_DVB_* defines present." \
        || info "Added $(echo "$MISSING_DEFINES" | wc -w) missing defines."
else
    warn "Kernel config not found (tried /boot/config-$KVER, $KBUILD/.config,"
    warn "  /lib/modules/$KVER/config, /proc/config.gz)."
    warn "CONFIG_DVB_* defines will not be verified. Build may fail."
fi

# Why build TBS dvb-core instead of using the distro dvb-core.ko?
#  - TBS implements FE_ECP3FW_*/FE_24CXX_*/FE_REGI2C_*/FE_EEPROM_*/FE_READ_TEMP
#    and calls fe->ops.set_property/read_temp in dvb-core/dvb_frontend.c.
#  - TBS extends struct dvb_frontend_ops. That changes the layout of the
#    struct dvb_frontend embedded in every frontend driver, so dvb-core and
#    the TBS frontends MUST be built against the same patched header.
# Using the distro dvb-core.ko with TBS frontends would therefore be an ABI
# mismatch. The safe alternatives are: (a) patch the distro dvb-core sources
# (needs full kernel source and rebuilding all its users), or (b) refactor the
# TBS drivers to keep their callbacks in a separate struct and implement TBS
# ioctls in the TBS PCI/USB driver. Both are much larger changes than this
# installer. The script warns when other DVB hardware is present because a
# distro-built non-TBS driver may not be compatible with the TBS dvb-core.
step "Creating minimal Makefile for dvb-core"
write_makefile "$MF_CORE" "dvb-core/Makefile" << 'MAKEFILE'
dvb-core-objs := dvbdev.o dmxdev.o dvb_demux.o dvb_ca_en50221.o dvb_frontend.o dvb_ringbuffer.o
dvb-core-$(CONFIG_DVB_NET) += dvb_net.o
dvb-core-$(CONFIG_DVB_MMAP) += dvb_vb2.o
obj-m += dvb-core.o
MAKEFILE
info "dvb-core Makefile ready."

step "Creating minimal Makefile for dvb-frontends"
write_makefile "$MF" "dvb-frontends/Makefile" << 'MAKEFILE'
ccflags-y += -I$(src)/../tuners
cxd2820r-objs := cxd2820r_core.o cxd2820r_c.o cxd2820r_t.o cxd2820r_t2.o
drxd-objs     := drxd_firm.o drxd_hard.o
drxk-objs     := drxk_hard.o
stb0899-objs  := stb0899_drv.o stb0899_algo.o
stv0900-objs  := stv0900_core.o stv0900_sw.o
# TBS-exclusive frontends
obj-m += avl6882.o
obj-m += cxd2878.o
obj-m += gx1133.o
obj-m += gx1503.o
obj-m += m88rs6060.o
obj-m += mn88436.o
obj-m += mn88443x.o
obj-m += mtv23x.o
obj-m += mxl58x.o
obj-m += stid135/
obj-m += stv091x.o
obj-m += tas2101.o
obj-m += tas2971.o
obj-m += tbs_priv.o
# Frontends also present in kernel but TBS has modified versions
obj-m += cx24117.o
obj-m += cxd2820r.o
obj-m += dib9000.o
obj-m += isl6422.o
obj-m += lgs8gl5.o
obj-m += lnbh29.o
obj-m += mb86a16.o
obj-m += s5h1432.o
obj-m += si2168.o
obj-m += si2183.o
obj-m += stb0899.o
obj-m += stv0900.o
MAKEFILE
info "dvb-frontends Makefile ready."

step "Creating minimal Makefile for tuners"
write_makefile "$MF_TUNERS" "tuners/Makefile" << 'MAKEFILE'
ccflags-y += -I$(src)/../dvb-frontends
# TBS-specific tuners (not in distro kernel or TBS has modified versions)
obj-m += av201x.o
obj-m += si2157.o
obj-m += stv6120.o
obj-m += tda18212.o
MAKEFILE
info "tuners Makefile ready."

step "Creating minimal Makefile for pci/saa716x"
write_makefile "$MF_SAA" "saa716x/Makefile" << 'MAKEFILE'
ccflags-y += -I$(src)/../../tuners
ccflags-y += -I$(src)/../../dvb-core
ccflags-y += -I$(src)/../../dvb-frontends
ccflags-y += -I$(src)/../../dvb-frontends/stid135
saa716x_core-objs := saa716x_pci.o saa716x_i2c.o saa716x_cgu.o saa716x_msi.o \
                     saa716x_dma.o saa716x_vip.o saa716x_aip.o saa716x_phi.o  \
                     saa716x_boot.o saa716x_fgpi.o saa716x_adap.o saa716x_gpio.o \
                     saa716x_greg.o saa716x_rom.o saa716x_spi.o
saa716x_tbs-dvb-objs := saa716x_budget.o tbsci-i2c.o tbs-ci.o
obj-m += saa716x_core.o
obj-m += saa716x_tbs-dvb.o
MAKEFILE
info "saa716x Makefile ready."

step "Creating minimal Makefile for usb/dvb-usb"
write_makefile "$SRC/drivers/media/usb/dvb-usb/Makefile" "usb/dvb-usb/Makefile" << 'MAKEFILE'
ccflags-y += -I$(src)/../../dvb-core
ccflags-y += -I$(src)/../../dvb-frontends
ccflags-y += -I$(src)/../../tuners
dvb-usb-tbs5220-objs := tbs5220.o
dvb-usb-tbs5230-objs := tbs5230.o
dvb-usb-tbs5520-objs := tbs5520.o
dvb-usb-tbs5520se-objs := tbs5520se.o
dvb-usb-tbs5530-objs := tbs5530.o
dvb-usb-tbs5580-objs := tbs5580.o
dvb-usb-tbs5590-objs := tbs5590.o
dvb-usb-tbs5880-objs := tbs5880.o
dvb-usb-tbs5881-objs := tbs5881.o
dvb-usb-tbs5922se-objs := tbs5922se.o
dvb-usb-tbs5925-objs := tbs5925.o
dvb-usb-tbs5927-objs := tbs5927.o
dvb-usb-tbs5930-objs := tbs5930.o
dvb-usb-tbs5931-objs := tbs5931.o
dvb-usb-tbs5301-objs := tbs5301.o
dvb-usb-tbsqbox-objs := tbs-qbox.o
dvb-usb-tbsqbox2-objs := tbs-qbox2.o
dvb-usb-tbsqbox2ci-objs := tbs-qbox2ci.o
dvb-usb-tbsqbox22-objs := tbs-qbox22.o
dvb-usb-tbsqboxs2-objs := tbs-qboxs2.o
obj-m += dvb-usb-tbs5220.o
obj-m += dvb-usb-tbs5230.o
obj-m += dvb-usb-tbs5520.o
obj-m += dvb-usb-tbs5520se.o
obj-m += dvb-usb-tbs5530.o
obj-m += dvb-usb-tbs5580.o
obj-m += dvb-usb-tbs5590.o
obj-m += dvb-usb-tbs5880.o
obj-m += dvb-usb-tbs5881.o
obj-m += dvb-usb-tbs5922se.o
obj-m += dvb-usb-tbs5925.o
obj-m += dvb-usb-tbs5927.o
obj-m += dvb-usb-tbs5930.o
obj-m += dvb-usb-tbs5931.o
obj-m += dvb-usb-tbs5301.o
obj-m += dvb-usb-tbsqbox.o
obj-m += dvb-usb-tbsqbox2.o
obj-m += dvb-usb-tbsqbox2ci.o
obj-m += dvb-usb-tbsqbox22.o
obj-m += dvb-usb-tbsqboxs2.o
MAKEFILE
info "usb/dvb-usb Makefile ready."

step "Creating minimal Makefile for pci/tbsecp3"
write_makefile "$MF_TBS" "tbsecp3/Makefile" << 'MAKEFILE'
tbsecp3-objs := tbsecp3-core.o tbsecp3-cards.o tbsecp3-i2c.o tbsecp3-dma.o \
                tbsecp3-dvb.o tbsecp3-ca.o tbsecp3-asi.o tbsecp3-ci.o
obj-m += tbsecp3.o
MAKEFILE
info "tbsecp3 Makefile ready."
pause

step "Compilation"
EXTRA_CFLAGS="-I${BUILD_DIR}/include -I${BUILD_DIR}/include/uapi \
    -I${SRC}/drivers/media/tuners \
    -I${SRC}/drivers/media/dvb-frontends \
    -I${SRC}/drivers/media/dvb-frontends/stid135 \
    -include linux/version.h \
    ${MISSING_DEFINES}"

# IS_REACHABLE(CONFIG_X) = IS_BUILTIN(X) || (IS_MODULE(X) && defined(MODULE))
# IS_MODULE(X) checks CONFIG_X_MODULE=1, not CONFIG_X=m.
# Dynamically detect all CONFIG_* used in IS_REACHABLE, IS_ENABLED
# or manual defined(CONFIG_X_MODULE) guards in TBS headers and add _MODULE=1.
REACHABLE_DEFINES=""
while IFS= read -r cfg; do
    REACHABLE_DEFINES+=" -D${cfg}_MODULE=1"
done < <(
    {
        grep -rh "IS_REACHABLE(CONFIG_" \
            "$SRC/drivers/media/dvb-frontends/" \
            "$SRC/drivers/media/tuners/" \
            2>/dev/null \
        | grep -oE 'IS_REACHABLE\(CONFIG_[A-Za-z0-9_]+\)' \
        | grep -oE 'CONFIG_[A-Za-z0-9_]+'

        grep -rh "IS_ENABLED(CONFIG_" \
            "$SRC/drivers/media/dvb-frontends/" \
            "$SRC/drivers/media/tuners/" \
            2>/dev/null \
        | grep -oE 'IS_ENABLED\(CONFIG_[A-Za-z0-9_]+\)' \
        | grep -oE 'CONFIG_[A-Za-z0-9_]+'

        grep -rh "defined(CONFIG_.*_MODULE)" \
            "$SRC/drivers/media/dvb-frontends/" \
            "$SRC/drivers/media/tuners/" \
            2>/dev/null \
        | grep -oE 'CONFIG_[A-Za-z0-9_]+_MODULE' \
        | sed 's/_MODULE$//'
    } | sort -u
)
EXTRA_CFLAGS+=" $REACHABLE_DEFINES"
info "Added $(echo "$REACHABLE_DEFINES" | wc -w) _MODULE=1 defines for IS_REACHABLE guards"
info "Added $(echo "$MISSING_DEFINES" | wc -w) missing CONFIG_DVB_* defines"
ERRORS=(); SUCCESS=()

# COMBINED_SYMVERS: each module sees symbols from all previously compiled modules.
# Fixes "undefined symbol" at modpost for modules depending on dvb-core / frontends.
COMBINED_SYMVERS="$BUILD_DIR/Module.symvers"
: > "$COMBINED_SYMVERS"

for subdir in "${TARGET_DIRS[@]}"; do
    target="$SRC/drivers/media/$subdir"
    [[ -d "$target" ]] || { warn "Directory not found: $subdir"; continue; }
    [[ -f "$target/Makefile" ]] || { warn "No Makefile in: $subdir"; continue; }
    info "Compiling: $subdir"
    MODULE_LOG=$(mktemp)
    # KBUILD_EXTRA_SYMBOLS is the variable read by scripts/Makefile.modpost.
    # (KBUILD_EXTRA_SYMVERS looks similar but is ignored by kbuild.)
    if make -C "$KBUILD" -j"$JOBS" M="$target" KCFLAGS="$EXTRA_CFLAGS" \
            KBUILD_EXTRA_SYMBOLS="$COMBINED_SYMVERS" modules 2>&1 \
            | tee "$MODULE_LOG" | tee -a "$LOG"; then
        info "  OK: $subdir"; SUCCESS+=("$subdir")
        [[ -f "$target/Module.symvers" ]] && \
            cat "$target/Module.symvers" >> "$COMBINED_SYMVERS"
    else
        warn "  FAILED: $subdir"; ERRORS+=("$subdir")
        echo -e "${RED}  --- Errors in $subdir ---${NC}" | tee -a "$LOG"
        # grep/head may return non-zero (no match/SIGPIPE) under pipefail; this
        # must not abort the script before the PARTIAL BUILD summary.
        { grep -E "error:|undefined reference|Error [0-9]+|No rule to make target" \
              "$MODULE_LOG" || true; } \
            | sed "s|$SRC/||" | sort -u | head -30 \
            | while read -r line; do echo -e "  ${RED}>>>${NC} $line" | tee -a "$LOG"; done || true
        echo -e "${RED}  ---${NC}" | tee -a "$LOG"
    fi
    rm -f "$MODULE_LOG"
done

step "Build result"
KO_COUNT=$(find "$SRC/drivers/media" -name "*.ko" 2>/dev/null | wc -l)

if [[ ${#ERRORS[@]} -gt 0 ]]; then
    echo -e "${YELLOW}  +============================+" | tee -a "$LOG"
    echo -e "  |  PARTIAL BUILD             |" | tee -a "$LOG"
    echo -e "  +============================+${NC}" | tee -a "$LOG"
    for e in "${ERRORS[@]}"; do warn "  FAILED: $e"; done
    info "Compiled:"; for s in "${SUCCESS[@]}"; do echo "    OK: $s" | tee -a "$LOG"; done
    info "Modules .ko: $KO_COUNT"
    warn "Next step: add a patch to kernel-patches.sh and run again"
    warn "Log: $LOG"
    exit 1
fi

echo -e "${GREEN}  +============================+" | tee -a "$LOG"
echo -e "  |  BUILD OK!                 |" | tee -a "$LOG"
echo -e "  +============================+${NC}" | tee -a "$LOG"
info "Compiled:"; for s in "${SUCCESS[@]}"; do echo "    OK: $s" | tee -a "$LOG"; done
info "Modules .ko: $KO_COUNT"
find "$SRC/drivers/media" -name "*.ko" 2>/dev/null | sort \
    | while read -r f; do echo "    $(basename "$f")" | tee -a "$LOG"; done
info "Log: $LOG"
pause

step "Module installation"
if [[ "$NO_INSTALL" -eq 1 ]]; then
    warn "Installation disabled (--no-install). Modules are in: $SRC/drivers/media"
    exit 0
fi

# Only the TBS subdirectory is cleared. Other vendors' modules in updates/
# (ZFS, NVIDIA, VirtualBox, ...) must not be touched.
if [[ -d "$INSTALL_DIR" && -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]]; then
    warn "  Existing TBS modules found in: $INSTALL_DIR"
    if confirm "  Remove old TBS modules before install? [y/N]: " n; then
        rm -rf "${INSTALL_DIR:?}"
        info "  Cleared: $INSTALL_DIR"
    fi
elif [[ -d "$UPDATES_DIR" && -n "$(ls -A "$UPDATES_DIR" 2>/dev/null)" ]]; then
    warn "  Other modules exist in $UPDATES_DIR - leaving them untouched."
fi

echo -e "${CYAN}  Install modules for kernel ${KVER}?"
echo -e "  Target: ${INSTALL_DIR}${NC}"
if ! confirm "  [Y/n]: " y; then
    warn "Installation skipped. Modules are in: $SRC/drivers/media"
    exit 0
fi

info "Installing to: $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
INSTALLED=0
while IFS= read -r -d '' ko; do
    subpath="${ko#"$SRC/drivers/media/"}"
    destdir="$INSTALL_DIR/$(dirname "$subpath")"
    mkdir -p "$destdir"
    install -m 0644 "$ko" "$destdir/"
    echo "  Copied: $(basename "$ko")" | tee -a "$LOG"
    INSTALLED=$((INSTALLED + 1))
done < <(find "$SRC/drivers/media" -name "*.ko" -print0)
[[ "$INSTALLED" -gt 0 ]] || error "No .ko files found to install"

# Sign when Secure Boot is enabled, or when --sign-always was requested.
if [[ "$NO_SIGN" -eq 1 ]]; then
    if [[ "$SB_ENABLED" -eq 1 ]]; then
        warn "Secure Boot is enabled but --no-sign was given - modules will not load."
    fi
elif [[ "$SB_ENABLED" -eq 1 || "$SIGN_ALWAYS" -eq 1 ]]; then
    if ensure_signing_key && sign_installed_modules; then
        if [[ "$SB_ENABLED" -eq 1 ]]; then
            enroll_signing_key
        else
            info "Modules signed (--sign-always)."
            if [[ -d /sys/firmware/efi ]]; then
                info "  Enroll the key before enabling Secure Boot:"
                info "  mokutil --import $SIGN_CER"
            else
                warn "  This machine has no EFI; the key cannot be enrolled here."
            fi
        fi
    else
        warn "Modules were NOT signed."
        if [[ "$SB_ENABLED" -eq 1 ]]; then
            warn "  Under Secure Boot they will not load until signed and the key is enrolled."
        fi
    fi
else
    info "Secure Boot disabled and --sign-always not set - skipping module signing."
fi

if [[ -n "${DEPMOD:-}" ]]; then
    info "Running depmod -a $KVER"
    "$DEPMOD" -a "$KVER" 2>&1 | tee -a "$LOG"

    first_ko="$(find "$INSTALL_DIR" -name '*.ko' -print -quit 2>/dev/null || true)"
    if [[ -n "$first_ko" ]] && command -v modinfo >/dev/null 2>&1; then
        vermagic="$(modinfo -F vermagic "$first_ko" 2>/dev/null || true)"
        if [[ -n "$vermagic" && "$vermagic" != "$KVER "* ]]; then
            warn "Module vermagic does not start with $KVER: $vermagic"
        fi
    fi
else
    warn "depmod not found - run 'depmod -a $KVER' manually."
fi

echo -e "${GREEN}  +============================+" | tee -a "$LOG"
echo -e "  |  INSTALLATION OK!          |" | tee -a "$LOG"
echo -e "  |  Please reboot the system. |" | tee -a "$LOG"
echo -e "  +============================+${NC}" | tee -a "$LOG"
info "Directory: $INSTALL_DIR / Log: $LOG"
