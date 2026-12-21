#!/usr/bin/env bash

# Script Name: bootstrap-syslog-enhanced.sh
# Description: Installs CEF/Syslog or AMA forwarder (Azure Sentinel), configures rsyslog
#              logrotate (hourly, HUP), cron.d maintenance/watchdog/emergency jobs, and
#              disk fail-safes so syslog relays do not fill /var/log or root.
#
# Corporate Use License:
#   This script is provided "as is", without warranty of any kind, express or implied,
#   and is intended for use by Stream Datacenters employees or systems only. Unauthorized
#   use, distribution, or modification outside of Stream Datacenters is strictly prohibited.

set -euo pipefail

# -----------------------------------------------------------------------------
# Standalone helpers
# -----------------------------------------------------------------------------

INSTALLED_SCRIPT="/usr/local/sbin/bootstrap-syslog-enhanced.sh"
SCRIPT_URL="${SCRIPT_URL:-https://raw.githubusercontent.com/kgsdc/scripts/main/bootstrap-syslog-enhanced.sh}"
LOG_FILE="${LOG_FILE:-/var/lib/bootstrap-syslog/bootstrap-syslog-enhanced.log}"
CRON_LOGGER_PIPE='2>&1 | /usr/bin/logger -t bootstrap-syslog-enhanced'

# Cleanup policy: only remove files that are OLD or LARGE (never wipe entire dirs).
CLEANUP_DAYS_AGO="${CLEANUP_DAYS_AGO:-7}"       # remove files older than N days
CLEANUP_DAYS_LOG="${CLEANUP_DAYS_LOG:-3}"      # rotated /var/log files (mtime)
CLEANUP_LARGE_MB="${CLEANUP_LARGE_MB:-100}"    # remove files larger than N MiB in agent/cache dirs
KEEP_KERNELS="${KEEP_KERNELS:-2}"              # keep this many newest kernels (for /boot cleanup on RPM)

init_log_file_dir() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
}

log() {
    local level="[INFO]"
    local message=""
    case "${1:-}" in
        -i|--info)  level="[INFO]";  message="${*:2}" ;;
        -w|--warn)  level="[WARN]";  message="${*:2}" ;;
        -e|--error) level="[ERROR]"; message="${*:2}" ;;
        *)          level="[INFO]";  message="$*" ;;
    esac
    local line
    line="$(date +'%Y-%m-%d %H:%M:%S') $level - $message"
    echo "$line"
    { echo "$line" >> "$LOG_FILE"; } 2>/dev/null || true
    logger -p "user.info" -t "bootstrap-syslog-enhanced" "$level $message" 2>/dev/null || true
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "This script must be run as root" 1>&2
        exit 1
    fi
}

install_script_to_sbin() {
    local src=""
    install -d -m 0755 /usr/local/sbin 2>/dev/null || mkdir -p /usr/local/sbin
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    fi
    if [ -z "$src" ]; then
        # Run as "curl ... | bash" (cloud-init): there is no file to copy, so fetch it.
        if curl -fsSL --retry 5 -o "$INSTALLED_SCRIPT.tmp" "$SCRIPT_URL" && bash -n "$INSTALLED_SCRIPT.tmp"; then
            install -m 0750 "$INSTALLED_SCRIPT.tmp" "$INSTALLED_SCRIPT"
            rm -f "$INSTALLED_SCRIPT.tmp"
            log --info "Downloaded script from $SCRIPT_URL to $INSTALLED_SCRIPT"
        else
            rm -f "$INSTALLED_SCRIPT.tmp"
            log --warn "Could not install $INSTALLED_SCRIPT from $SCRIPT_URL; cron jobs will fail until it exists."
        fi
        return 0
    fi
    if [ "$src" -ef "$INSTALLED_SCRIPT" ]; then
        chmod 0750 "$INSTALLED_SCRIPT" 2>/dev/null || true
        log --info "Script already at $INSTALLED_SCRIPT"
        return 0
    fi
    install -m 0750 "$src" "$INSTALLED_SCRIPT"
    log --info "Installed script to $INSTALLED_SCRIPT"
}

# -----------------------------------------------------------------------------
# CEF / Syslog collector install
# -----------------------------------------------------------------------------

install_cef_collector() {
    if [ -z "${WORKSPACE_ID:-}" ] || [ -z "${PRIMARY_KEY:-}" ]; then
        log --warn "WORKSPACE_ID and PRIMARY_KEY not set. Skipping CEF collector install."
        return 0
    fi
    if ss -tulpn | grep -E ":6?514\b" >/dev/null 2>&1; then
        log --info "Port 514 or 6514 is already in use. Skipping CEF collector install."
        return 0
    fi
    log --info "Port 514/6514 not in use. Installing CEF collector (Azure Sentinel connector)..."
    local dir
    dir="$(mktemp -d)"
    ( cd "$dir" && wget -q -O cef_installer.py "https://raw.githubusercontent.com/Azure/Azure-Sentinel/master/DataConnectors/CEF/cef_installer.py" )
    { python3 "$dir/cef_installer.py" "$WORKSPACE_ID" "$PRIMARY_KEY"; } >>"$LOG_FILE" 2>&1 || true
    log --info "CEF collector install completed."
}

install_ama_forwarder() {
    if ss -tulpn | grep -E ":6?514\b" >/dev/null 2>&1; then
        log --info "Port 514 or 6514 is already in use. Skipping AMA forwarder install."
        return 0
    fi
    log --info "Port 514/6514 not in use. Installing Azure Sentinel Syslog forwarder (AMA)..."
    local dir
    dir="$(mktemp -d)"
    ( cd "$dir" && wget -q -O Forwarder_AMA_installer.py "https://raw.githubusercontent.com/Azure/Azure-Sentinel/master/DataConnectors/Syslog/Forwarder_AMA_installer.py" )
    { python3 "$dir/Forwarder_AMA_installer.py"; } >>"$LOG_FILE" 2>&1 || true
    log --info "AMA forwarder install completed."
}

# -----------------------------------------------------------------------------
# OS detection (RPM vs Debian; Oracle Linux, RHEL, Ubuntu, etc.)
# -----------------------------------------------------------------------------

OS_ID=""
OS_ID_LIKE=""
IS_RPM=false
IS_DEBIAN=false

detect_os() {
    if [ -f /etc/os-release ]; then
        # shellcheck source=/dev/null
        source /etc/os-release
        OS_ID="${ID:-unknown}"
        OS_ID_LIKE="${ID_LIKE:-}"
    fi
    case "$OS_ID" in
        rhel|centos|fedora|ol|rocky|almalinux|openEuler) IS_RPM=true ;;
        *) ;;
    esac
    case "$OS_ID_LIKE" in
        *rhel*|*fedora*|*centos*) IS_RPM=true ;;
        *) ;;
    esac
    case "$OS_ID" in
        debian|ubuntu|linuxmint|raspbian) IS_DEBIAN=true ;;
        *) ;;
    esac
    case "$OS_ID_LIKE" in
        *debian*) IS_DEBIAN=true ;;
        *) ;;
    esac
    log --info "Detected OS: id=$OS_ID id_like=$OS_ID_LIKE rpm=$IS_RPM debian=$IS_DEBIAN"
}

# -----------------------------------------------------------------------------
# Logrotate and logrotate.timer (rsyslog logs, hourly)
# -----------------------------------------------------------------------------

install_logrotate_config() {
    local ts backup_dir
    ts=$(date +%Y%m%d%H%M%S)
    backup_dir="/root/logrotate-backup-${ts}"
    mkdir -p "$backup_dir"

    for f in /etc/logrotate.d/all_logs /etc/logrotate.d/rsyslog; do
        if [ -f "$f" ]; then
            cp -a "$f" "$backup_dir/" || true
            log --info "Backed up $f to $backup_dir"
        fi
    done
    rm -f /etc/logrotate.d/all_logs 2>/dev/null || true

    cat > /etc/logrotate.d/rsyslog <<'EOF'
/var/log/messages
/var/log/secure
/var/log/cron
/var/log/maillog
/var/log/spooler {
    hourly
    maxsize 1G
    rotate 48
    missingok
    notifempty
    compress
    delaycompress
    dateext
    dateformat -%Y%m%d%H
    create 0640 root adm
    sharedscripts
    postrotate
        /usr/bin/systemctl kill -s HUP rsyslog.service >/dev/null 2>&1 || true
    endscript
}
EOF
    log --info "Wrote /etc/logrotate.d/rsyslog (hourly, maxsize 1G, HUP postrotate)."

    mkdir -p /etc/systemd/system/logrotate.timer.d
    cat > /etc/systemd/system/logrotate.timer.d/hourly.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=hourly
AccuracySec=1m
EOF
    systemctl daemon-reload 2>/dev/null || true
    systemctl restart logrotate.timer 2>/dev/null || true
    log --info "Configured logrotate.timer for hourly runs."

    local lr_debug
    lr_debug=$(logrotate -d /etc/logrotate.conf 2>&1) || true
    if echo "$lr_debug" | grep -qiE 'duplicate log entry|error:'; then
        log --warn "logrotate -d reported possible problems; review output:"
        echo "$lr_debug" | while read -r line; do log --warn "  $line"; done
    fi
}

install_dnf_keepcache_false() {
    [ -f /etc/dnf/dnf.conf ] || return 0
    if grep -qE '^[[:space:]]*keepcache[[:space:]]*=' /etc/dnf/dnf.conf; then
        sed -i 's/^[[:space:]]*keepcache[[:space:]]*=.*/keepcache=False/' /etc/dnf/dnf.conf
    else
        echo 'keepcache=False' >> /etc/dnf/dnf.conf
    fi
    log --info "Set keepcache=False in /etc/dnf/dnf.conf"
}

# -----------------------------------------------------------------------------
# /var/log SELinux label (data disk formatted at first boot)
# -----------------------------------------------------------------------------
# cloud-init formats and mounts a new /var/log data disk before any relabel, so the filesystem
# root comes up unlabeled_t. rsyslog, journald, auditd and sshd/PAM then cannot write their logs
# (Entra SSH logins fail), while forwarding to AMA keeps working and hides it. Cheap to check,
# so it runs on every invocation, cron included.
ensure_var_log_selinux_context() {
    command -v selinuxenabled &>/dev/null && selinuxenabled || return 0
    local fixed=false
    if [[ "$(stat -c %C /var/log 2>/dev/null)" != *:var_log_t:* ]]; then
        restorecon -RF /var/log 2>/dev/null && fixed=true
        log --warn "/var/log had the wrong SELinux label; relabeled it."
    fi
    if command -v auditd &>/dev/null && [ ! -d /var/log/audit ]; then
        install -d -m 0700 -o root -g root /var/log/audit
        restorecon -RF /var/log/audit 2>/dev/null || true
        fixed=true
        log --info "Created /var/log/audit."
    fi
    if "$fixed"; then
        systemctl restart systemd-journald 2>/dev/null || true
        systemctl restart rsyslog 2>/dev/null || true
        service auditd restart >/dev/null 2>&1 || true
    fi
}

# -----------------------------------------------------------------------------
# Host firewall: accept syslog on 514/tcp and 514/udp
# -----------------------------------------------------------------------------
# CIS Oracle Linux 9 images (2.0.x) load an nftables ruleset whose input policy is drop and which
# accepts only SSH. Senders and the Azure load balancer probe (168.63.129.16) then get no answer
# on 514 and the relay receives nothing, while tests sent from the host itself still pass.
SYSLOG_PORTS="${SYSLOG_PORTS:-514}"
NFT_SYSLOG_FILE=/etc/nftables/syslog-relay.nft
NFT_BOOT_CONF=/etc/sysconfig/nftables.conf

open_syslog_ports() {
    local port proto
    if command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld 2>/dev/null; then
        for port in $SYSLOG_PORTS; do
            for proto in tcp udp; do
                firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 || true
            done
        done
        firewall-cmd --reload >/dev/null 2>&1 || true
        log --info "firewalld: opened ${SYSLOG_PORTS} tcp/udp."
    fi

    command -v nft &>/dev/null || return 0
    nft list chain inet filter input &>/dev/null || return 0   # no inet filter input chain: nothing filters
    mkdir -p "$(dirname "$NFT_SYSLOG_FILE")"
    {
        echo "# Syslog relay: accept syslog from senders and the Azure load balancer probe (bootstrap-syslog-enhanced)."
        for port in $SYSLOG_PORTS; do
            echo "add rule inet filter input tcp dport $port accept"
            echo "add rule inet filter input udp dport $port accept"
        done
    } > "$NFT_SYSLOG_FILE"
    chmod 0600 "$NFT_SYSLOG_FILE"
    # Persist: the nftables service loads $NFT_BOOT_CONF at boot.
    if [ -f "$NFT_BOOT_CONF" ] && ! grep -qF "$NFT_SYSLOG_FILE" "$NFT_BOOT_CONF"; then
        echo "include \"$NFT_SYSLOG_FILE\"" >> "$NFT_BOOT_CONF"
    fi
    # Live: add only the rules that are missing.
    for port in $SYSLOG_PORTS; do
        for proto in tcp udp; do
            if ! nft list chain inet filter input 2>/dev/null | grep -qE "${proto} dport ${port} accept"; then
                nft add rule inet filter input "$proto" dport "$port" accept 2>/dev/null \
                    || log --warn "nftables: could not add ${proto}/${port} rule."
            fi
        done
    done
    if nft -c -f "$NFT_BOOT_CONF" 2>/dev/null; then
        log --info "nftables: ${SYSLOG_PORTS} tcp/udp accepted now and at boot ($NFT_SYSLOG_FILE)."
    else
        log --warn "nftables: $NFT_BOOT_CONF failed its syntax check; review it."
    fi
}

# -----------------------------------------------------------------------------
# /boot: one kernel line, at most BOOT_KERNELS_KEEP versions
# -----------------------------------------------------------------------------
# Oracle Linux images ship two kernel lines (UEK, which boots, and the Red Hat compatible
# kernel, which never does). installonly_limit counts each line separately and never removes
# the running kernel, and relays are rarely rebooted, so /boot (794 MiB on the old image)
# filled with six kernels. Keep only the line that is running, capped at BOOT_KERNELS_KEEP.

BOOT_KERNELS_KEEP="${BOOT_KERNELS_KEEP:-2}"
RHCK_PACKAGES="kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra"

set_dnf_main_option() {
    local key="$1" value="$2" f=/etc/dnf/dnf.conf
    if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$f"; then
        sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|${key}=${value}|" "$f"
    else
        echo "${key}=${value}" >> "$f"
    fi
}

running_uek() { [[ "$(uname -r)" == *uek* ]]; }

vdo_in_use() {
    lsblk -rno FSTYPE 2>/dev/null | grep -qx vdo && return 0
    command -v dmsetup &>/dev/null && dmsetup ls --target vdo 2>/dev/null | grep -qv '^No devices'
}

install_dnf_kernel_policy() {
    [ -f /etc/dnf/dnf.conf ] || return 0
    set_dnf_main_option installonly_limit "$BOOT_KERNELS_KEEP"
    if running_uek && ! vdo_in_use; then
        local current pkg merged
        current=$(sed -nE 's/^[[:space:]]*(excludepkgs|exclude)[[:space:]]*=[[:space:]]*(.*)/\2/p' /etc/dnf/dnf.conf | tail -1)
        merged="$current"
        for pkg in $RHCK_PACKAGES kmod-kvdo; do
            [[ " $merged " == *" $pkg "* ]] || merged="${merged:+$merged }$pkg"
        done
        sed -i -E '/^[[:space:]]*exclude[[:space:]]*=/d' /etc/dnf/dnf.conf
        set_dnf_main_option excludepkgs "$merged"
        log --info "dnf: installonly_limit=$BOOT_KERNELS_KEEP; Red Hat compatible kernel excluded (UEK is running)."
    else
        log --info "dnf: installonly_limit=$BOOT_KERNELS_KEEP."
    fi
}

prune_boot_kernels() {
    command -v dnf &>/dev/null && command -v rpm &>/dev/null || return 0
    local before after rhck plan dependents left old running
    before=$(get_usage_percent /boot)

    if running_uek; then
        # shellcheck disable=SC2086
        rhck=$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' $RHCK_PACKAGES 2>/dev/null | grep -v 'not installed' || true)
        if [ -n "$rhck" ]; then
            if vdo_in_use; then
                log --warn "/boot: VDO volume in use; keeping the Red Hat compatible kernel."
            else
                # shellcheck disable=SC2086
                plan=$(dnf remove --assumeno --disableexcludes=main $rhck 2>&1 || true)
                dependents=$(printf '%s\n' "$plan" | sed -n '/^Removing dependent packages:/,/^Transaction Summary/p' \
                    | awk 'NF>=4 && $1!="Removing" && $1!="Transaction" {print $1}' | grep -vxE 'kmod-kvdo|vdo' || true)
                if [ -n "$dependents" ]; then
                    log --warn "/boot: removing the Red Hat compatible kernel would also remove: $(echo $dependents); skipped."
                else
                    # shellcheck disable=SC2086
                    dnf -y remove --disableexcludes=main $rhck >>"$LOG_FILE" 2>&1 || true
                    # shellcheck disable=SC2086
                    left=$(rpm -q $RHCK_PACKAGES 2>/dev/null | grep -v 'not installed' || true)
                    if [ -z "$left" ]; then
                        log --info "/boot: removed unused Red Hat compatible kernels: $(echo $rhck)"
                    else
                        log --warn "/boot: Red Hat compatible kernels still installed: $(echo $left)"
                    fi
                fi
            fi
        fi
    fi

    # Keep the newest BOOT_KERNELS_KEEP versions of each kernel package, and always the running
    # kernel. (dnf's own --oldinstallonly removed the fallback kernel in testing.)
    running=$(uname -r); running=${running%.*}
    old=$(dnf -q repoquery --installed --installonly --disableexcludes=main \
        --latest-limit=-"$BOOT_KERNELS_KEEP" 2>/dev/null | grep -vF -- "$running" | grep -E '^kernel' || true)
    if [ -n "$old" ]; then
        # shellcheck disable=SC2086
        if dnf -y remove --disableexcludes=main $old >>"$LOG_FILE" 2>&1; then
            log --info "/boot: removed old kernels: $(echo $old)"
        else
            log --warn "/boot: removing old kernels failed: $(echo $old)"
        fi
    fi

    # kdump builds its own initramfs per kernel and does not remove it with the kernel.
    local img ver
    for img in /boot/initramfs-*kdump.img; do
        [ -f "$img" ] || continue
        ver=${img#/boot/initramfs-}; ver=${ver%kdump.img}
        if [ ! -d "/lib/modules/$ver" ]; then
            rm -f "$img" && log --info "/boot: removed kdump image of removed kernel $ver"
        fi
    done
    after=$(get_usage_percent /boot)
    log --info "/boot: ${before}% -> ${after}% used (running $(uname -r))."
}

# -----------------------------------------------------------------------------
# Cleanup jobs (one-time and cron)
# -----------------------------------------------------------------------------
# Under /var/log: only delete rotated files by mtime; never touch live logs or audit/.

delete_old_or_large_by_creation() {
    local dir="$1"
    local days="${2:-$CLEANUP_DAYS_AGO}"
    local size_mb="${3:-$CLEANUP_LARGE_MB}"
    local name_glob="${4:-}"
    local maxdepth="${5:-}"
    [ -d "$dir" ] || return 0
    local cutoff
    cutoff=$(date -d "${days} days ago" +%s 2>/dev/null) || cutoff=$(($(date +%s) - days * 86400))
    export _cleanup_cutoff="$cutoff" _cleanup_size_mb="$size_mb"
    local find_args=("$dir")
    [ -n "$maxdepth" ] && find_args+=(-maxdepth "$maxdepth")
    [ -n "$name_glob" ] && find_args+=(-name "$name_glob")
    find "${find_args[@]}" -type f -exec sh -c '
        f="$1"
        bt=$(stat -c %W "$f" 2>/dev/null); mt=$(stat -c %Y "$f" 2>/dev/null); sz=$(stat -c %s "$f" 2>/dev/null)
        [ -z "$bt" ] || [ "$bt" = "0" ] && ts="$mt" || ts="$bt"
        old=0; [ -n "$ts" ] && [ "$ts" -lt "$_cleanup_cutoff" ] 2>/dev/null && old=1
        big=0
        if [ -n "$_cleanup_size_mb" ] && [ "$_cleanup_size_mb" -gt 0 ] 2>/dev/null; then
            [ "$sz" -gt $((_cleanup_size_mb * 1024 * 1024)) ] 2>/dev/null && big=1
        fi
        [ "$old" = "1" ] || [ "$big" = "1" ] && rm -f "$f"
    ' _ {} \; 2>/dev/null || true
}

# Delete only rotated filenames under /var/log (not audit), by mtime.
delete_rotated_var_log_by_mtime() {
    local days="${1:-$CLEANUP_DAYS_LOG}"
    [ -d /var/log ] || return 0
    find /var/log -path /var/log/audit -prune -o -type f -regextype posix-extended \
        -regex '.*/[^/]+(-[0-9]{8}([0-9]{2})?(\.gz)?|\.[0-9]+(\.gz)?)$' \
        -mtime +"$days" -print -delete 2>/dev/null | while read -r f; do
        log --info "[cleanup] Removed old rotated log: $f"
    done || true
}

cleanup_ama() {
    log --info "[cleanup] Azure Monitor Agent (events, log, cache) - old or large files only."
    # Only the agent's own logs. events/ is the upload buffer (deleting it drops Sentinel data)
    # and /var/lib/microsoft/azuremonitoragent is agent state.
    delete_old_or_large_by_creation /var/opt/microsoft/azuremonitoragent/log "$CLEANUP_DAYS_AGO" "$CLEANUP_LARGE_MB"
}

cleanup_journal_and_var_log() {
    log --info "[cleanup] systemd journal vacuum and rotated /var/log files (mtime only)."
    journalctl --vacuum-time=2weeks --vacuum-size=500M 2>/dev/null || true
    delete_rotated_var_log_by_mtime "$CLEANUP_DAYS_AGO"
}

cleanup_tmp() {
    log --info "[cleanup] /tmp and /var/tmp (files older than 7 days by creation time)."
    delete_old_or_large_by_creation /tmp "$CLEANUP_DAYS_AGO" 0
    delete_old_or_large_by_creation /var/tmp "$CLEANUP_DAYS_AGO" 0
}

cleanup_boot() {
    local keep="${1:-$KEEP_KERNELS}"
    [ -d /boot ] || return 0
    if command -v dnf &>/dev/null; then
        log --info "[cleanup] /boot: Removing old kernels via dnf installonly (keeping $keep newest)."
        local to_remove
        to_remove=$(dnf repoquery --installonly --latest-limit=-"$keep" -q 2>/dev/null) || true
        if [ -n "$to_remove" ]; then
            echo "$to_remove" | xargs -r dnf remove -y 2>>"$LOG_FILE" || true
        else
            log --info "[cleanup] /boot: No old kernel packages to remove (or dnf repoquery returned nothing)."
        fi
    elif [ -x /usr/bin/package-cleanup ]; then
        log --info "[cleanup] /boot: Removing old kernels via package-cleanup (keeping $keep newest)."
        package-cleanup --oldkernels --count="$keep" -y 2>>"$LOG_FILE" || true
    else
        log --warn "[cleanup] /boot: No dnf or package-cleanup (yum-utils); install yum-utils for old kernel removal."
    fi
}

cleanup_rpm() {
    log --info "[cleanup] RPM: DNF/YUM package cache - official clean + old/large files only."
    dnf clean all 2>/dev/null || true
    yum clean all 2>/dev/null || true
    for cache in /var/cache/dnf /var/cache/yum; do
        delete_old_or_large_by_creation "$cache" "$CLEANUP_DAYS_AGO" 200
    done

    if [ -x /usr/sbin/uptrack-upgrade ]; then
        log --info "[cleanup] RPM: Ksplice / Uptrack - official cleanup + old kernel cache dirs only."
        /usr/sbin/uptrack-upgrade --cleanup 2>/dev/null || true
        find /var/cache/uptrack -maxdepth 5 -type d -regextype posix-extended -regex '.*/Linux/x86_64/[0-9].*' -mtime +"$CLEANUP_DAYS_AGO" -exec rm -rf {} + 2>/dev/null || true
    fi

    cleanup_boot
}

cleanup_debian() {
    log --info "[cleanup] Debian: APT - official clean + old files in cache/lists only."
    apt-get clean 2>/dev/null || true
    apt-get -y autoremove 2>/dev/null || true
    delete_old_or_large_by_creation /var/cache/apt/archives "$CLEANUP_DAYS_AGO" 0
    delete_old_or_large_by_creation /var/lib/apt/lists "$CLEANUP_DAYS_AGO" 0

    if command -v snap &>/dev/null; then
        log --info "[cleanup] Debian: Snap - disabled revisions only; cache old/large files only."
        LANG=C snap list --all 2>/dev/null | awk '/disabled/{print $1, $3}' | while read -r snap rev; do
            [ -n "$snap" ] && snap remove "$snap" --revision="$rev" 2>/dev/null || true
        done
        delete_old_or_large_by_creation /var/lib/snapd/cache "$CLEANUP_DAYS_AGO" 100
    fi
}

cleanup_sysstat_sa() {
    if [ -d /var/log/sa ]; then
        log --info "[cleanup] Sysstat/sar data (keep last 7 days)."
        delete_old_or_large_by_creation /var/log/sa "$CLEANUP_DAYS_AGO" 0 "sa[0-9]*"
        delete_old_or_large_by_creation /var/log/sa "$CLEANUP_DAYS_AGO" 0 "sar[0-9]*"
    fi
}

cleanup_docker_optional() {
    if command -v docker &>/dev/null; then
        log --info "[cleanup] Docker - prune only containers/images older than 7 days."
        docker system prune -f --filter "until=168h" --volumes=false 2>/dev/null || true
    fi
}

cleanup_other_known_dirs() {
    delete_old_or_large_by_creation /var/log/azure "$CLEANUP_DAYS_AGO" 0
    rm -f /var/log/waagent.log.1 /var/log/waagent.log.2 2>/dev/null || true
    # Never clean /var/lib/waagent: it holds the guest agent's state (provisioned marker,
    # certificates, goal state). Deleting it leaves the agent stuck on its next restart.
    delete_old_or_large_by_creation /var/crash 14 0
}

run_disk_cleanup_now() {
    log --info "Running full disk cleanup (OS-aware: RPM/Debian, AMA, journal, logs, tmp, snap, etc.)."
    detect_os

    cleanup_ama
    cleanup_journal_and_var_log
    cleanup_tmp
    cleanup_sysstat_sa
    cleanup_other_known_dirs

    "$IS_RPM" && cleanup_rpm
    "$IS_DEBIAN" && cleanup_debian

    if [ "${CLEANUP_DOCKER:-0}" = "1" ]; then
        cleanup_docker_optional
    fi

    log --info "Disk cleanup finished."
}

restart_services_after_cleanup() {
    log --info "Restarting services after disk cleanup."
    systemctl restart rsyslog 2>/dev/null || true
    systemctl restart dnf-makecache.service 2>/dev/null || true
    systemctl restart uptrack-prefetch.service 2>/dev/null || true
    systemctl restart temp-disk-dataloss-warning.service 2>/dev/null || true
    systemctl restart cloud-init-local.service 2>/dev/null || true
    systemctl restart cloud-init.service 2>/dev/null || true
    systemctl restart cloud-config.service 2>/dev/null || true
    systemctl restart cloud-final.service 2>/dev/null || true
    systemctl restart kdump.service 2>/dev/null || true
    systemctl restart logrotate.service 2>/dev/null || true
    systemctl restart azuremonitoragent.service 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true
    log --info "Service restarts completed."
}

# -----------------------------------------------------------------------------
# Maintenance (--maintenance cron target)
# -----------------------------------------------------------------------------

run_maintenance() {
    log --info "Nightly maintenance started."
    detect_os
    local rsyslog_before="" rsyslog_after="" restart_rsyslog=false

    if command -v rpm &>/dev/null; then
        rsyslog_before=$(rpm -q rsyslog 2>/dev/null || true)
    fi

    if "$IS_RPM"; then
        # Make room in /boot first: a kernel update cannot install into a full /boot.
        install_dnf_kernel_policy
        prune_boot_kernels
        if ! dnf -y upgrade --refresh >>"$LOG_FILE" 2>&1; then
            log --warn "dnf upgrade --refresh failed (continuing with cache clean and journal vacuum)."
        fi
        prune_boot_kernels
        dnf clean packages 2>/dev/null || true
        if [ -x /usr/sbin/uptrack-upgrade ]; then
            /usr/sbin/uptrack-upgrade --cleanup 2>/dev/null || true
        fi
    elif "$IS_DEBIAN"; then
        apt-get -qq update 2>/dev/null || log --warn "apt-get update failed."
        if ! apt-get -y -qq upgrade >>"$LOG_FILE" 2>&1; then
            log --warn "apt-get upgrade failed (continuing with clean and journal vacuum)."
        fi
        apt-get -y autoremove 2>/dev/null || true
        apt-get clean 2>/dev/null || true
    fi

    journalctl --vacuum-time=7d --vacuum-size=100M 2>/dev/null || true

    if command -v rpm &>/dev/null; then
        rsyslog_after=$(rpm -q rsyslog 2>/dev/null || true)
        if [ -n "$rsyslog_before" ] && [ -n "$rsyslog_after" ] && [ "$rsyslog_before" != "$rsyslog_after" ]; then
            restart_rsyslog=true
        fi
    fi

    if "$restart_rsyslog"; then
        log --info "rsyslog package changed ($rsyslog_before -> $rsyslog_after); restarting rsyslog."
        systemctl restart rsyslog 2>/dev/null || true
    fi

    log --info "Nightly maintenance finished."
}

# -----------------------------------------------------------------------------
# AMA watchdog (--ama-watchdog cron target)
# -----------------------------------------------------------------------------

run_ama_watchdog() {
    local need_restart=false
    if ! systemctl is-active --quiet azuremonitoragent 2>/dev/null; then
        log --warn "AMA watchdog: azuremonitoragent is not active."
        need_restart=true
    elif ! ss -ltn 'sport = :28330' 2>/dev/null | grep -q ':28330'; then
        log --warn "AMA watchdog: nothing listening on 127.0.0.1:28330."
        need_restart=true
    fi
    if "$need_restart"; then
        log --info "AMA watchdog: restarting azuremonitoragent."
        systemctl restart azuremonitoragent 2>/dev/null || true
    fi
}

# -----------------------------------------------------------------------------
# Emergency fail-safe: monitor key mounts; special handling for /var/log
# -----------------------------------------------------------------------------

DISK_THRESHOLD_PERCENT="${DISK_THRESHOLD_PERCENT:-85}"
# Last resort only: above this, rotated messages-* files are truncated (security logs are lost).
VARLOG_TRUNCATE_PERCENT="${VARLOG_TRUNCATE_PERCENT:-95}"

get_usage_percent() {
    local mount="$1"
    local pct
    pct=$(df -P "$mount" 2>/dev/null | awk 'NR==2 {gsub(/%/,""); print $5}')
    echo "${pct:-0}"
}

# Deduplicated list of mount points to watch (by filesystem device).
get_monitor_mounts() {
    local candidates=("/" "/var/log" "/var" "/boot")
    local m dev
    declare -A _seen_fs=()
    for m in "${candidates[@]}"; do
        [ -e "$m" ] || continue
        dev=$(df -P "$m" 2>/dev/null | awk 'NR==2 {print $1}')
        [ -z "$dev" ] && continue
        if [ -z "${_seen_fs[$dev]+x}" ]; then
            _seen_fs[$dev]=1
            echo "$m"
        fi
    done
}

emergency_var_log_mount_actions() {
    local mount="/var/log"
    local usage
    usage=$(get_usage_percent "$mount")
    log --warn "FAIL-SAFE: /var/log filesystem at ${usage}% — running logrotate and rotated-file truncation."

    # Wait for a running logrotate (timer) so the forced run does not hit the state-file lock.
    for _ in $(seq 1 120); do case "$(systemctl show -p ActiveState --value logrotate.service 2>/dev/null)" in active|activating|reloading) ;; *) break ;; esac; sleep 5; done
    logrotate -f /etc/logrotate.d/rsyslog 2>/dev/null || true
    usage=$(get_usage_percent "$mount")

    local oldest fsize
    while [ -n "$usage" ] && [ "$usage" -ge "$VARLOG_TRUNCATE_PERCENT" ]; do
        oldest=$(find /var/log -maxdepth 1 -type f -regextype posix-extended \
            -regex '.*/messages(-[0-9]{8}([0-9]{2})?|\..*)(\.gz)?$' ! -name 'messages-emergency-*' \
            -printf '%T@ %p\n' 2>/dev/null | sort -n | head -1 | cut -d' ' -f2-)
        [ -z "$oldest" ] && break
        [ "$oldest" = "/var/log/messages" ] && break
        fsize=$(stat -c %s "$oldest" 2>/dev/null || echo 0)
        truncate -s 0 "$oldest" 2>/dev/null || rm -f "$oldest" 2>/dev/null || true
        log --warn "FAIL-SAFE: truncated $oldest (was ${fsize} bytes)"
        usage=$(get_usage_percent "$mount")
    done

    if [ -f /var/log/messages ]; then
        local msg_size fs_blocks fs_bytes msg_pct
        msg_size=$(stat -c %s /var/log/messages 2>/dev/null || echo 0)
        fs_blocks=$(df -P /var/log 2>/dev/null | awk 'NR==2 {print $2}')
        fs_bytes=$((fs_blocks * 1024))
        if [ "$fs_bytes" -gt 0 ]; then
            msg_pct=$((msg_size * 100 / fs_bytes))
            if [ "$msg_pct" -ge 50 ] && [ "$(get_usage_percent /var/log)" -ge "$VARLOG_TRUNCATE_PERCENT" ]; then
                local emerg_file
                emerg_file="/var/log/messages-emergency-$(date +%Y%m%d%H)"
                log --warn "FAIL-SAFE: live /var/log/messages is ${msg_pct}% of filesystem; saving tail 1GiB to $emerg_file and truncating."
                tail -c 1073741824 /var/log/messages >"$emerg_file" 2>/dev/null || true
                truncate -s 0 /var/log/messages 2>/dev/null || true
                /usr/bin/systemctl kill -s HUP rsyslog.service >/dev/null 2>&1 || true
            fi
        fi
    fi
}

mounts_above_threshold() {
    local mount usage
    while IFS= read -r mount; do
        [ -z "$mount" ] && continue
        [ "$mount" = "/boot" ] && continue   # a service restart cannot free /boot
        usage=$(get_usage_percent "$mount")
        if [ -n "$usage" ] && [ "$usage" -ge "$DISK_THRESHOLD_PERCENT" ]; then
            return 0
        fi
    done < <(get_monitor_mounts)
    return 1
}

run_emergency_cleanup_if_needed() {
    local any_high=false
    local mount usage vl_usage

    while IFS= read -r mount; do
        [ -z "$mount" ] && continue
        usage=$(get_usage_percent "$mount")
        if [ -n "$usage" ] && [ "$usage" -ge "$DISK_THRESHOLD_PERCENT" ]; then
            any_high=true
            log --warn "FAIL-SAFE: $mount at ${usage}% (threshold ${DISK_THRESHOLD_PERCENT}%)."
        fi
    done < <(get_monitor_mounts)

    if ! "$any_high"; then
        return 0
    fi

    vl_usage=$(get_usage_percent "/var/log")
    if [ -n "$vl_usage" ] && [ "$vl_usage" -ge "$DISK_THRESHOLD_PERCENT" ]; then
        emergency_var_log_mount_actions
    fi

    if [ "$(get_usage_percent /boot)" -ge "$DISK_THRESHOLD_PERCENT" ]; then
        log --warn "FAIL-SAFE: /boot at $(get_usage_percent /boot)% — removing old and unused kernels."
        install_dnf_kernel_policy
        prune_boot_kernels
    fi

    log --warn "FAIL-SAFE: running general disk cleanup."
    run_disk_cleanup_now
    journalctl --vacuum-time=7d --vacuum-size=100M 2>/dev/null || true

    if mounts_above_threshold; then
        log --warn "FAIL-SAFE: restarting services to release handles."
        restart_services_after_cleanup
    fi
    log --info "FAIL-SAFE: emergency pass completed."
}

# -----------------------------------------------------------------------------
# Cron: legacy root crontab cleanup + /etc/cron.d/bootstrap-syslog-enhanced
# -----------------------------------------------------------------------------

remove_legacy_cron_jobs() {
    local current filtered
    current=$(crontab -l 2>/dev/null) || return 0
    filtered=$(printf '%s\n' "$current" | grep -v -F 'find /var/log -type f -mtime +3' \
        | grep -v -F 'find /var/log -type f -exec bash' \
        | grep -v -F 'systemctl restart azuremonitoragent' \
        | grep -v -F 'dnf -y update --refresh' \
        | grep -v -F '/usr/bin/dnf -y update --refresh' \
        | grep -v -F 'apt-get -qq update && apt-get -y -qq upgrade' \
        | grep -v -F 'bootstrap-syslog-enhanced' \
        | grep -v -F 'dnf clean packages' \
        | grep -v -F '# Nightly updates; the package cache is cleared' \
        | grep -v '/var/log/maintenance.log' || true)
    if [ "$(printf '%s\n' "$current" | grep -c . || true)" != "$(printf '%s\n' "$filtered" | grep -c . || true)" ]; then
        printf '%s\n' "$filtered" | crontab -
        log --info "Removed legacy entries from root crontab."
    else
        log --info "No legacy root crontab entries to remove."
    fi
}

install_ama_watchdog() {
    # Cron invokes $INSTALLED_SCRIPT --ama-watchdog (see install_cron_d_file).
    log --info "AMA watchdog: cron will run --ama-watchdog every 15 minutes."
}

install_cron_d_file() {
    local s="$INSTALLED_SCRIPT"
    install_ama_watchdog
    cat > /etc/cron.d/bootstrap-syslog-enhanced <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Disk cleanup (daily)
0 2 * * * root $s --disk-cleanup $CRON_LOGGER_PIPE

# Nightly maintenance
0 3 * * * root $s --maintenance $CRON_LOGGER_PIPE

# Emergency disk check (every 6 hours)
30 */6 * * * root $s --emergency $CRON_LOGGER_PIPE

# AMA watchdog (restart only if agent down or port 28330 not listening)
*/15 * * * * root $s --ama-watchdog $CRON_LOGGER_PIPE
EOF
    chmod 0644 /etc/cron.d/bootstrap-syslog-enhanced
    log --info "Installed /etc/cron.d/bootstrap-syslog-enhanced"
}

enable_crond() {
    if ! command -v systemctl &>/dev/null; then
        return 0
    fi
    if systemctl list-units --type=service 2>/dev/null | grep -q 'cron\.service'; then
        systemctl enable cron 2>/dev/null || true
        systemctl start cron 2>/dev/null || true
        log --info "cron (Debian) enabled and started."
    else
        systemctl enable crond 2>/dev/null || true
        systemctl start crond 2>/dev/null || true
        log --info "crond (RPM) enabled and started."
    fi
}

# -----------------------------------------------------------------------------
# Fix-existing hosts (no AMA reinstall)
# -----------------------------------------------------------------------------

# The old cleanup deleted /var/lib/waagent/provisioned. Without it the guest agent treats
# the VM as new on restart and waits forever for ovf-env.xml. Recreate it with the value the
# agent writes itself: the SMBIOS UUID with its first three groups byte-swapped.
ensure_waagent_provisioned_marker() {
    local f=/var/lib/waagent/provisioned uuid a b c d e
    [ -d /var/lib/waagent ] || return 0
    [ -f "$f" ] && return 0
    [ -r /sys/class/dmi/id/product_uuid ] || { log --warn "waagent: no SMBIOS UUID; cannot restore $f"; return 0; }
    uuid=$(tr 'A-F' 'a-f' < /sys/class/dmi/id/product_uuid)
    IFS=- read -r a b c d e <<< "$uuid"
    _swap() { echo "$1" | sed -E 's/(..)/\1 /g' | awk '{for(i=NF;i>0;i--) printf "%s",$i}'; }
    printf '%s' "$(_swap "$a")-$(_swap "$b")-$(_swap "$c")-$d-$e" > "$f" && chmod 0644 "$f"
    log --warn "waagent: restored missing $f (deleted by an earlier cleanup)."
}

run_fix_existing() {
    log --info "--fix-existing: logrotate, cron, dnf keepcache, disk check (no AMA reinstall)."
    install_script_to_sbin
    ensure_waagent_provisioned_marker
    open_syslog_ports
    install_logrotate_config
    remove_legacy_cron_jobs
    install_cron_d_file
    install_dnf_keepcache_false
    install_dnf_kernel_policy
    prune_boot_kernels
    enable_crond
    run_emergency_cleanup_if_needed
    log --info "--fix-existing completed."
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

usage() {
    echo "Usage: $0 [options]"
    echo ""
    echo "Installs CEF/Syslog or AMA forwarder (when ports 514/6514 are free), hourly"
    echo "rsyslog logrotate with HUP, cron.d maintenance/watchdog/emergency jobs, and"
    echo "disk fail-safes for syslog relays (rsyslog -> AMA on 127.0.0.1:28330)."
    echo ""
    echo "Options:"
    echo "  --cef              Use CEF collector (requires WORKSPACE_ID and PRIMARY_KEY)."
    echo "  --ama              Use Azure Sentinel Syslog AMA forwarder (default)."
    echo "  --fix-existing     On an installed host: open 514 in the host firewall, logrotate, cron.d, dnf keepcache, /boot kernel cap, disk check (no AMA reinstall)."
    echo "  --disk-cleanup     Run full disk cleanup only."
    echo "  --restart-services After --disk-cleanup, restart key services."
    echo "  --maintenance      Nightly maintenance (dnf/apt, always clean packages cache, journal vacuum)."
    echo "  --ama-watchdog     Restart AMA only if inactive or port 28330 is not listening."
    echo "  --emergency        Check monitored mounts; if above threshold, run fail-safe cleanup."
    echo "  -h                 Show this help."
    echo ""
    echo "Environment:"
    echo "  DISK_THRESHOLD_PERCENT  Emergency trigger (default: 85)."
    echo "  VARLOG_TRUNCATE_PERCENT Last resort: truncate rotated messages-* above this /var/log usage (default: 95)."
    echo "  CLEANUP_DOCKER=1        Include docker prune in disk cleanup."
    echo "  CLEANUP_DAYS_AGO        Cache/agent dirs retention days (default: 7)."
    echo "  CLEANUP_DAYS_LOG        Rotated /var/log retention by mtime (default: 3)."
    echo "  CLEANUP_LARGE_MB        Large-file threshold in agent/cache dirs (default: 100)."
    echo "  KEEP_KERNELS            RPM kernels to keep on /boot (default: 2)."
}

main() {
    require_root
    init_log_file_dir
    ensure_var_log_selinux_context

    local use_cef=false
    local use_ama=true
    local disk_cleanup_only=false
    local restart_after_cleanup=false
    local emergency_only=false
    local maintenance_only=false
    local ama_watchdog_only=false
    local fix_existing=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cef) use_cef=true; use_ama=false ;;
            --ama) use_ama=true; use_cef=false ;;
            --fix-existing) fix_existing=true ;;
            --disk-cleanup) disk_cleanup_only=true ;;
            --restart-services) restart_after_cleanup=true ;;
            --maintenance) maintenance_only=true ;;
            --ama-watchdog) ama_watchdog_only=true ;;
            --emergency) emergency_only=true ;;
            -h|--help) usage; exit 0 ;;
            *) log --warn "Unknown option: $1" ;;
        esac
        shift
    done

    if "$ama_watchdog_only"; then
        run_ama_watchdog
        return 0
    fi

    if "$maintenance_only"; then
        run_maintenance
        return 0
    fi

    if "$emergency_only"; then
        log --info "Emergency fail-safe check (threshold ${DISK_THRESHOLD_PERCENT}%)."
        run_emergency_cleanup_if_needed
        return 0
    fi

    if "$disk_cleanup_only"; then
        log --info "Disk-cleanup-only mode."
        run_disk_cleanup_now
        [[ "$restart_after_cleanup" == true ]] && restart_services_after_cleanup
        log --info "Disk cleanup completed."
        return 0
    fi

    if "$fix_existing"; then
        run_fix_existing
        return 0
    fi

    log --info "bootstrap-syslog-enhanced.sh started (cef=$use_cef ama=$use_ama)."

    install_script_to_sbin

    if "$use_cef"; then
        install_cef_collector
    elif "$use_ama"; then
        install_ama_forwarder
    fi
    open_syslog_ports

    run_disk_cleanup_now
    install_logrotate_config
    remove_legacy_cron_jobs
    install_cron_d_file
    install_dnf_keepcache_false
    install_dnf_kernel_policy
    prune_boot_kernels
    enable_crond
    run_emergency_cleanup_if_needed

    log --info "bootstrap-syslog-enhanced.sh completed."
}

main "$@"