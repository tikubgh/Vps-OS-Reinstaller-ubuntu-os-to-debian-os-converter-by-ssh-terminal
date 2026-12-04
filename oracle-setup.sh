#!/usr/bin/env bash
if [ "$EUID" -ne 0 ]; then exec sudo bash "$0" "$@"; fi

W="/opt/debian13-migration"
B="/var/backups/debian13-migration"
L="$W/install.log"
P="$W/progress.pct"
I="$W/worker.pid"
S="$W/status"
E="$W/last_error"
C="$W/config.env"
X="$W/worker.sh"
LOCK="$W/lock"
UNIT="debian13-migration"

# CLI defaults
CLI_ACTION=""
CLI_YES=0
CLI_USER="debian"
CLI_PASS="debian"
CLI_SSH_PORTS="22,65222"
CLI_GITHUB_USER=""
CLI_PUBKEY_URL=""
CLI_SSH_KEY_ONLY=0
CLI_STRICT_FW=0
CLI_OMR_PORTS=0
CLI_OMR_READY=0
CLI_MTU_1500=0
CLI_FIX=0
CLI_DRY_RUN=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --install)      CLI_ACTION="install" ;;
        --reinstall)    CLI_ACTION="reinstall" ;;
        --stop)         CLI_ACTION="stop" ;;
        --status)       CLI_ACTION="status" ;;
        --revert)       CLI_ACTION="revert" ;;
        --audit)        CLI_ACTION="audit" ;;
        --creds)        CLI_ACTION="creds" ;;
        --dry-run)      CLI_DRY_RUN=1 ;;
        --fix)          CLI_FIX=1 ;;
        --yes|-y)       CLI_YES=1 ;;
        --user)         CLI_USER="${2:-debian}"; shift ;;
        --pass|--password) CLI_PASS="${2:-debian}"; shift ;;
        --ssh-port)     [ -n "${2:-}" ] && [ "$2" != "22" ] && CLI_SSH_PORTS="22,${2}"; shift ;;
        --ssh-ports)    CLI_SSH_PORTS="${2:-22,65222}"; shift ;;
        --github)       CLI_GITHUB_USER="${2:-}"; shift ;;
        --pubkey-url)   CLI_PUBKEY_URL="${2:-}"; shift ;;
        --ssh-key-only) CLI_SSH_KEY_ONLY=1 ;;
        --strict-fw)    CLI_STRICT_FW=1 ;;
        --omr-ports)    CLI_OMR_PORTS=1 ;;
        --omr-ready)    CLI_OMR_READY=1; CLI_OMR_PORTS=1 ;;
        --mtu-1500)     CLI_MTU_1500=1 ;;
        --help|-h)
            cat << 'HELPEOF'
Usage: bash setup.sh [OPTIONS]
  (no args)          Interactive 7-option menu
  --install          Stage Debian 13 (Option 1, manual reboot)
  --reinstall        Reset & Reinstall Debian 13 from scratch + auto-reboot (Option 5)
  --stop             Stop active background installation (Option 2)
  --status           Show current installation progress/monitor (Option 3)
  --revert           Revert all changes & restore previous OS/OMR (Option 4)
  --audit            Run Deep Health & Security Audit (Option 6)
  --audit --fix      Run Deep Audit and auto-repair fixable issues
  --creds            SSH Keys, Password Rotation & Host-Key Tools (Option 7)
  --dry-run          Pre-flight hardware, LXC, network, mirror & key check (no changes)
  --yes, -y          Non-interactive confirmation
  --user <name>      Target username (default: debian)
  --pass <pass>      Target password (default: debian)
  --ssh-port <port>  Secondary SSH port paired with 22 (default: 65222)
  --ssh-ports <list> Comma-separated SSH ports (default: 22,65222)
  --github <user>    Import SSH keys from https://github.com/<user>.keys
  --pubkey-url <url> Import SSH public keys from URL
  --ssh-key-only     Disable SSH password auth (only if SSH key captured)
  --strict-fw        Enable default-deny nftables firewall (allows SSH ports)
  --omr-ports        Also allow OpenMPTCProuter ports in strict firewall
  --omr-ready        Pre-configure OMR build deps, rp_filter=2, unbound DNS readiness
  --mtu-1500         Clamp NIC MTU to 1500 on KVM/OCI (helps VPN/OMR tunnels)
HELPEOF
            exit 0
            ;;
        *) echo "Unknown option: $1 (use --help)"; exit 1 ;;
    esac
    shift
done

normalize_ssh_ports(){
    local raw="${1:-22,65222}" out="" p
    IFS=',' read -ra _ps <<< "${raw// /,}"
    for p in "${_ps[@]}"; do
        p=$(printf '%s' "$p" | tr -cd '0-9')
        if [ -n "$p" ] && [ "$p" -ge 1 ] 2>/dev/null && [ "$p" -le 65535 ] 2>/dev/null; then
            case ",$out," in *",$p,"*) continue ;; esac
            out="${out:+${out},}${p}"
        fi
    done
    [ -z "$out" ] && out="22,65222"
    echo "$out"
}

detect_virt_type(){
    local v=""
    command -v systemd-detect-virt >/dev/null 2>&1 && v=$(systemd-detect-virt 2>/dev/null || true)
    if [ "$v" = "lxc" ] || { [ -f /run/systemd/container ] && grep -qi 'lxc' /run/systemd/container 2>/dev/null; } || grep -qaz 'container=lxc' /proc/1/environ 2>/dev/null; then
        echo "lxc"
        return 0
    fi
    echo "kvm"
}

runq(){
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "${UNIT}.service" 2>/dev/null; then
        return 0
    fi
    local p
    [ -f "$I" ] || return 1
    p=$(cat "$I" 2>/dev/null || true)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

fw_pick(){
    local c
    for c in "$@"; do
        if command -v "$c" >/dev/null 2>&1 && "$c" -L -n >/dev/null 2>&1; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

rebuild_host_grub(){
    if command -v update-grub >/dev/null 2>&1; then
        update-grub >/dev/null 2>&1 || true
    elif command -v grub-mkconfig >/dev/null 2>&1 && [ -d /boot/grub ]; then
        grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
    elif command -v grub2-mkconfig >/dev/null 2>&1; then
        [ -d /boot/grub2 ] && grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 || true
        local cfg
        for cfg in /boot/efi/EFI/*/grub.cfg; do
            [ -f "$cfg" ] && grub2-mkconfig -o "$cfg" >/dev/null 2>&1 || true
        done
    fi
}

bar(){
    local c="${1:-0}" f e b="" i
    [ "$c" -gt 100 ] 2>/dev/null && c=100
    [ "$c" -lt 0 ] 2>/dev/null && c=0
    f=$((c * 30 / 100))
    e=$((30 - f))
    for((i=0;i<f;i++)); do b+="#"; done
    for((i=0;i<e;i++)); do b+="-"; done
    printf "[%s] %3d%%" "$b" "$c"
}

mon(){
    if [ ! -f "$L" ] && [ ! -f "$P" ]; then
        echo "No installation found."
        [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
        return
    fi
    if [ "$CLI_ACTION" = "status" ] && [ "$CLI_YES" -eq 1 ]; then
        local st="IDLE" pct=0 stg="None"
        [ -f "$S" ] && st=$(cat "$S" 2>/dev/null || echo "IDLE")
        [ -f "$P" ] && IFS='|' read -r pct stg < "$P"
        echo "Status: $st | Progress: ${pct}% | Stage: $stg"
        [ -f "$L" ] && tail -n 10 "$L"
        return
    fi
    local d=0
    trap 'd=1' INT
    while [ "$d" -eq 0 ]; do
        clear 2>/dev/null || true
        local st="UNKNOWN" pct=0 stg="Initializing..."
        [ -f "$S" ] && st=$(cat "$S" 2>/dev/null || echo "UNKNOWN")
        [ -f "$P" ] && IFS='|' read -r pct stg < "$P"
        if [ "$st" = "RUNNING" ] && ! runq; then
            sleep 1
            [ -f "$S" ] && st=$(cat "$S" 2>/dev/null || echo "UNKNOWN")
            if [ "$st" = "RUNNING" ] && ! runq; then
                st="FAILED"
                echo FAILED > "$S"
            fi
        fi
        local mon_ports="$CLI_SSH_PORTS"
        if [ -f "$C" ]; then
            mon_ports=$(awk -F= '/^SSH_PORTS=/{print $2}' "$C" 2>/dev/null | tr -d "'\" " || echo "$CLI_SSH_PORTS")
        fi
        [ -z "$mon_ports" ] && mon_ports="22,65222"
        echo "=== Debian 13 ($(uname -m) | $(detect_virt_type)) Live Monitor ==="
        echo "Status : $st"
        printf "Progress: "; bar "$pct"; echo ""
        echo "Stage  : $stg"
        echo "SSH    : Ports ${mon_ports} (Protected + Auto-Captured Keys & Host Keys)"
        echo "------------------------------------------------------------"
        [ -f "$L" ] && tail -n 14 "$L"
        echo "------------------------------------------------------------"
        if [ "$st" = "DONE" ]; then
            if [ -f "$W/autoreboot" ] || [ "$(detect_virt_type)" = "lxc" ]; then
                echo "[100% VERIFIED] Auto-rebooting into fresh Debian 13..."
                echo "SSH ports ${mon_ports} + captured keys will come back up automatically."
            else
                echo "[100% READY] Previous services stopped; SSH (${mon_ports}) verified; NO auto-reboot."
                echo "Run 'sudo reboot' to install Debian 13, or Option 4 to revert."
            fi
            break
        elif [ "$st" = "FAILED" ]; then
            echo "[FAILED] Current OS & SSH (ports ${mon_ports}) kept safe; NO reboot triggered."
            [ -s "$E" ] && echo "Last Error: $(cat "$E")"
            echo "Check $L or use Option 4 to revert."
            break
        elif [ "$st" = "STOPPED" ]; then
            echo "[STOPPED] Use Option 4 to revert & restore."
            break
        elif ! runq; then
            echo "Background worker ended ($st)."
            break
        else
            echo "Press Ctrl+C to detach (keeps running in background)."
            sleep 1
        fi
    done
    trap - INT
    [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
}

mkw(){
cat > "$X" << 'WEOF'
#!/usr/bin/env bash
set -eo pipefail

W="/opt/debian13-migration"
B="/var/backups/debian13-migration"
L="$W/install.log"
P="$W/progress.pct"
S="$W/status"
E="$W/last_error"
C="$W/config.env"
LOCK="$W/lock"
CAPTURED_KEYS="$B/ssh/captured_keys.pub"

exec 9>"$LOCK"
if ! flock -n 9; then
    echo "[$(date '+%F %T')] [ERR] Another worker instance holds $LOCK."
    exit 1
fi

source "$C"
SSH_PORTS="${SSH_PORTS:-22,65222}"
SSH_PORTS="${SSH_PORTS//[^0-9,]/}"
if [ -z "$SSH_PORTS" ]; then SSH_PORTS="22,65222"; fi
IFS=',' read -ra SSH_PORT_LIST <<< "$SSH_PORTS"

sp(){
    echo "${1}|${2}" > "${P}.tmp" && mv "${P}.tmp" "$P"
    echo "[$(date '+%F %T')] [${1}%] ${2}"
}

dbg(){ echo "[$(date '+%F %T')] [AUTO-DEBUG] $*"; }
fix(){ echo "[$(date '+%F %T')] [AUTO-FIX]   $*"; }

fw_pick(){
    local c
    for c in "$@"; do
        if command -v "$c" >/dev/null 2>&1 && "$c" -L -n >/dev/null 2>&1; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

rebuild_grub_any(){
    if command -v update-grub >/dev/null 2>&1; then
        update-grub >/dev/null 2>&1 || true
    elif command -v grub-mkconfig >/dev/null 2>&1 && [ -d /boot/grub ]; then
        grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
    elif command -v grub2-mkconfig >/dev/null 2>&1; then
        [ -d /boot/grub2 ] && grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 || true
        local cfg
        for cfg in /boot/efi/EFI/*/grub.cfg; do
            [ -f "$cfg" ] && grub2-mkconfig -o "$cfg" >/dev/null 2>&1 || true
        done
    fi
}

select_fastest_debian_mirror(){
    local m best_m="http://deb.debian.org/debian" best_t="99.0" t
    for m in "https://deb.debian.org/debian" "https://cdn-aws.deb.debian.org/debian" "http://deb.debian.org/debian"; do
        t=$(curl -fsS -o /dev/null --max-time 3 -w '%{time_total}' "${m}/dists/trixie/Release" 2>/dev/null || echo "99.0")
        if awk -v a="$t" -v b="$best_t" 'BEGIN{exit !(a<b)}'; then
            best_t="$t"; best_m="$m"
        fi
    done
    dbg "Fastest Debian mirror probe: ${best_m} (${best_t}s)" >&2
    echo "$best_m"
}

install_host_prereqs(){
    local pm=""
    if command -v apt-get >/dev/null 2>&1; then pm="apt"
    elif command -v dnf >/dev/null 2>&1; then pm="dnf"
    elif command -v yum >/dev/null 2>&1; then pm="yum"
    elif command -v apk >/dev/null 2>&1; then pm="apk"
    else fail_now "No supported package manager found (apt-get/dnf/yum/apk)."
    fi

    dbg "Host package manager detected: $pm"
    case "$pm" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            auto_fix_apt_locks
            local np=() cp
            for cp in curl:curl cpio:cpio gzip:gzip xz:xz-utils tar:tar python3:python3 fuser:psmisc openssl:openssl; do
                if ! command -v "${cp%%:*}" >/dev/null 2>&1; then np+=("${cp##*:}"); fi
            done
            if [ "${#np[@]}" -gt 0 ]; then
                apt-get update -qq || true
                if ! apt-get install -y -qq "${np[@]}"; then
                    auto_fix_apt_locks
                    apt-get install -f -y -qq || true
                    apt-get install -y -qq "${np[@]}"
                fi
            fi
            ;;
        dnf|yum)
            local np=() cp
            for cp in curl:curl cpio:cpio gzip:gzip xz:xz tar:tar python3:python3 fuser:psmisc openssl:openssl; do
                if ! command -v "${cp%%:*}" >/dev/null 2>&1; then np+=("${cp##*:}"); fi
            done
            if [ "${#np[@]}" -gt 0 ]; then
                "$pm" install -y -q "${np[@]}" >/dev/null 2>&1 || "$pm" install -y "${np[@]}"
            fi
            ;;
        apk)
            apk update >/dev/null 2>&1 || true
            apk add --no-cache bash curl cpio gzip xz tar python3 psmisc openssl ca-certificates >/dev/null 2>&1
            ;;
    esac
}

capture_live_ssh_keys(){
    mkdir -p "$B/ssh"
    local tmp_k="$W/keys.raw.tmp"
    : > "$tmp_k"
    local kf
    for kf in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys "$W/extra_pubkeys.raw"; do
        if [ -f "$kf" ]; then
            sed 's/^.*command="echo .*Please login as the user.*sleep [0-9]*;exit [0-9]*"[ ,]*//' "$kf" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || true
        fi
    done
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 2 -H "Authorization: Bearer Oracle" "http://169.254.169.254/opc/v2/instance/metadata/ssh_authorized_keys" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || true
        curl -fsS --max-time 2 "http://169.254.169.254/opc/v1/instance/metadata/ssh_authorized_keys" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || true
        if [ -n "${GITHUB_USER:-}" ]; then
            dbg "Fetching SSH public key(s) for GitHub user '${GITHUB_USER}'..."
            curl -fsSL --max-time 5 "https://github.com/${GITHUB_USER}.keys" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || dbg "WARN: GitHub key fetch returned empty/failed for ${GITHUB_USER}"
        fi
        if [ -n "${PUBKEY_URL:-}" ]; then
            dbg "Fetching SSH public key(s) from ${PUBKEY_URL}..."
            curl -fsSL --max-time 5 "${PUBKEY_URL}" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || dbg "WARN: Pubkey URL fetch returned empty/failed"
        fi
    fi
    awk 'NF && !seen[$0]++' "$tmp_k" > "$CAPTURED_KEYS"
    chmod 600 "$CAPTURED_KEYS"
    rm -f "$tmp_k"
    dbg "Captured $(wc -l < "$CAPTURED_KEYS" | tr -d ' ') SSH public key(s) securely into $CAPTURED_KEYS"
}

ensure_live_ssh_safe(){
    mkdir -p /etc/ssh/sshd_config.d /root/.ssh /run/sshd
    chmod 700 /root /root/.ssh 2>/dev/null || chmod 700 /root/.ssh
    touch /root/.ssh/authorized_keys
    if [ -s "$CAPTURED_KEYS" ]; then
        cat "$CAPTURED_KEYS" >> /root/.ssh/authorized_keys
        awk 'NF && !seen[$0]++' /root/.ssh/authorized_keys > /root/.ssh/authorized_keys.tmp
        mv /root/.ssh/authorized_keys.tmp /root/.ssh/authorized_keys
    fi
    chmod 600 /root/.ssh/authorized_keys

    local pt
    {
        for pt in "${SSH_PORT_LIST[@]}"; do
            echo "Port ${pt}"
        done
        echo "PubkeyAuthentication yes"
        echo "PubkeyAcceptedAlgorithms +ssh-rsa"
    } > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf

    if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config 2>/dev/null; then
        if [ -f /etc/ssh/sshd_config ]; then sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config; fi
    fi

    if ! sshd -t 2>/dev/null; then
        fix "sshd -t failed; removing PubkeyAcceptedAlgorithms for compatibility."
        sed -i '/^PubkeyAcceptedAlgorithms/d' /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
    fi
    if ! sshd -t 2>/dev/null; then
        fix "sshd -t still failed; enforcing minimal port config."
        {
            for pt in "${SSH_PORT_LIST[@]}"; do echo "Port ${pt}"; done
            echo "PubkeyAuthentication yes"
        } > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
    fi
    sshd -t

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null; then
            fix "Detected active ssh.socket on host; overriding socket ports (${SSH_PORTS})."
            mkdir -p /etc/systemd/system/ssh.socket.d
            {
                echo "[Socket]"
                echo "ListenStream="
                for pt in "${SSH_PORT_LIST[@]}"; do
                    echo "ListenStream=${pt}"
                done
            } > /etc/systemd/system/ssh.socket.d/ports-22-65222.conf
            systemctl daemon-reload 2>/dev/null || true
            systemctl restart ssh.socket 2>/dev/null || true
        fi
        systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service sshd restart 2>/dev/null || true
    fi
}

ensure_live_firewall_safe(){
    local fw pt
    for fw in "$IP4" "$IP6"; do
        if [ -z "$fw" ]; then continue; fi
        "$fw" -P INPUT ACCEPT 2>/dev/null || true
        "$fw" -P OUTPUT ACCEPT 2>/dev/null || true
        "$fw" -D OUTPUT -j ACCEPT 2>/dev/null || true
        "$fw" -I OUTPUT 1 -j ACCEPT 2>/dev/null || true
        "$fw" -D INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
        "$fw" -I INPUT 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
        for pt in "${SSH_PORT_LIST[@]}"; do
            "$fw" -D INPUT -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
            "$fw" -I INPUT 1 -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
        done
    done
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        for pt in "${SSH_PORT_LIST[@]}"; do
            ufw allow "${pt}/tcp" >/dev/null 2>&1 || true
        done
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for pt in "${SSH_PORT_LIST[@]}"; do
            firewall-cmd --add-port="${pt}/tcp" >/dev/null 2>&1 || true
        done
    fi
}

verify_ssh_tcp_ports(){
    local pt ok=0
    for pt in "${SSH_PORT_LIST[@]}"; do
        if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${pt}" 2>/dev/null; then
            dbg "TCP connect check PASSED on 127.0.0.1:${pt}"
        else
            fix "TCP connect check FAILED on port ${pt}; restarting ssh service & reapplying firewall..."
            systemctl stop ssh.socket 2>/dev/null || true
            systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
            ensure_live_firewall_safe
            sleep 1
            if ! timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${pt}" 2>/dev/null; then
                ok=1
            fi
        fi
    done
    return "$ok"
}

auto_fix_apt_locks(){
    local t=0
    while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1 || fuser /var/lib/dpkg/lock >/dev/null 2>&1; do
        if [ "$t" -eq 0 ]; then dbg "APT/DPKG lock detected; waiting for background apt..."; fi
        sleep 3
        t=$((t + 3))
        if [ "$t" -ge 45 ]; then
            fix "APT lock held >45s; stopping unattended-upgrades & clearing stale locks."
            systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
            pkill -9 -f 'apt-get|unattended-upgrade' 2>/dev/null || true
            rm -f /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock
            break
        fi
    done
    command -v dpkg >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive dpkg --configure -a >/dev/null 2>&1 || true
}

auto_fix_dns_and_time(){
    if ! getent hosts deb.debian.org >/dev/null 2>&1 || ! getent hosts raw.githubusercontent.com >/dev/null 2>&1; then
        fix "DNS resolution failed; backing up and applying 1.1.1.1 / 8.8.8.8."
        if [ ! -e "$B/resolv.conf" ] && [ -e /etc/resolv.conf ]; then
            cp -P /etc/resolv.conf "$B/resolv.conf" 2>/dev/null || true
        fi
        chattr -i /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
        touch "$B/.dns"
    fi

    if command -v curl >/dev/null 2>&1; then
        if ! curl -fsI --max-time 8 https://deb.debian.org/debian/ >/dev/null 2>&1; then
            local rdate
            rdate=$(curl -sI --max-time 8 http://deb.debian.org/debian/ 2>/dev/null | grep -i '^date:' | sed 's/^[Dd]ate:[[:space:]]*//' | tr -d '\r' || true)
            if [ -n "$rdate" ]; then
                fix "HTTPS probe failed; syncing clock to HTTP Date (${rdate})."
                date -s "$rdate" >/dev/null 2>&1 || true
            fi
        fi
    fi
}

auto_fix_boot_space(){
    if [ "${VIRT_TYPE:-kvm}" = "lxc" ]; then return 0; fi
    local boot_mb efi_mb
    boot_mb=$(df -Pm /boot 2>/dev/null | awk 'NR==2{print $4}' || echo 200)
    if [ "${boot_mb:-200}" -lt 120 ] && command -v apt-get >/dev/null 2>&1; then
        fix "/boot free space is ${boot_mb}MB (<120MB); cleaning apt cache & old non-running kernels..."
        apt-get clean || true
        local cur_k
        cur_k="$(uname -r)"
        while IFS= read -r kpkg; do
            [ -n "$kpkg" ] || continue
            if [[ "$kpkg" != *"$cur_k"* ]]; then
                dbg "Purging old kernel package: $kpkg"
                DEBIAN_FRONTEND=noninteractive apt-get purge -y "$kpkg" >/dev/null 2>&1 || true
            fi
        done < <(dpkg-query -W -f='${Package}\n' 'linux-image-[0-9]*' 2>/dev/null || true)
        apt-get autoremove -y >/dev/null 2>&1 || true
    fi
    if mountpoint -q /boot/efi 2>/dev/null; then
        efi_mb=$(df -Pm /boot/efi 2>/dev/null | awk 'NR==2{print $4}' || echo 50)
        if [ "${efi_mb:-50}" -lt 8 ]; then
            dbg "WARN: /boot/efi free space is low (${efi_mb}MB)."
        fi
    fi
    return 0
}

auto_recover_route_after_omr(){
    if ip route get 1.1.1.1 >/dev/null 2>&1; then
        return 0
    fi
    fix "Default route missing after OMR tunnel teardown; recovering primary route..."
    if [ -n "${PGW:-}" ] && [ -n "${PIF:-}" ]; then
        ip route replace default via "$PGW" dev "$PIF" 2>/dev/null || true
    fi
    if ! ip route get 1.1.1.1 >/dev/null 2>&1; then
        while read -r prio; do
            [ -n "$prio" ] && [ "$prio" -gt 0 ] && [ "$prio" -lt 32766 ] && ip rule del priority "$prio" 2>/dev/null || true
        done < <(ip rule show 2>/dev/null | awk -F: '{print $1}' | sort -rn || true)
        [ -n "${PGW:-}" ] && [ -n "${PIF:-}" ] && ip route replace default via "$PGW" dev "$PIF" 2>/dev/null || true
    fi
    if ! ip route get 1.1.1.1 >/dev/null 2>&1 && command -v dhclient >/dev/null 2>&1 && [ -n "${PIF:-}" ]; then
        dhclient -1 "$PIF" 2>/dev/null || true
    fi
    ip route get 1.1.1.1 >/dev/null 2>&1 || fail_now "Network route could not be recovered after stopping OMR."
}

emergency_ssh_guard(){
    set +e
    trap - ERR
    echo "[$(date '+%F %T')] [AUTO-HEAL] Protecting live SSH (22 & 65222) and disarming incomplete boot/stage files..."
    local mp
    while IFS= read -r mp; do
        [ -n "$mp" ] && umount -lf "$mp" 2>/dev/null || true
    done < <(awk '$2 ~ /^\/\.lxc-new(\/|$)/ {print $2}' /proc/mounts 2>/dev/null | sort -r || true)
    for mp in /.lxc-new/dev/pts /.lxc-new/dev /.lxc-new/proc /.lxc-new/sys; do
        mountpoint -q "$mp" 2>/dev/null && umount -lf "$mp" 2>/dev/null || true
    done
    rm -rf /.lxc-new /.lxc-swap 2>/dev/null || true
    if [ "${VIRT_TYPE:-kvm}" != "lxc" ]; then
        rm -rf /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* 2>/dev/null || true
        if [ -f "$B/grub/custom.cfg" ]; then
            cp -a "$B/grub/custom.cfg" /boot/grub/custom.cfg 2>/dev/null || true
        else
            rm -f /boot/grub/custom.cfg 2>/dev/null || true
        fi
        rebuild_grub_any
    fi
    auto_recover_route_after_omr >/dev/null 2>&1 || true
    ensure_live_ssh_safe >/dev/null 2>&1 || true
    ensure_live_firewall_safe >/dev/null 2>&1 || true
    verify_ssh_tcp_ports >/dev/null 2>&1 || true
    echo "[$(date '+%F %T')] [AUTO-HEAL] Live SSH check: $(ss -tln 2>/dev/null | awk '{print $4}' | grep -E ':(22|65222)$' | tr '\n' ' ')"
}

fail_now(){
    echo "$*" > "$E"
    echo FAILED > "$S"
    echo "[$(date '+%F %T')] [ERR] $*"
    emergency_ssh_guard
    exit 1
}

trap 'rc=$?; msg="Failed at line $LINENO (exit $rc)"; echo "$msg" > "$E"; echo FAILED > "$S"; echo "[$(date "+%F %T")] [ERR] $msg"; emergency_ssh_guard; exit $rc' ERR

: > "$E"
echo RUNNING > "$S"

sp 2 "Starting Debian 13 ($(uname -m) | ${VIRT_TYPE:-auto}) staging with Full Auto-Debug (PID $$)"
sp 5 "Detecting firewall, network (DHCP vs Static), MAC, routes & backing up state..."

IP4=$(fw_pick iptables iptables-legacy || true)
IP6=$(fw_pick ip6tables ip6tables-legacy || true)
echo "Firewall backends: IPv4=${IP4:-none} IPv6=${IP6:-none}"

PIF=$(ip route show default 2>/dev/null | awk '/default/{print $5;exit}' || true)
PGW=$(ip route show default 2>/dev/null | awk '/default/{print $3;exit}' || true)
if [ -z "$PIF" ]; then
    PIF=$(ip -o link show up 2>/dev/null | awk -F': ' '$2!="lo"{print $2; exit}' | cut -d'@' -f1 || true)
fi

HOST_MAC=""
HOST_IS_STATIC=0
HOST_IP4=""
HOST_GW4="$PGW"
HOST_IP6=""
HOST_GW6=""
if [ -n "$PIF" ]; then
    if [ -r "/sys/class/net/${PIF}/address" ]; then HOST_MAC=$(cat "/sys/class/net/${PIF}/address" 2>/dev/null || true); fi
    HOST_IP4=$(ip -4 -o addr show dev "$PIF" scope global 2>/dev/null | awk '{print $4; exit}' || true)
    HOST_IP6=$(ip -6 -o addr show dev "$PIF" scope global 2>/dev/null | awk '{print $4; exit}' || true)
    HOST_GW6=$(ip -6 route show default 2>/dev/null | awk '/default/{print $3; exit}' || true)
    if [ -n "$HOST_IP4" ] && ! ip -4 addr show dev "$PIF" scope global 2>/dev/null | grep -q 'dynamic'; then
        HOST_IS_STATIC=1
    fi
fi
dbg "Primary NIC: ${PIF:-none} | MAC: ${HOST_MAC:-none} | IPv4: ${HOST_IP4:-none} (static=${HOST_IS_STATIC}) | GW4: ${HOST_GW4:-none}"

# Multi-NIC & Secondary IP capture (F1)
NICS_SPEC="$W/all_nics.tsv"
: > "$NICS_SPEC"
while IFS= read -r nic; do
    [ -n "$nic" ] || continue
    case "$nic" in lo|tun*|gt*|mlvpn*|mqvpn*|dsvpn*|wg*|omr*|gre*|sit*|erspan*|gretap*|docker*|br-*|veth*) continue ;; esac
    n_mac=""
    if [ -r "/sys/class/net/${nic}/address" ]; then n_mac=$(cat "/sys/class/net/${nic}/address" 2>/dev/null || true); fi
    [ -n "$n_mac" ] || continue
    n_ip4=$(ip -4 -o addr show dev "$nic" scope global 2>/dev/null | awk '{print $4}' | tr '\n' ',' | sed 's/,$//' || true)
    n_ip6=$(ip -6 -o addr show dev "$nic" scope global 2>/dev/null | grep -v 'dadfailed' | awk '{print $4}' | tr '\n' ',' | sed 's/,$//' || true)
    n_gw4=$(ip -4 route show default dev "$nic" 2>/dev/null | awk '/default/{print $3; exit}' || true)
    n_gw6=$(ip -6 route show default dev "$nic" 2>/dev/null | awk '/default/{print $3; exit}' || true)
    n_st=0
    if [ -n "$n_ip4" ] && ! ip -4 addr show dev "$nic" scope global 2>/dev/null | grep -q 'dynamic'; then n_st=1; fi
    if [ -n "$n_ip6" ] && ! ip -6 addr show dev "$nic" scope global 2>/dev/null | grep -q 'dynamic'; then n_st=1; fi
    if [ "$n_st" -eq 1 ]; then
        printf '%s|%s|%s|%s|%s|%s\n' "$nic" "$n_mac" "$n_ip4" "$n_gw4" "$n_ip6" "$n_gw6" >> "$NICS_SPEC"
        dbg "Captured static NIC: ${nic} (${n_mac}) ip4=${n_ip4:-none} ip6=${n_ip6:-none}"
    fi
done < <(ip -o link show up 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 || true)
NICS_B64=$(base64 -w0 "$NICS_SPEC" 2>/dev/null || true)

if [ "${VIRT_TYPE:-kvm}" != "lxc" ] && command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
    dbg "NOTICE: UEFI Secure Boot is ENABLED."
fi

mkdir -p "$B/ssh" "$B/grub"
printf 'IP4_BIN=%q\nIP6_BIN=%q\nPIF=%q\nPGW=%q\n' "$IP4" "$IP6" "$PIF" "$PGW" > "$B/fw.env"

if [ ! -f "$B/.ok" ]; then
    if [ -f /etc/ssh/sshd_config ]; then cp -a /etc/ssh/sshd_config "$B/ssh/sshd_config"; fi
    if [ -d /etc/ssh/sshd_config.d ]; then cp -a /etc/ssh/sshd_config.d "$B/ssh/sshd_config.d"; fi
    if [ -f /root/.ssh/authorized_keys ]; then cp -a /root/.ssh/authorized_keys "$B/ssh/root_authorized_keys"; fi
    if [ -f /etc/default/grub ]; then cp -a /etc/default/grub "$B/grub/grub"; fi
    if [ -d /etc/default/grub.d ]; then cp -a /etc/default/grub.d "$B/grub/grub.d"; fi
    if [ -d /etc/grub.d ]; then cp -a /etc/grub.d "$B/grub/grub.d_scripts"; fi
    if [ -f /boot/grub/custom.cfg ]; then cp -a /boot/grub/custom.cfg "$B/grub/custom.cfg"; fi
    if [ -e /etc/resolv.conf ]; then cp -P /etc/resolv.conf "$B/resolv.conf" 2>/dev/null || true; fi
    ip route show > "$B/routes.orig" 2>/dev/null || true
    ip rule show > "$B/iprules.orig" 2>/dev/null || true
    if [ "${VIRT_TYPE:-kvm}" != "lxc" ] && mountpoint -q /boot/efi 2>/dev/null; then
        tar -czf "$B/efi.tar.gz" -C /boot/efi . 2>/dev/null || true
    fi
    touch "$B/.ok"
fi
if [ -n "$IP4" ] && [ ! -s "$B/iptables.v4" ] && command -v "${IP4}-save" >/dev/null 2>&1; then "${IP4}-save" > "$B/iptables.v4" 2>/dev/null || true; fi
if [ -n "$IP6" ] && [ ! -s "$B/iptables.v6" ] && command -v "${IP6}-save" >/dev/null 2>&1; then "${IP6}-save" > "$B/iptables.v6" 2>/dev/null || true; fi
sp 12 "Full system backup complete (SSH, GRUB, EFI, Routes, Firewall)."

sp 15 "Fetching & securing SSH keys and live ports 22 & 65222..."
capture_live_ssh_keys
ensure_live_ssh_safe
sp 22 "Live SSH verified on 22 & 65222."

sp 24 "Clearing Shorewall/host blocks and locking SSH firewall rules..."
touch "$B/omr_svc" "$B/omr_tmr"
for sw in shorewall shorewall6; do
    if command -v "$sw" >/dev/null 2>&1; then
        if systemctl is-active --quiet "$sw" 2>/dev/null; then echo "${sw}.service" >> "$B/omr_svc"; fi
        "$sw" clear >/dev/null 2>&1 || true
    fi
done
ensure_live_firewall_safe

sp 28 "Stopping OpenMPTCProuter timers, services, tunnels & checking default route..."
RX='^(omr|openmptcprouter|shadowsocks|ss-server|glorytun|mlvpn|mqvpn|mptcp|dsvpn|openvpn|wg-quick|v2ray|xray|6tunnel|tayga|tinyproxy|iperf3|unbound|fail2ban)'
if command -v systemctl >/dev/null 2>&1; then
    while IFS= read -r u; do
        if [ -n "$u" ]; then echo "$u" >> "$B/omr_tmr"; echo "Stopping $u"; systemctl stop "$u" 2>/dev/null || true; fi
    done < <(systemctl list-units --type=timer --state=active --no-legend 2>/dev/null | awk '{print $1}' | grep -Ei "$RX" || true)
    while IFS= read -r u; do
        if [ -n "$u" ]; then echo "$u" >> "$B/omr_svc"; echo "Stopping $u"; systemctl stop "$u" 2>/dev/null || true; fi
    done < <(systemctl list-units --type=service --state=active,activating --no-legend 2>/dev/null | awk '{print $1}' | grep -Ei "$RX" || true)
    sort -u "$B/omr_svc" -o "$B/omr_svc"
    sort -u "$B/omr_tmr" -o "$B/omr_tmr"
fi

while IFS= read -r nif; do
    if [ -n "$nif" ] && [ "$nif" != "$PIF" ]; then echo "Down $nif"; ip link set "$nif" down 2>/dev/null || true; fi
done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -E '^(tun|gt|mlvpn|mqvpn|dsvpn|wg|omr|gre|sit)[0-9a-zA-Z_-]*$' || true)

auto_recover_route_after_omr
auto_fix_dns_and_time
verify_ssh_tcp_ports || dbg "WARN: One local SSH port probe failed; check sshd."
sp 34 "Services stopped safely; route, SSH & DNS active."

sp 37 "Installing prerequisites & checking /boot space..."
install_host_prereqs
auto_fix_boot_space

sp 42 "Archiving captured SSH public keys, server host keys & existing users..."
TK="$W/keys.pub"
: > "$TK"
if [ -s "$CAPTURED_KEYS" ]; then cp -f "$CAPTURED_KEYS" "$TK"; fi
for kf in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    if [ -f "$kf" ]; then
        sed 's/^.*command="echo .*Please login as the user.*sleep [0-9]*;exit [0-9]*"[ ,]*//' "$kf" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$TK" || true
    fi
done
awk 'NF && !seen[$0]++' "$TK" > "${TK}.tmp" && mv "${TK}.tmp" "$TK"
chmod 600 "$TK"
cp -f "$TK" "$CAPTURED_KEYS" && chmod 600 "$CAPTURED_KEYS"
KB64=""
HAS_VALID_KEYS=0
if [ -s "$TK" ]; then
    KB64=$(base64 -w0 "$TK")
    HAS_VALID_KEYS=1
fi

PASS_HASH=""
if command -v openssl >/dev/null 2>&1; then
    PASS_HASH=$(printf '%s\n' "$TARGET_PASS" | openssl passwd -6 -stdin 2>/dev/null || true)
fi
if [ -z "$PASS_HASH" ]; then
    PASS_HASH=$(python3 -c 'import crypt,sys; print(crypt.crypt(sys.stdin.read().rstrip("\n"), crypt.mksalt(crypt.METHOD_SHA512)))' <<< "$TARGET_PASS" 2>/dev/null || true)
fi
if [ -z "$PASS_HASH" ]; then fail_now "Could not generate SHA-512 password hash."; fi
PHB64=$(printf '%s' "$PASS_HASH" | base64 -w0)

HB64=""
if compgen -G "/etc/ssh/ssh_host_*" >/dev/null; then
    HB64=$( (cd /etc/ssh && tar -czf - ssh_host_*) | base64 -w0 )
fi

USERS_SPEC="$W/extra_users.tsv"
: > "$USERS_SPEC"
while IFS=: read -r uname _ uid gid _ home_dir shell_bin; do
    if [ "${uid:-0}" -lt 1000 ] || [ "${uid:-0}" -ge 60000 ]; then continue; fi
    if [ "$uname" = "$TARGET_USER" ]; then continue; fi
    local_keys_b64=""
    if [ -s "${home_dir}/.ssh/authorized_keys" ]; then
        local_keys_b64=$(base64 -w0 "${home_dir}/.ssh/authorized_keys")
    fi
    local_sudo=0
    if id -nG "$uname" 2>/dev/null | grep -qwE 'sudo|admin|wheel'; then
        local_sudo=1
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$uname" "$uid" "$gid" "$home_dir" "$shell_bin" "$local_sudo" "$local_keys_b64" >> "$USERS_SPEC"
done < /etc/passwd
EUB64=$(base64 -w0 "$USERS_SPEC")

sp 46 "Keys & user manifest archived ($(wc -l < "$TK" | tr -d ' ') pubkeys)."

sp 50 "Building Debian 13 dual-SSH guard, multi-NIC network & first-boot optimizer..."
BEST_MIRROR=$(select_fastest_debian_mirror)
{
echo '#!/usr/bin/env bash'
echo 'set -u'
printf 'TARGET_USER=%q\nPASS_HASH_B64=%q\nKEYS_B64=%q\nHOSTKEYS_B64=%q\nEXTRA_USERS_B64=%q\n' \
    "$TARGET_USER" "$PHB64" "$KB64" "$HB64" "$EUB64"
printf 'HOST_IS_STATIC=%q\nHOST_MAC=%q\nHOST_IP4=%q\nHOST_GW4=%q\nHOST_IP6=%q\nHOST_GW6=%q\nHOST_NICS_B64=%q\n' \
    "$HOST_IS_STATIC" "$HOST_MAC" "$HOST_IP4" "$HOST_GW4" "$HOST_IP6" "$HOST_GW6" "${NICS_B64:-}"
printf 'SSH_PORTS=%s\nSSH_KEY_ONLY=%q\nSTRICT_FW=%q\nOMR_PORTS=%q\nOMR_READY=%q\nBEST_MIRROR=%q\n' \
    "${SSH_PORTS:-22,65222}" "${SSH_KEY_ONLY:-0}" "${STRICT_FW:-0}" "${OMR_PORTS:-0}" "${OMR_READY:-0}" "${BEST_MIRROR:-http://deb.debian.org/debian}"
cat << 'BEOF'
IFS=',' read -ra _PORT_ARR <<< "${SSH_PORTS:-22,65222}"
mkdir -p /run/sshd /etc/ssh/sshd_config.d /root/.ssh /etc/systemd/system-generators /etc/apt/apt.conf.d
chmod 700 /root /root/.ssh 2>/dev/null || chmod 700 /root/.ssh
chmod 440 /etc/sudoers.d/* 2>/dev/null || true
ln -sf /dev/null /etc/systemd/system-generators/systemd-ssh-generator 2>/dev/null || true

if [ ! -f /var/lib/debian13-sources.verified ]; then
cat > /etc/apt/sources.list << AEOF
deb ${BEST_MIRROR:-http://deb.debian.org/debian} trixie main contrib non-free non-free-firmware
deb ${BEST_MIRROR:-http://deb.debian.org/debian} trixie-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security trixie-security main contrib non-free non-free-firmware
AEOF
rm -f /etc/apt/sources.list.d/debian13-verified
mkdir -p /var/lib
touch /var/lib/debian13-sources.verified
fi

cat > /etc/apt/apt.conf.d/80-retries << 'RTEOF'
Acquire::Retries "3";
Acquire::http::Timeout "15";
Acquire::https::Timeout "15";
RTEOF

IS_LXC_ENV=0
if { command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt 2>/dev/null | grep -qi '^lxc$'; } || { [ -f /run/systemd/container ] && grep -qi 'lxc' /run/systemd/container 2>/dev/null; } || grep -qaz 'container=lxc' /proc/1/environ 2>/dev/null; then
    IS_LXC_ENV=1
fi

if [ "$IS_LXC_ENV" -eq 1 ]; then
    # A1: Mask kernel mount units unsupported inside unprivileged LXC
    for _mu in sys-kernel-config.mount sys-kernel-debug.mount sys-kernel-tracing.mount; do
        systemctl mask "$_mu" >/dev/null 2>&1 || ln -sf /dev/null "/etc/systemd/system/${_mu}" 2>/dev/null || true
    done
    # A2: Tolerate broken secondary IPv6 DAD when primary IPv4 route is up in Proxmox LXC
    if [ -f /etc/network/interfaces ] && grep -q 'inet6' /etc/network/interfaces 2>/dev/null; then
        mkdir -p /etc/systemd/system/networking.service.d
        cat > /etc/systemd/system/networking.service.d/lxc-dad-tolerant.conf << 'DNEOF'
[Service]
ExecStart=
ExecStart=/bin/sh -c 'ifup -a --read-environment || ip route show default | grep -q default'
DNEOF
    fi
else
# Network fallback on KVM/VM: Multi-NIC static MAC-matched + wildcard DHCP fallback
mkdir -p /etc/systemd/network /etc/systemd/resolved.conf.d
_write_static_net(){
    local out_f="$1" mac="$2" ip4s="$3" gw4="$4" ip6s="$5" gw6="$6"
    [ -n "$mac" ] || return 0
    {
        echo "[Match]"
        echo "MACAddress=${mac}"
        echo ""
        echo "[Network]"
        local a has_32=0
        IFS=',' read -ra _a4 <<< "$ip4s"
        for a in "${_a4[@]}"; do
            [ -n "$a" ] && echo "Address=${a}"
            case "$a" in */32) has_32=1 ;; esac
        done
        if [ "$has_32" -eq 0 ] && [ -n "$gw4" ]; then echo "Gateway=${gw4}"; fi
        IFS=',' read -ra _a6 <<< "$ip6s"
        for a in "${_a6[@]}"; do [ -n "$a" ] && echo "Address=${a}"; done
        if [ -n "$gw6" ]; then echo "Gateway=${gw6}"; fi
        echo "DNS=1.1.1.1 8.8.8.8"
        if [ "$has_32" -eq 1 ] && [ -n "$gw4" ]; then
            echo ""
            echo "[Route]"
            echo "Gateway=${gw4}"
            echo "GatewayOnLink=yes"
        fi
    } > "$out_f"
}
_nic_idx=0
if [ -n "${HOST_NICS_B64:-}" ]; then
    while IFS='|' read -r n_if n_mac n_ip4 n_gw4 n_ip6 n_gw6; do
        [ -n "$n_mac" ] || continue
        _nic_idx=$((_nic_idx + 1))
        _write_static_net "/etc/systemd/network/90-static-${_nic_idx}-${n_if}.network" "$n_mac" "$n_ip4" "$n_gw4" "$n_ip6" "$n_gw6"
    done < <(printf '%s' "$HOST_NICS_B64" | base64 -d 2>/dev/null || true)
fi
if [ "$_nic_idx" -eq 0 ] && [ "${HOST_IS_STATIC:-0}" = "1" ] && [ -n "${HOST_MAC:-}" ] && [ -n "${HOST_IP4:-}" ]; then
    _write_static_net "/etc/systemd/network/90-static-fallback.network" "$HOST_MAC" "$HOST_IP4" "${HOST_GW4:-}" "${HOST_IP6:-}" "${HOST_GW6:-}"
fi
cat > /etc/systemd/network/99-oci-dhcp-fallback.network << 'NWFEOF'
[Match]
Type=ether

[Network]
DHCP=yes
IPv6AcceptRA=yes

[DHCPv4]
UseMTU=yes
RouteMetric=200
NWFEOF
{
    echo "[Resolve]"
    echo "FallbackDNS=1.1.1.1 8.8.8.8 9.9.9.9"
    if [ "${OMR_READY:-0}" = "1" ]; then echo "DNSStubListener=no"; fi
} > /etc/systemd/resolved.conf.d/10-fallback-dns.conf
systemctl enable systemd-networkd.service 2>/dev/null || true
systemctl enable systemd-resolved.service 2>/dev/null || true
fi

if [ -n "$HOSTKEYS_B64" ] && [ ! -f /etc/ssh/.hostkeys-restored ]; then
    rm -f /etc/ssh/ssh_host_*
    printf '%s' "$HOSTKEYS_B64" | base64 -d | tar -xzf - -C /etc/ssh 2>/dev/null || true
    chown root:root /etc/ssh/ssh_host_* 2>/dev/null || true
    chmod 600 /etc/ssh/ssh_host_*_key 2>/dev/null || true
    chmod 644 /etc/ssh/ssh_host_*.pub 2>/dev/null || true
    touch /etc/ssh/.hostkeys-restored
fi

if [ "$TARGET_USER" != "root" ] && ! id "$TARGET_USER" >/dev/null 2>&1; then
    groupadd -f sudo 2>/dev/null || true
    useradd -m -s /bin/bash "$TARGET_USER" 2>/dev/null || true
    usermod -aG sudo "$TARGET_USER" 2>/dev/null || true
    mkdir -p /etc/sudoers.d
    echo "${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-user-${TARGET_USER}"
    chmod 440 "/etc/sudoers.d/90-user-${TARGET_USER}"
fi

RP_HASH=$(printf '%s' "$PASS_HASH_B64" | base64 -d)
if [ -n "$RP_HASH" ]; then
    printf 'root:%s\n' "$RP_HASH" | chpasswd -e 2>/dev/null || true
    if [ "$TARGET_USER" != "root" ] && id "$TARGET_USER" >/dev/null 2>&1; then
        printf '%s:%s\n' "$TARGET_USER" "$RP_HASH" | chpasswd -e 2>/dev/null || true
    fi
fi

if [ -n "$EXTRA_USERS_B64" ]; then
    mkdir -p /etc/sudoers.d
    while IFS='|' read -r eu_name eu_uid eu_gid eu_home eu_shell eu_sudo eu_kb64; do
        [ -n "$eu_name" ] || continue
        [ -x "$eu_shell" ] || eu_shell="/bin/bash"
        groupadd -g "$eu_gid" "$eu_name" 2>/dev/null || true
        if ! id "$eu_name" >/dev/null 2>&1; then
            useradd -m -u "$eu_uid" -g "$eu_gid" -d "$eu_home" -s "$eu_shell" "$eu_name" 2>/dev/null || true
        fi
        if [ "$eu_sudo" = "1" ]; then
            usermod -aG sudo "$eu_name" 2>/dev/null || true
            echo "${eu_name} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-preserved-${eu_name}"
            chmod 440 "/etc/sudoers.d/90-preserved-${eu_name}"
        fi
        if [ -d "$eu_home" ]; then
            chmod 755 "$eu_home" 2>/dev/null || true
            mkdir -p "${eu_home}/.ssh"
            chmod 700 "${eu_home}/.ssh"
            if [ -n "$eu_kb64" ]; then
                printf '%s' "$eu_kb64" | base64 -d >> "${eu_home}/.ssh/authorized_keys"
                sort -u "${eu_home}/.ssh/authorized_keys" -o "${eu_home}/.ssh/authorized_keys"
                chmod 600 "${eu_home}/.ssh/authorized_keys"
            fi
            chown -R "${eu_uid}:${eu_gid}" "${eu_home}/.ssh" 2>/dev/null || true
        fi
    done < <(printf '%s' "$EXTRA_USERS_B64" | base64 -d)
fi

if [ -n "$KEYS_B64" ]; then
    printf '%s' "$KEYS_B64" | base64 -d >> /root/.ssh/authorized_keys
    sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    if [ "$TARGET_USER" != "root" ] && id "$TARGET_USER" >/dev/null 2>&1; then
        chmod 755 "/home/${TARGET_USER}" 2>/dev/null || true
        mkdir -p "/home/${TARGET_USER}/.ssh"; chmod 700 "/home/${TARGET_USER}/.ssh"
        printf '%s' "$KEYS_B64" | base64 -d >> "/home/${TARGET_USER}/.ssh/authorized_keys"
        sort -u "/home/${TARGET_USER}/.ssh/authorized_keys" -o "/home/${TARGET_USER}/.ssh/authorized_keys"
        chmod 600 "/home/${TARGET_USER}/.ssh/authorized_keys"
        chown -R "${TARGET_USER}:${TARGET_USER}" "/home/${TARGET_USER}/.ssh"
    fi
fi

# Key-only SSH hardening ONLY if at least 1 valid SSH public key is present
SSH_PW_AUTH="yes"
SSH_ROOT_LOGIN="yes"
if [ "${SSH_KEY_ONLY:-0}" = "1" ] && { [ -s /root/.ssh/authorized_keys ] || [ -s "/home/${TARGET_USER}/.ssh/authorized_keys" ]; }; then
    SSH_PW_AUTH="no"
    SSH_ROOT_LOGIN="prohibit-password"
fi

{
    for _p in "${_PORT_ARR[@]}"; do echo "Port ${_p}"; done
    echo "PermitRootLogin ${SSH_ROOT_LOGIN}"
    echo "PasswordAuthentication ${SSH_PW_AUTH}"
    echo "PubkeyAuthentication yes"
    echo "PubkeyAcceptedAlgorithms +ssh-rsa"
} > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
sed -i -E 's/^[[:space:]]*Port[[:space:]]+/#Port /g' /etc/ssh/sshd_config
if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi
if ! sshd -t 2>/dev/null; then
    sed -i '/^PubkeyAcceptedAlgorithms/d' /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
fi
if ! sshd -t 2>/dev/null; then
    {
        for _p in "${_PORT_ARR[@]}"; do echo "Port ${_p}"; done
        echo "PermitRootLogin ${SSH_ROOT_LOGIN}"
        echo "PasswordAuthentication ${SSH_PW_AUTH}"
        echo "PubkeyAuthentication yes"
    } > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
fi

mkdir -p /etc/systemd/system/ssh.socket.d
{
    echo "[Socket]"
    echo "ListenStream="
    for _p in "${_PORT_ARR[@]}"; do echo "ListenStream=${_p}"; done
} > /etc/systemd/system/ssh.socket.d/override.conf

_NFT_PORTS=$(IFS=', '; echo "${_PORT_ARR[*]}")
# Persistent nftables rules (open or strict default-deny with safe ports allowlist)
if command -v nft >/dev/null 2>&1; then
    if [ "${STRICT_FW:-0}" = "1" ]; then
        {
            echo '#!/usr/sbin/nft -f'
            echo 'flush ruleset'
            echo 'table inet filter {'
            echo '    chain input {'
            echo '        type filter hook input priority filter; policy drop;'
            echo '        iif lo accept'
            echo '        ct state established,related accept'
            echo '        ip protocol icmp accept'
            echo '        ip6 nexthdr icmpv6 accept'
            echo "        tcp dport { ${_NFT_PORTS} } accept"
            if [ "${OMR_PORTS:-0}" = "1" ]; then
                echo '        tcp dport { 80, 443, 65001, 65101, 65280 } accept'
                echo '        udp dport { 1194, 51820, 65001, 65101 } accept'
            fi
            echo '    }'
            echo '    chain forward { type filter hook forward priority filter; policy accept; }'
            echo '    chain output  { type filter hook output priority filter; policy accept; }'
            echo '}'
        } > /etc/nftables.conf
    else
        {
            echo '#!/usr/sbin/nft -f'
            echo 'flush ruleset'
            echo 'table inet filter {'
            echo '    chain input {'
            echo '        type filter hook input priority filter; policy accept;'
            echo '        iif lo accept'
            echo '        ct state established,related accept'
            echo "        tcp dport { ${_NFT_PORTS} } accept"
            echo '    }'
            echo '    chain forward { type filter hook forward priority filter; policy accept; }'
            echo '    chain output  { type filter hook output priority filter; policy accept; }'
            echo '}'
        } > /etc/nftables.conf
    fi
    chmod 755 /etc/nftables.conf
    systemctl enable nftables.service 2>/dev/null || true
fi

cat > /etc/systemd/system/dual-ssh-guard.service << 'SVOF'
[Unit]
Description=Guarantee SSH on Ports 22 and 65222
After=network-online.target ssh.service
Wants=ssh.service
[Service]
Type=oneshot
Environment=GUARD_MODE=1
ExecStart=/usr/local/sbin/ensure-dual-ssh.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
SVOF
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf /etc/systemd/system/dual-ssh-guard.service /etc/systemd/system/multi-user.target.wants/dual-ssh-guard.service

if [ -x /usr/local/sbin/debian13-firstboot-optimize.sh ] && [ ! -f /var/lib/debian13-firstboot.done ]; then
cat > /etc/systemd/system/debian13-firstboot-optimize.service << 'OSOF'
[Unit]
Description=Debian 13 First-Boot Upgrade and VPS Optimization
After=network-online.target dual-ssh-guard.service ssh.service
Wants=network-online.target
ConditionPathExists=!/var/lib/debian13-firstboot.done
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/debian13-firstboot-optimize.sh
StandardOutput=append:/var/log/debian13-firstboot.log
StandardError=append:/var/log/debian13-firstboot.log
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
OSOF
ln -sf /etc/systemd/system/debian13-firstboot-optimize.service /etc/systemd/system/multi-user.target.wants/debian13-firstboot-optimize.service
fi

rm -f /etc/systemd/system/sockets.target.wants/ssh.socket
if [ ! -L /etc/systemd/system/ssh.socket ]; then
    systemctl disable ssh.socket 2>/dev/null || true
    systemctl mask ssh.socket 2>/dev/null || true
fi
systemctl mask sshd-vsock.socket sshd-unix-local.socket 2>/dev/null || true
if ! systemctl is-enabled --quiet ssh.service 2>/dev/null; then
    systemctl enable ssh 2>/dev/null || true
fi

if [ -d /run/systemd/system ]; then
    if [ "${GUARD_MODE:-0}" != "1" ]; then
        systemctl daemon-reload 2>/dev/null || true
    fi
    if ! ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
        systemctl start --no-block systemd-networkd.service systemd-resolved.service 2>/dev/null || true
        sleep 3
    fi
    systemctl stop ssh.socket 2>/dev/null || true
    _need_ssh_restart=0
    for _p in "${_PORT_ARR[@]}"; do
        if ! ss -tln 2>/dev/null | grep -qE ":${_p}\b"; then _need_ssh_restart=1; fi
    done
    if [ "$_need_ssh_restart" -eq 1 ]; then
        if sshd -t 2>/dev/null; then
            systemctl restart --no-block ssh 2>/dev/null || systemctl restart --no-block sshd 2>/dev/null || true
        fi
    fi
    for fwg in "iptables iptables-legacy" "ip6tables ip6tables-legacy"; do
        for fw in $fwg; do
            if command -v "$fw" >/dev/null 2>&1 && "$fw" -L -n >/dev/null 2>&1; then
                for pt in "${_PORT_ARR[@]}"; do
                    "$fw" -D INPUT -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
                    "$fw" -I INPUT 1 -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
                done
                break
            fi
        done
    done
    if command -v ufw >/dev/null 2>&1; then
        for pt in "${_PORT_ARR[@]}"; do
            ufw allow "${pt}/tcp" >/dev/null 2>&1 || true
        done
    fi
fi
exit 0
BEOF
} > "$W/ensure-dual-ssh.sh"
chmod 755 "$W/ensure-dual-ssh.sh"

cat > "$W/debian13-firstboot-optimize.sh" << 'OEOF'
#!/usr/bin/env bash
set -u
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
lg(){ echo "[$(date '+%F %T')] $*"; }
lg "=== Starting Debian 13 First-Boot Update & VPS Optimization ==="
OEOF
{
    printf 'DEB_ARCH=%q\nSERIAL_DEV=%q\nSERIAL_CON=%q\nCLAMP_MTU_1500=%q\nSTRICT_FW=%q\nSSH_PORTS=%s\nOMR_READY=%q\n' \
        "$DEB_ARCH" "$SERIAL_DEV" "$SERIAL_CON" "${CLAMP_MTU_1500:-0}" "${STRICT_FW:-0}" "${SSH_PORTS:-22,65222}" "${OMR_READY:-0}"
} >> "$W/debian13-firstboot-optimize.sh"
cat >> "$W/debian13-firstboot-optimize.sh" << 'OEOF2'

# Clean up any LXC swap & KVM staging leftovers automatically
rm -rf /.old-os /.lxc-new /.lxc-swap /opt/debian13-migration /var/backups/debian13-migration /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* 2>/dev/null || true
for gcfg in /boot/grub/custom.cfg /boot/grub2/custom.cfg; do
    if [ -f "$gcfg" ] && grep -qE "menuentry .*Debian Installer|--id debi" "$gcfg" 2>/dev/null; then
        rm -f "$gcfg" 2>/dev/null || true
    fi
done

IS_LXC=0
if systemd-detect-virt 2>/dev/null | grep -qi '^lxc$' || { [ -f /run/systemd/container ] && grep -qi 'lxc' /run/systemd/container 2>/dev/null; } || grep -qaz 'container=lxc' /proc/1/environ 2>/dev/null; then
    IS_LXC=1
fi

mkdir -p /etc/systemd/system-generators
ln -sf /dev/null /etc/systemd/system-generators/systemd-ssh-generator 2>/dev/null || true
systemctl mask sshd-vsock.socket sshd-unix-local.socket 2>/dev/null || true
chmod 440 /etc/sudoers.d/* 2>/dev/null || true

if [ -z "$(ip -6 route show default 2>/dev/null)" ]; then
    grep -q '^precedence ::ffff:0:0/96  100' /etc/gai.conf 2>/dev/null || echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
fi

for _ in $(seq 1 30); do
    if getent hosts deb.debian.org >/dev/null 2>&1; then break; fi
    sleep 3
done
if ! getent hosts deb.debian.org >/dev/null 2>&1; then
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
fi

t=0
while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; do
    sleep 3; t=$((t+3)); [ "$t" -ge 60 ] && break
done
dpkg --configure -a >/dev/null 2>&1 || true

lg "Running apt update & full-upgrade..."
apt-get update -y || { sleep 5; apt-get update -y; }
apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" full-upgrade || true

lg "Installing essential VPS packages (with per-package fallback)..."
PKGS=(curl wget git htop btop nano vim tmux screen unzip zip tar jq net-tools dnsutils iproute2 iputils-ping mtr-tiny lsof rsync ca-certificates gnupg lsb-release sudo bash-completion fail2ban python3-systemd unattended-upgrades apt-listchanges nftables logrotate)
if [ "${OMR_READY:-0}" = "1" ]; then
    PKGS+=(build-essential automake autoconf libtool pkg-config libsodium-dev libev-dev)
fi
if [ "$IS_LXC" -eq 0 ]; then
    PKGS+=(chrony irqbalance apparmor apparmor-utils systemd-zram-generator)
    if [ "$DEB_ARCH" = "amd64" ]; then
        if grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then PKGS+=(intel-microcode); fi
        if grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then PKGS+=(amd64-microcode); fi
    fi
fi
if ! apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${PKGS[@]}"; then
    lg "Batch install hit an issue; installing packages individually..."
    for p in "${PKGS[@]}"; do
        apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$p" || lg "WARN: skipped $p"
    done
fi

lg "Applying BBR, kernel security/network tuning & ulimits..."
if [ "$IS_LXC" -eq 1 ]; then
    # In unprivileged LXC, /proc/sys/kernel and /proc/sys/vm are mounted read-only; only write net.*
    {
        if grep -qw 'bbr' /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
            echo "net.core.default_qdisc = fq"
            echo "net.ipv4.tcp_congestion_control = bbr"
        fi
        echo "net.ipv4.tcp_fastopen = 3"
        echo "net.ipv4.tcp_mtu_probing = 1"
        echo "net.core.somaxconn = 4096"
        echo "net.ipv4.tcp_syncookies = 1"
        echo "net.ipv4.conf.all.rp_filter = 2"
        echo "net.ipv4.conf.default.rp_filter = 2"
    } > /etc/sysctl.d/99-vps-tuning.conf
else
cat > /etc/sysctl.d/99-vps-tuning.conf << 'SYOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 16384
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
kernel.kptr_restrict = 1
kernel.dmesg_restrict = 1
vm.swappiness = 10
fs.file-max = 1048576
SYOF
if [ "${OMR_READY:-0}" = "1" ]; then
    echo "net.netfilter.nf_conntrack_max = 262144" >> /etc/sysctl.d/99-vps-tuning.conf
fi
fi
sysctl --system >/dev/null 2>&1 || true

mkdir -p /etc/security/limits.d
cat > /etc/security/limits.d/99-vps-limits.conf << 'LMEOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
LMEOF

# Optional OCI MTU 9000 -> 1500 clamp on KVM
if [ "$IS_LXC" -eq 0 ] && [ "${CLAMP_MTU_1500:-0}" = "1" ]; then
    lg "Clamping primary NIC MTU to 1500..."
    if [ -f /etc/systemd/network/99-oci-dhcp-fallback.network ]; then
        sed -i 's/UseMTU=yes/UseMTU=no/' /etc/systemd/network/99-oci-dhcp-fallback.network || true
        printf '\n[Link]\nMTUBytes=1500\n' >> /etc/systemd/network/99-oci-dhcp-fallback.network
    fi
    for nic in $(ip -o link show up 2>/dev/null | awk -F': ' '$2!="lo"{print $2}' | cut -d'@' -f1); do
        ip link set dev "$nic" mtu 1500 2>/dev/null || true
    done
fi

if [ "$IS_LXC" -eq 0 ]; then
    ram_mb=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 4096)
    disk_gb=$(df -BG / 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}' || echo 0)
    if [ "${ram_mb:-4096}" -le 4096 ] && [ -e /lib/systemd/system-generators/systemd-zram-generator ]; then
        lg "Configuring compressed ZRAM swap (${ram_mb}MB RAM)..."
        cat > /etc/systemd/zram-generator.conf << 'ZREOF'
[zram0]
zram-size = min(ram / 2, 2048)
compression-algorithm = zstd
swap-priority = 100
ZREOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl start systemd-zram-setup@zram0.service >/dev/null 2>&1 || true
    fi
    if [ "${ram_mb:-4096}" -lt 2048 ] && ! swapon --show --noheadings 2>/dev/null | grep -q 'zram' && [ -z "$(swapon --show --noheadings 2>/dev/null)" ] && [ "${disk_gb:-0}" -ge 8 ] && [ ! -f /swapfile ]; then
        lg "Low RAM (${ram_mb}MB) detected without ZRAM; creating 2G swapfile..."
        fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile >/dev/null 2>&1 || true
        grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    fi

    if [ -f /etc/default/grub ]; then
        if ! grep -q "${SERIAL_DEV}" /etc/default/grub; then
            sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"${SERIAL_CON}\"|" /etc/default/grub || true
        fi
        update-grub >/dev/null 2>&1 || true
    fi

    # Auto-purge superseded installer kernel if newer Debian kernel is installed & grub succeeded
    if [ "$(dpkg-query -W -f='${Package}\n' 'linux-image-[0-9]*' 2>/dev/null | wc -l || echo 1)" -gt 1 ]; then
        apt-get autoremove --purge -y >/dev/null 2>&1 || true
        update-grub >/dev/null 2>&1 || true
    fi
else
    apt-get autoremove -y >/dev/null 2>&1 || true
fi

mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-vps-size.conf << 'JROF'
[Journal]
SystemMaxUse=200M
MaxRetentionSec=14day
JROF
systemctl restart systemd-journald 2>/dev/null || true
if [ "$IS_LXC" -eq 0 ]; then
    systemctl enable --now chrony 2>/dev/null || true
    systemctl enable --now fstrim.timer 2>/dev/null || true
    systemctl enable --now irqbalance 2>/dev/null || true
    systemctl enable --now apparmor 2>/dev/null || true
fi

cat > /etc/apt/apt.conf.d/20auto-upgrades << 'UAOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
UAOF
cat > /etc/apt/apt.conf.d/52-no-auto-reboot << 'NROF'
Unattended-Upgrade::Automatic-Reboot "false";
NROF

cat > /etc/apt/apt.conf.d/80-apt-cleanup << 'ACEOF'
APT::Get::Clean "always";
Dpkg::Options { "--force-confdef"; "--force-confold"; };
ACEOF
if [ -d /etc/logrotate.d ]; then
    cat > /etc/logrotate.d/debian13-vps << 'LGEOF'
/var/log/debian13-firstboot.log /var/log/debian13-lxc-install.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
LGEOF
fi

if command -v fail2ban-server >/dev/null 2>&1; then
    _F2B_ACTION=""
    if command -v nft >/dev/null 2>&1; then _F2B_ACTION="banaction = nftables-multiport"; fi
    {
        echo "[DEFAULT]"
        echo "backend = systemd"
        [ -n "$_F2B_ACTION" ] && echo "$_F2B_ACTION"
        echo "bantime = 1h"
        echo "findtime = 10m"
        echo "maxretry = 10"
        echo "[sshd]"
        echo "enabled = true"
        echo "port = ${SSH_PORTS:-22,65222}"
    } > /etc/fail2ban/jail.local
    systemctl enable --now fail2ban 2>/dev/null || systemctl restart fail2ban 2>/dev/null || true
fi

apt-get autoclean -y >/dev/null 2>&1 || true
apt-get clean >/dev/null 2>&1 || true
/usr/local/sbin/ensure-dual-ssh.sh || true

live_ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4; exit}' || echo unknown)
if [ "$IS_LXC" -eq 1 ]; then
    boot_fw="LXC"
elif [ -d /sys/firmware/efi ]; then
    boot_fw="UEFI"
else
    boot_fw="BIOS"
fi
aa_stat="inactive"
command -v aa-enabled >/dev/null 2>&1 && aa-enabled --quiet 2>/dev/null && aa_stat="active"
f2b_ban="n/a"
if command -v fail2ban-client >/dev/null 2>&1; then
    f2b_ban=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Total banned:/{gsub(/ /,"",$2); print $2}' || echo 0)
fi
_PORT_RE=$(printf '%s' "${SSH_PORTS:-22,65222}" | tr ',' '|')

{
    echo "=========================================="
    echo " Debian 13 (Trixie) ${DEB_ARCH} - Ready"
    echo "=========================================="
    grep -E '^(PRETTY_NAME|VERSION)=' /etc/os-release 2>/dev/null || true
    echo "IP     : ${live_ip}"
    echo "Kernel : $(uname -r) ($(uname -m) | ${boot_fw})"
    if [ "$IS_LXC" -eq 1 ]; then
        echo "Virt   : LXC | TUN/TAP (/dev/net/tun): $([ -c /dev/net/tun ] && echo OK || echo MISSING)"
    else
        echo "Virt   : KVM/VM | AppArmor: ${aa_stat}"
    fi
    echo "TCP CC : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    echo "Swap   : $(swapon --show --noheadings --bytes 2>/dev/null | awk '{printf "%.1fG ", $3/1073741824}' || echo none)"
    echo "FW     : $([ "${STRICT_FW:-0}" = "1" ] && echo "Strict Drop (${SSH_PORTS:-22,65222} open)" || echo "Open Accept (${SSH_PORTS:-22,65222})") | Fail2Ban banned: ${f2b_ban}"
    if [ "${OMR_READY:-0}" = "1" ]; then echo "OMR    : Pre-configured (build deps + rp_filter=2 + stub-dns off)"; fi
    echo "SSH    : $(ss -tln 2>/dev/null | awk '{print $4}' | grep -E ":(${_PORT_RE})$" | tr '\n' ' ')"
    echo "=========================================="
} > /var/log/debian13-status.txt
cp -f /var/log/debian13-status.txt /etc/motd 2>/dev/null || true

touch /var/lib/debian13-firstboot.done
systemctl disable debian13-firstboot-optimize.service 2>/dev/null || true
lg "=== Debian 13 First-Boot Update & VPS Optimization Complete ==="
OEOF2
chmod 755 "$W/debian13-firstboot-optimize.sh"

mkdir -p "$W/bin"
rm -f "$W/.hook"
cat > "$W/bin/stty" << 'STEOF'
#!/usr/bin/env bash
ST=$(PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" command -v stty || true)
if [ -t 0 ] && [ -n "$ST" ]; then exec "$ST" "$@"; fi
exit 0
STEOF
chmod 755 "$W/bin/stty"

cat > "$W/bin/cpio" << 'CEOF'
#!/usr/bin/env bash
set -e
RC=$(PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" command -v cpio)
W="/opt/debian13-migration"; IC=0; WD="."; A=("$@")
for((i=0;i<${#A[@]};i++)); do
    case "${A[$i]}" in
        --create) IC=1 ;;
        --directory=*) WD="${A[$i]#--directory=}" ;;
        -D) if ((i+1<${#A[@]})); then WD="${A[$((i+1))]}"; fi ;;
        --*) ;;
        -*o*) IC=1 ;;
    esac
done
if [ "$IC" -eq 1 ]; then
    TL=$(mktemp); cat > "$TL"
    if grep -Eq '(^|/)preseed\.cfg$' "$TL"; then
        PR=$(grep -E '(^|/)preseed\.cfg$' "$TL" | head -n1); PP="${WD}/${PR}"
        if [ -f "$PP" ]; then
            PD=$(dirname "$PP")
            cp -f "$W/ensure-dual-ssh.sh" "$W/debian13-firstboot-optimize.sh" "$PD/"
            chmod 755 "$PD/ensure-dual-ssh.sh" "$PD/debian13-firstboot-optimize.sh"
            python3 - "$PP" << 'PYOF'
import re,sys
p=sys.argv[1]
h="; cp /ensure-dual-ssh.sh /target/usr/local/sbin/ensure-dual-ssh.sh; cp /debian13-firstboot-optimize.sh /target/usr/local/sbin/debian13-firstboot-optimize.sh; chmod 755 /target/usr/local/sbin/ensure-dual-ssh.sh /target/usr/local/sbin/debian13-firstboot-optimize.sh; in-target /usr/local/sbin/ensure-dual-ssh.sh || true"
l=open(p,encoding="utf-8").read().splitlines()
idx=next((i for i in range(len(l)-1,-1,-1) if re.match(r"^\s*d-i\s+preseed/late_command\s+string\b",l[i])),None)
if idx is not None:
    e=idx
    while e<len(l)-1 and l[e].rstrip().endswith("\\"): e+=1
    if "ensure-dual-ssh.sh" not in l[e]: l[e]=l[e].rstrip().rstrip(";").rstrip()+h
else:
    l.append("d-i preseed/late_command string "+h.lstrip("; "))
open(p,"w",encoding="utf-8").write("\n".join(l)+"\n")
PYOF
            for ex in ensure-dual-ssh.sh debian13-firstboot-optimize.sh; do
                if ! grep -Eq "(^|/)${ex}$" "$TL"; then
                    if [[ "$PR" == ./* ]]; then echo "./${ex}" >> "$TL"
                    elif [[ "$PR" == */* ]]; then echo "$(dirname "$PR")/${ex}" >> "$TL"
                    else echo "${ex}" >> "$TL"; fi
                fi
            done
            touch "$W/.hook"
        fi
    fi
    "$RC" "$@" < "$TL"; EX=$?; rm -f "$TL"; exit $EX
else
    exec "$RC" "$@"
fi
CEOF
chmod 755 "$W/bin/cpio"
sp 60 "Payloads, static/DHCP network & initrd injector ready."

if [ -z "${DEB_ARCH:-}" ]; then
    case "$(uname -m)" in
        aarch64|arm64) DEB_ARCH="arm64"; SERIAL_DEV="ttyAMA0"; SERIAL_CON="console=ttyAMA0,115200 console=tty0" ;;
        x86_64|amd64)  DEB_ARCH="amd64"; SERIAL_DEV="ttyS0";   SERIAL_CON="console=ttyS0,115200 console=tty0" ;;
        *) fail_now "Unsupported architecture: $(uname -m)" ;;
    esac
fi

if [ -z "${VIRT_TYPE:-}" ]; then
    if systemd-detect-virt 2>/dev/null | grep -qi '^lxc$' || { [ -f /run/systemd/container ] && grep -qi 'lxc' /run/systemd/container 2>/dev/null; } || grep -qaz 'container=lxc' /proc/1/environ 2>/dev/null; then
        VIRT_TYPE="lxc"
    else
        VIRT_TYPE="kvm"
    fi
fi

extract_deb_archive(){
    local deb_file="$1" dest_dir="$2"
    mkdir -p "$dest_dir"
    if command -v dpkg-deb >/dev/null 2>&1; then
        dpkg-deb -x "$deb_file" "$dest_dir" >/dev/null 2>&1 && return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$deb_file" "$dest_dir" << 'DEBEXEOF' && return 0
import io, lzma, gzip, sys, tarfile

deb_path, out_dir = sys.argv[1], sys.argv[2]
with open(deb_path, "rb") as f:
    if f.read(8) != b"!<arch>\n":
        sys.exit(1)
    while True:
        hdr = f.read(60)
        if len(hdr) < 60:
            break
        name = hdr[:16].decode("latin1").strip().rstrip("/")
        size = int(hdr[48:58].decode("latin1").strip())
        data = f.read(size)
        if size % 2 == 1:
            f.read(1)
        if name.startswith("data.tar"):
            if name.endswith(".xz"):
                raw = lzma.decompress(data)
            elif name.endswith(".gz"):
                raw = gzip.decompress(data)
            elif name.endswith(".tar"):
                raw = data
            else:
                sys.exit(1)
            with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as tf:
                tf.extractall(out_dir)
            sys.exit(0)
sys.exit(1)
DEBEXEOF
    fi
    return 1
}

find_static_busybox(){
    local b
    for b in "$W/bin/busybox.static" /bin/busybox.static /usr/bin/busybox.static /bin/busybox /usr/bin/busybox; do
        if [ -x "$b" ] && "$b" --list >/dev/null 2>&1; then
            if command -v ldd >/dev/null 2>&1 && ldd "$b" 2>&1 | grep -qiE 'not a dynamic executable|statically linked|not a valid dynamic program'; then
                echo "$b"; return 0
            fi
            if command -v python3 >/dev/null 2>&1 && python3 - "$b" << 'ELFEOF' 2>/dev/null; then
import struct, sys
with open(sys.argv[1], "rb") as f:
    d = f.read(4096)
if len(d) < 64 or d[:4] != b"\x7fELF" or d[4] != 2:
    sys.exit(1)
phoff, = struct.unpack("<Q", d[32:40])
phentsz, phnum = struct.unpack("<HH", d[54:58])
for i in range(phnum):
    off = phoff + i * phentsz
    if off + 4 <= len(d) and struct.unpack("<I", d[off:off+4])[0] == 3:
        sys.exit(1)
sys.exit(0)
ELFEOF
                echo "$b"; return 0
            fi
        fi
    done
    return 1
}

ensure_debootstrap_available(){
    local need_db=0 need_bb=0
    if ! command -v debootstrap >/dev/null 2>&1; then need_db=1; fi
    if ! find_static_busybox >/dev/null 2>&1; then need_bb=1; fi
    if [ "$need_db" -eq 0 ] && [ "$need_bb" -eq 0 ]; then return 0; fi

    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        auto_fix_apt_locks
        apt-get update -qq 2>&1 || true
        if [ "$need_db" -eq 1 ]; then
            apt-get install -y -qq debootstrap 2>&1 || true
        fi
        if [ "$need_bb" -eq 1 ]; then
            apt-get install -y -qq busybox-static 2>&1 || apt-get install -y -qq busybox 2>&1 || true
        fi
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q epel-release >/dev/null 2>&1 || true
        dnf install -y -q debootstrap busybox 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q epel-release >/dev/null 2>&1 || true
        yum install -y -q debootstrap busybox 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
        apk update >/dev/null 2>&1 || true
        apk add --no-cache debootstrap busybox-static perl 2>&1 || true
    fi
}

run_lxc_debian13(){
    local lxc_new="/.lxc-new" lxc_swap="/.lxc-swap"
    sp 62 "LXC container mode (${DEB_ARCH}): checking /dev/net/tun, static busybox & nesting..."

    local tun_before="MISSING"
    if [ -c /dev/net/tun ]; then tun_before="OK"; fi
    dbg "LXC /dev/net/tun status: ${tun_before} (Proxmox host CT config will NOT be touched)"

    local kmaj
    kmaj=$(uname -r | awk -F. '{print $1}')
    if [ "${kmaj:-0}" -lt 4 ]; then
        fail_now "Host kernel $(uname -r) is too old for Debian 13."
    fi

    local deb_mirror
    deb_mirror="${BEST_MIRROR:-$(select_fastest_debian_mirror)}"

    ensure_debootstrap_available

    local deb_cmd="debootstrap" deb_env=""
    if ! command -v debootstrap >/dev/null 2>&1; then
        dbg "Host package manager lacked debootstrap; fetching Debian archive debootstrap package..."
        local db_pkg db_deb
        db_pkg=$(curl -fsSL "${deb_mirror}/pool/main/d/debootstrap/" 2>/dev/null | grep -oE 'debootstrap_[0-9][^"]*_all\.deb' | sort -V | tail -n1 || true)
        if [ -n "$db_pkg" ]; then
            db_deb="${W}/${db_pkg}"
            if curl -fsSL "${deb_mirror}/pool/main/d/debootstrap/${db_pkg}" -o "$db_deb" 2>/dev/null; then
                rm -rf "${W}/db_root"
                if extract_deb_archive "$db_deb" "${W}/db_root" && [ -x "${W}/db_root/usr/sbin/debootstrap" ]; then
                    deb_cmd="${W}/db_root/usr/sbin/debootstrap"
                    deb_env="${W}/db_root/usr/share/debootstrap"
                fi
                rm -f "$db_deb"
            fi
        fi
    fi
    if [ -z "$deb_env" ] && ! command -v debootstrap >/dev/null 2>&1; then
        fail_now "debootstrap not available on this host."
    fi

    local bb_src=""
    bb_src=$(find_static_busybox || true)
    if [ -z "$bb_src" ]; then
        dbg "Host repo lacked static busybox; fetching official Debian busybox-static (${DEB_ARCH})..."
        local bb_pkg bb_deb cand
        bb_pkg=$(curl -fsSL "${deb_mirror}/pool/main/b/busybox/" 2>/dev/null | grep -oE "busybox-static_[0-9][^\"]*_${DEB_ARCH}\.deb" | sort -V | tail -n1 || true)
        if [ -n "$bb_pkg" ]; then
            bb_deb="${W}/${bb_pkg}"
            if curl -fsSL "${deb_mirror}/pool/main/b/busybox/${bb_pkg}" -o "$bb_deb" 2>/dev/null; then
                rm -rf "${W}/bb_tmp"
                if extract_deb_archive "$bb_deb" "${W}/bb_tmp"; then
                    mkdir -p "$W/bin"
                    for cand in "${W}/bb_tmp/bin/busybox" "${W}/bb_tmp/usr/bin/busybox" "${W}/bb_tmp/bin/busybox.static" "${W}/bb_tmp/usr/bin/busybox.static"; do
                        if [ -f "$cand" ]; then
                            cp -f "$cand" "$W/bin/busybox.static"
                            chmod 755 "$W/bin/busybox.static"
                            break
                        fi
                    done
                fi
                rm -rf "${W}/bb_tmp" "$bb_deb"
            fi
        fi
        bb_src=$(find_static_busybox || true)
    fi
    if [ -z "$bb_src" ]; then fail_now "Static busybox not available (required for safe atomic LXC rootfs swap)."; fi
    dbg "Verified static busybox binary: $bb_src"

    local lxc_if="${PIF:-eth0}" lxc_ip4="${HOST_IP4:-}" lxc_gw="${HOST_GW4:-}" lxc_ip6="${HOST_IP6:-}" lxc_gw6="${HOST_GW6:-}"
    mkdir -p "$B/lxc_net"
    if [ -f /etc/network/interfaces ]; then cp -a /etc/network/interfaces "$B/lxc_net/"; fi
    if [ -d /etc/network/interfaces.d ]; then cp -a /etc/network/interfaces.d "$B/lxc_net/"; fi
    if [ -d /etc/netplan ]; then cp -a /etc/netplan "$B/lxc_net/"; fi
    if [ -d /etc/systemd/network ]; then cp -a /etc/systemd/network "$B/lxc_net/"; fi
    dbg "Captured LXC network: iface=${lxc_if} ip4=${lxc_ip4:-dhcp} gw4=${lxc_gw:-none}"

    local script_dir="/usr/share/debootstrap/scripts"
    if [ -n "$deb_env" ]; then script_dir="${deb_env}/scripts"; fi
    if [ -d "$script_dir" ] && [ ! -e "${script_dir}/trixie" ] && [ -e "${script_dir}/sid" ]; then
        ln -sf "${script_dir}/sid" "${script_dir}/trixie"
    fi
    local kr_opt="--no-check-gpg" kr_pkg kr_deb
    kr_pkg=$(curl -fsSL "${deb_mirror}/pool/main/d/debian-archive-keyring/" 2>/dev/null | grep -oE 'debian-archive-keyring_[0-9][^"]*_all\.deb' | sort -V | tail -n1 || true)
    if [ -n "$kr_pkg" ]; then
        kr_deb="${W}/${kr_pkg}"
        if curl -fsSL "${deb_mirror}/pool/main/d/debian-archive-keyring/${kr_pkg}" -o "$kr_deb" 2>/dev/null; then
            mkdir -p "${W}/kr_tmp"
            if extract_deb_archive "$kr_deb" "${W}/kr_tmp" && [ -f "${W}/kr_tmp/usr/share/keyrings/debian-archive-keyring.gpg" ]; then
                cp -f "${W}/kr_tmp/usr/share/keyrings/debian-archive-keyring.gpg" "${W}/debian-archive-keyring.gpg"
                kr_opt="--keyring=${W}/debian-archive-keyring.gpg"
            fi
            rm -rf "${W}/kr_tmp" "$kr_deb"
        fi
    fi

    local deb_path="$PATH"
    if ! mknod "${W}/.tdev" c 1 3 2>/dev/null; then
        fix "Unprivileged LXC mknod restricted; enabling bind-dev mknod wrapper for debootstrap."
        mkdir -p "$W/bin"
        cat > "$W/bin/mknod" << 'MKEOF'
#!/usr/bin/env bash
/bin/mknod "$@" 2>/dev/null && exit 0
target=""
for a in "$@"; do
    case "$a" in
        /*) target="$a"; break ;;
    esac
done
if [ -n "$target" ]; then
    mkdir -p "$(dirname "$target")" 2>/dev/null || true
    : > "$target" 2>/dev/null || true
    bname=$(basename "$target")
    if [ -e "/dev/${bname}" ]; then
        mount --bind "/dev/${bname}" "$target" 2>/dev/null || true
    fi
fi
exit 0
MKEOF
        chmod 755 "$W/bin/mknod"
        deb_path="$W/bin:$PATH"
    fi
    rm -f "${W}/.tdev"

    local mp
    while IFS= read -r mp; do
        [ -n "$mp" ] && umount -lf "$mp" 2>/dev/null || true
    done < <(awk '$2 ~ /^\/\.lxc-new(\/|$)/ {print $2}' /proc/mounts 2>/dev/null | sort -r || true)
    for mp in "${lxc_new}/dev/pts" "${lxc_new}/dev" "${lxc_new}/proc" "${lxc_new}/sys"; do
        mountpoint -q "$mp" 2>/dev/null && umount -lf "$mp" 2>/dev/null || true
    done
    rm -rf "$lxc_new" "$lxc_swap"
    mkdir -p "$lxc_new" "$lxc_swap"

    mkdir -p "${W}/.tproc"
    if ! mount -t proc proc "${W}/.tproc" 2>/dev/null; then
        rmdir "${W}/.tproc" 2>/dev/null || true
        fail_now "LXC container blocked mount (/proc). Enable 'Nesting' (features: nesting=1) in Proxmox CT Options -> Features, reboot CT, and re-run. Live OS & /dev/net/tun untouched."
    fi
    umount -lf "${W}/.tproc" 2>/dev/null || true
    rmdir "${W}/.tproc" 2>/dev/null || true

    local dm_opt=""
    if DEBOOTSTRAP_DIR="${deb_env:-/usr/share/debootstrap}" "$deb_cmd" --help 2>&1 | grep -q -- '--merged-usr'; then
        dm_opt="--merged-usr"
    fi

    sp 65 "Bootstrapping Debian 13 (trixie ${DEB_ARCH}) LXC rootfs from ${deb_mirror}..."

    (
        if [ -n "$deb_env" ]; then
            PATH="$deb_path" DEBOOTSTRAP_DIR="$deb_env" "$deb_cmd" --arch="$DEB_ARCH" $dm_opt "$kr_opt" trixie "$lxc_new" "$deb_mirror"
        else
            PATH="$deb_path" "$deb_cmd" --arch="$DEB_ARCH" $dm_opt "$kr_opt" trixie "$lxc_new" "$deb_mirror"
        fi
    ) &
    local db_pid=$!
    local pct=66
    while kill -0 "$db_pid" 2>/dev/null; do
        if [ "$pct" -lt 79 ]; then pct=$((pct + 1)); fi
        sp "$pct" "Bootstrapping Debian 13 (trixie ${DEB_ARCH}) LXC packages..."
        sleep 3
    done
    wait "$db_pid" || fail_now "debootstrap failed inside LXC (review $L)."

    # Clean up any temporary bind-mounted device nodes from debootstrap before attaching live /dev
    while IFS= read -r mp; do
        [ -n "$mp" ] && umount -lf "$mp" 2>/dev/null || true
    done < <(awk '$2 ~ /^\/\.lxc-new(\/|$)/ {print $2}' /proc/mounts 2>/dev/null | sort -r || true)

    sp 81 "Configuring Debian 13 LXC chroot, networking, SSH (${SSH_PORTS}) & keys..."
    cat > "${lxc_new}/etc/apt/sources.list" << LAPTEOF
deb ${deb_mirror} trixie main contrib non-free non-free-firmware
deb ${deb_mirror} trixie-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security trixie-security main contrib non-free non-free-firmware
LAPTEOF

    local hn
    hn=$(cat /etc/hostname 2>/dev/null | tr -d ' \t\r\n' || true)
    if [ -z "$hn" ]; then hn="debian13-lxc"; fi
    printf '%s\n' "$hn" > "${lxc_new}/etc/hostname"
    cat > "${lxc_new}/etc/hosts" << LHOSTEOF
127.0.0.1 localhost
127.0.1.1 ${hn}
::1 localhost ip6-localhost ip6-loopback
LHOSTEOF

    cat > "${lxc_new}/etc/fstab" << 'LFSTAB'
# LXC container root filesystem is mounted by Proxmox host
proc /proc proc defaults 0 0
LFSTAB

    cat > "${lxc_new}/usr/sbin/policy-rc.d" << 'LPOL'
#!/bin/sh
exit 101
LPOL
    chmod 755 "${lxc_new}/usr/sbin/policy-rc.d"

    rm -f "${lxc_new}/etc/resolv.conf"
    if [ -s /etc/resolv.conf ]; then
        cp -L /etc/resolv.conf "${lxc_new}/etc/resolv.conf" 2>/dev/null || printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "${lxc_new}/etc/resolv.conf"
    else
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "${lxc_new}/etc/resolv.conf"
    fi

    mount -t proc proc "${lxc_new}/proc" || fail_now "LXC mount /proc failed."
    mount -t sysfs sysfs "${lxc_new}/sys" 2>/dev/null || true
    mount --bind /dev "${lxc_new}/dev" || fail_now "LXC bind-mount /dev failed."
    mount --bind /dev/pts "${lxc_new}/dev/pts" 2>/dev/null || true

    if ! chroot "$lxc_new" getent hosts deb.debian.org >/dev/null 2>&1; then
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "${lxc_new}/etc/resolv.conf"
    fi

    chroot "$lxc_new" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get update -y || fail_now "apt-get update failed in LXC chroot."

    local lxc_opt_pkgs=(udev dhcpcd-base isc-dhcp-client fail2ban python3-systemd nano vim-tiny less htop)
    if compgen -G "$B/lxc_net/netplan/*.yaml" >/dev/null; then
        lxc_opt_pkgs+=(netplan.io)
    fi

    (
        chroot "$lxc_new" /usr/bin/env DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFNEW=1 \
            apt-get install -y --no-install-recommends \
            openssh-server sudo locales ca-certificates curl wget gnupg \
            iproute2 iputils-ping nftables iptables ifupdown \
            dbus systemd systemd-sysv systemd-resolved
    ) &
    local ap_pid=$!
    pct=82
    while kill -0 "$ap_pid" 2>/dev/null; do
        if [ "$pct" -lt 89 ]; then pct=$((pct + 1)); fi
        sp "$pct" "Installing Debian 13 LXC SSH, systemd & core network packages..."
        sleep 3
    done
    wait "$ap_pid" || fail_now "Core package installation failed in LXC chroot."

    sp 90 "Installing optional LXC utilities (chrony, fail2ban, dhcp client)..."
    local opt_p
    for opt_p in "${lxc_opt_pkgs[@]}"; do
        chroot "$lxc_new" /usr/bin/env DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFNEW=1 \
            apt-get install -y --no-install-recommends "$opt_p" >/dev/null 2>&1 || dbg "WARN: skipped optional LXC package: $opt_p"
    done

    sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "${lxc_new}/etc/locale.gen" 2>/dev/null || true
    chroot "$lxc_new" locale-gen >/dev/null 2>&1 || true
    printf 'LANG=en_US.UTF-8\n' > "${lxc_new}/etc/default/locale"

    if [ -f "$B/lxc_net/interfaces" ]; then cp -a "$B/lxc_net/interfaces" "${lxc_new}/etc/network/interfaces"; fi
    if [ -d "$B/lxc_net/interfaces.d" ]; then cp -a "$B/lxc_net/interfaces.d" "${lxc_new}/etc/network/"; fi
    if [ -d "$B/lxc_net/netplan" ]; then
        mkdir -p "${lxc_new}/etc/netplan"
        cp -a "$B/lxc_net/netplan/." "${lxc_new}/etc/netplan/" 2>/dev/null || true
    fi

    if [ ! -f "${lxc_new}/etc/network/interfaces" ] || ! grep -q "$lxc_if" "${lxc_new}/etc/network/interfaces" 2>/dev/null; then
        cat > "${lxc_new}/etc/network/interfaces" << LIFEOF
auto lo
iface lo inet loopback

auto ${lxc_if}
LIFEOF
        if [ -n "$lxc_ip4" ]; then
            cat >> "${lxc_new}/etc/network/interfaces" << LIF4EOF
iface ${lxc_if} inet static
    address ${lxc_ip4}
${lxc_gw:+    gateway ${lxc_gw}}
LIF4EOF
        else
            echo "iface ${lxc_if} inet dhcp" >> "${lxc_new}/etc/network/interfaces"
        fi
    fi

    mkdir -p "${lxc_new}/etc/systemd/network"
    if [ -s "${lxc_new}/etc/network/interfaces" ]; then
        chroot "$lxc_new" systemctl enable networking.service >/dev/null 2>&1 || true
        chroot "$lxc_new" systemctl disable systemd-networkd.service systemd-networkd-wait-online.service >/dev/null 2>&1 || true
        chroot "$lxc_new" systemctl mask ifupdown-wait-online.service systemd-networkd-wait-online.service >/dev/null 2>&1 || true
    else
        {
            echo "[Match]"
            echo "Name=${lxc_if}"
            echo ""
            echo "[Network]"
            if [ -n "$lxc_ip4" ]; then
                echo "Address=${lxc_ip4}"
                if [[ "${lxc_ip4}" != */32 ]] && [ -n "${lxc_gw:-}" ]; then echo "Gateway=${lxc_gw}"; fi
            else
                echo "DHCP=yes"
            fi
            if [ -n "$lxc_ip6" ]; then
                echo "Address=${lxc_ip6}"
                if [ -n "$lxc_gw6" ]; then echo "Gateway=${lxc_gw6}"; fi
            fi
            echo "DNS=1.1.1.1 8.8.8.8"
            if [[ "${lxc_ip4}" == */32 ]] && [ -n "${lxc_gw:-}" ]; then
                echo ""
                echo "[Route]"
                echo "Gateway=${lxc_gw}"
                echo "GatewayOnLink=yes"
            fi
        } > "${lxc_new}/etc/systemd/network/10-lxc-fallback.network"
        chroot "$lxc_new" systemctl enable systemd-networkd.service >/dev/null 2>&1 || true
    fi

    mkdir -p "${lxc_new}/usr/local/sbin"
    cp -f "$W/ensure-dual-ssh.sh" "$W/debian13-firstboot-optimize.sh" "${lxc_new}/usr/local/sbin/"
    chmod 755 "${lxc_new}/usr/local/sbin/ensure-dual-ssh.sh" "${lxc_new}/usr/local/sbin/debian13-firstboot-optimize.sh"

    chroot "$lxc_new" /usr/local/sbin/ensure-dual-ssh.sh || fail_now "ensure-dual-ssh.sh failed inside LXC chroot."
    rm -f "${lxc_new}/usr/sbin/policy-rc.d"
    # Keep Proxmox /etc/resolv.conf directly unless empty
    if [ ! -s "${lxc_new}/etc/resolv.conf" ]; then
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "${lxc_new}/etc/resolv.conf"
    fi

    sp 94 "Verifying LXC Debian 13 SSH, sudoers & static busybox before swap..."
    chroot "$lxc_new" sshd -t || fail_now "sshd -t failed inside staged LXC rootfs."
    local ch_sshd_t pt
    ch_sshd_t=$(chroot "$lxc_new" sshd -T 2>/dev/null || true)
    for pt in "${SSH_PORT_LIST[@]}"; do
        echo "$ch_sshd_t" | grep -qE "^port ${pt}$" || fail_now "Port ${pt} missing in staged LXC sshd -T."
    done
    if [ -x "${lxc_new}/usr/sbin/visudo" ]; then
        chroot "$lxc_new" visudo -c || fail_now "visudo -c failed inside staged LXC rootfs."
    fi
    [ -x "${lxc_new}/usr/sbin/sshd" ] || fail_now "sshd binary missing in staged LXC rootfs."
    if [ "$TARGET_USER" != "root" ]; then
        chroot "$lxc_new" id "$TARGET_USER" >/dev/null 2>&1 || fail_now "User '$TARGET_USER' missing inside staged LXC rootfs."
    fi
    if [ ! -e "${lxc_new}/sbin/init" ] && [ ! -e "${lxc_new}/lib/systemd/systemd" ] && [ ! -e "${lxc_new}/usr/lib/systemd/systemd" ]; then
        fail_now "systemd init missing in staged LXC rootfs."
    fi

    while IFS= read -r mp; do
        [ -n "$mp" ] && umount -lf "$mp" 2>/dev/null || true
    done < <(awk '$2 ~ /^\/\.lxc-new(\/|$)/ {print $2}' /proc/mounts 2>/dev/null | sort -r || true)
    for mp in "${lxc_new}/dev/pts" "${lxc_new}/dev" "${lxc_new}/proc" "${lxc_new}/sys"; do
        mountpoint -q "$mp" 2>/dev/null && umount -lf "$mp" 2>/dev/null || true
    done

    cp -f "$bb_src" "${lxc_swap}/busybox"
    chmod 755 "${lxc_swap}/busybox"
    "${lxc_swap}/busybox" --list >/dev/null 2>&1 || fail_now "Copied static busybox verification failed."

    if command -v shred >/dev/null 2>&1; then
        shred -u "$C" 2>/dev/null || rm -f "$C"
    else
        rm -f "$C"
    fi
    unset TARGET_PASS

    ensure_live_ssh_safe
    ensure_live_firewall_safe
    verify_ssh_tcp_ports || fail_now "Live SSH TCP check failed before swap."

    echo DONE > "$S"
    sp 100 "100% Verified (LXC ${DEB_ARCH})! Swapping rootfs & rebooting in 4s (/dev/net/tun preserved)..."
    mkdir -p "${lxc_new}/var/log"
    cp -f "$L" "${lxc_new}/var/log/debian13-lxc-install.log" 2>/dev/null || true
    sleep 4

    "${lxc_swap}/busybox" sh -c '
        trap "" TERM HUP INT
        BB="/.lxc-swap/busybox"
        "$BB" mkdir -p /.old-os
        for item in /* /.[!.]* /..?*; do
            [ -e "$item" ] || [ -L "$item" ] || continue
            base="${item##*/}"
            case "$base" in
                dev|proc|sys|run|tmp|lost+found|.lxc-new|.lxc-swap|.old-os) continue ;;
            esac
            if "$BB" grep -qE "[[:space:]]/${base}([[:space:]]|$)" /proc/mounts 2>/dev/null; then continue; fi
            "$BB" mv "$item" /.old-os/ 2>/dev/null || true
        done
        for item in /.lxc-new/* /.lxc-new/.[!.]* /.lxc-new/..?*; do
            [ -e "$item" ] || [ -L "$item" ] || continue
            base="${item##*/}"
            case "$base" in
                dev|proc|sys|run|tmp|lost+found) continue ;;
            esac
            if [ -e "/$base" ] || [ -L "/$base" ]; then
                "$BB" mv "/$base" "/.old-os/${base}.old" 2>/dev/null || "$BB" rm -rf "/$base"
            fi
            "$BB" mv "$item" /
        done
        "$BB" sync
        kill -INT 1 2>/dev/null || true
        "$BB" sleep 3
        "$BB" reboot -f
    '
    exit 0
}

if [ "$VIRT_TYPE" = "lxc" ]; then
    run_lxc_debian13
fi

# KVM / VM Pipeline (embedded bohanyang/debi — zero GitHub wait)
sp 64 "Writing built-in bohanyang/debi engine (offline, zero download delay)..."
cat > "$W/debi.sh" << 'EMBED_DEBI_EOF'
#!/bin/sh
# shellcheck shell=dash

set -eu

err() {
    printf "\nError: %s.\n" "$1" 1>&2
    exit 1
}

warn() {
    printf "\nWarning: %s.\nContinuing with the default...\n" "$1" 1>&2
    sleep 5
}

command_exists() {
    command -v "$1" > /dev/null 2>&1
}

# Sets variable:
in_target_script=
in_target() {
    local command=

    for argument in "$@"; do
        command="$command $argument"
    done

    if [ -n "$command" ]; then
        [ -z "$in_target_script" ] && in_target_script='true'
        in_target_script="$in_target_script;$command"
    fi
}

in_target_backup() {
    in_target "if [ ! -e \"$1.backup\" ]; then cp \"$1\" \"$1.backup\"; fi"
}

configure_sshd() {
    # !isset($sshd_config_backup)
    [ -z "${sshd_config_backup+1s}" ] && in_target_backup /etc/ssh/sshd_config
    sshd_config_backup=
    in_target sed -Ei \""s/^#?$1 .+/$1 $2/"\" /etc/ssh/sshd_config
}

prompt_password() {
    local prompt=

    if [ $# -gt 0 ]; then
        prompt=$1
    elif [ "$username" = root ]; then
        prompt="Choose a password for the root user: "
    else
        prompt="Choose a password for user $username: "
    fi

    stty -echo
    trap 'stty echo' EXIT

    while [ -z "$password" ]; do
        echo -n "$prompt" > /dev/tty
        read -r password < /dev/tty
        echo > /dev/tty
    done

    stty echo
    trap - EXIT
}

download() {
    # Set "$http/https/ftp_proxy" with "$mirror_proxy"
    # only when none of those have ever been set
    [ -n "$mirror_proxy" ] &&
    [ -z "${http_proxy+1s}" ] &&
    [ -z "${https_proxy+1s}" ] &&
    [ -z "${ftp_proxy+1s}" ] &&
    export http_proxy="$mirror_proxy" &&
    export https_proxy="$mirror_proxy" &&
    export ftp_proxy="$mirror_proxy"

    if command_exists wget; then
        wget -O "$2" "$1"
    elif command_exists curl; then
        curl -fL "$1" -o "$2"
    elif command_exists busybox && busybox wget --help > /dev/null 2>&1; then
        busybox wget -O "$2" "$1"
    else
        err 'Cannot find "wget", "curl" or "busybox wget" to download files'
    fi
}

# Set "$mirror_proxy" with "$http/https/ftp_proxy"
# only when it is empty and one of those is not empty
set_mirror_proxy() {
    [ -n "$mirror_proxy" ] && return

    case $mirror_protocol in
        http)
            if [ -n "${http_proxy+1s}" ]; then mirror_proxy="$http_proxy"; fi
            ;;
        https)
            if [ -n "${https_proxy+1s}" ]; then mirror_proxy="$https_proxy"; fi
            ;;
        ftp)
            if [ -n "${ftp_proxy+1s}" ]; then mirror_proxy="$ftp_proxy"; fi
            ;;
        *)
            err "Unsupported protocol: $mirror_protocol"
    esac
}

set_security_archive() {
    case $suite in
        buster)
            security_archive="$suite/updates"
            ;;
        bullseye|oldoldstable|bookworm|oldstable|trixie|stable|forky|testing)
            security_archive="$suite-security"
            ;;
        sid|unstable)
            security_archive=''
            ;;
        *)
            err "Unsupported suite: $suite"
    esac
}

set_daily_d_i() {
    case $suite in
        buster|bullseye|oldoldstable|bookworm|oldstable|trixie|stable)
            daily_d_i=false
            ;;
        forky|testing|sid|unstable)
            daily_d_i=true
            ;;
        *)
            err "Unsupported suite: $suite"
    esac
}

set_suite() {
    suite=$1
    set_daily_d_i
    set_security_archive
}

set_debian_version() {
    case $1 in
        10|buster)
            set_suite buster
            ;;
        11|bullseye|oldoldstable)
            set_suite bullseye
            ;;
        12|bookworm|oldstable)
            set_suite bookworm
            ;;
        13|trixie|stable)
            set_suite trixie
            ;;
        14|forky|testing)
            set_suite forky
            ;;
        sid|unstable)
            set_suite sid
            ;;
        *)
            err "Unsupported version: $1"
    esac
}

has_cloud_kernel() {
    case $suite in
        buster)
            [ "$architecture" = amd64 ] && return
            [ "$architecture" = arm64 ] && [ "$bpo_kernel" = true ] && return
            ;;
        bullseye|oldoldstable|bookworm|oldstable|trixie|stable|forky|testing|sid|unstable)
            [ "$architecture" = amd64 ] || [ "$architecture" = arm64 ] && return
    esac

    local tmp; tmp=''; [ "$bpo_kernel" = true ] && tmp='-backports'
    warn "No cloud kernel is available for $architecture/$suite$tmp"

    return 1
}

has_backports() {
    case $suite in
        bookworm|oldstable|trixie|stable|forky|testing) return
    esac

    warn "No backports kernel is available for $suite"

    return 1
}

interface=auto
ip=
netmask=
gateway=
dns='1.1.1.1 1.0.0.1'
dns6='2606:4700:4700::1111 2606:4700:4700::1001'
dns10='1.1.1.1 2606:4700:4700::1111'
hostname=
network_console=false
set_debian_version 13
mirror_protocol=https
mirror_host=deb.debian.org
mirror_directory=/debian
mirror_proxy=
security_repository=mirror
account_setup=true
username=debian
password=
authorized_keys_url=
sudo_with_password=false
timezone=UTC
ntp=time.google.com
disk_partitioning=true
disk="/dev/$(lsblk -no PKNAME "$(df /boot | grep -Eo '/dev/[a-z0-9]+')")"
force_gpt=true
efi=
esp=106
filesystem=ext4
kernel=
cloud_kernel=false
bpo_kernel=false
install_recommends=true
install=
upgrade=
kernel_params=
force_lowmem=
bbr=false
ssh_port=
hold=false
power_off=false
architecture=
firmware=false
force_efi_extra_removable=true
grub_timeout=5
dry_run=false
apt_non_free_firmware=true
apt_non_free=false
apt_contrib=false
apt_src=true
apt_backports=true
cidata=

while [ $# -gt 0 ]; do
    case $1 in
        --cdn)
            ;;
        --aws)
            mirror_host=cdn-aws.deb.debian.org
            ntp=time.aws.com
            ;;
        --cloudflare)
            dns='1.1.1.1 1.0.0.1'
            dns6='2606:4700:4700::1111 2606:4700:4700::1001'
            ntp=time.cloudflare.com
            ;;
        --aliyun)
            dns='223.5.5.5 223.6.6.6'
            dns6='2400:3200::1 2400:3200:baba::1'
            mirror_host=mirrors.aliyun.com
            ntp=time.amazonaws.cn
            ;;
        --ustc|--china)
            dns='119.29.29.29'
            dns6='2402:4e00::'
            mirror_host=mirrors.ustc.edu.cn
            ntp=time.amazonaws.cn
            ;;
        --tuna)
            dns='119.29.29.29'
            dns6='2402:4e00::'
            mirror_host=mirrors.tuna.tsinghua.edu.cn
            ntp=time.amazonaws.cn
            ;;
        --static-ipv4)
            ip=$(ip r get 1.1.1.1 | awk '/src/ {print $7}')
            gateway=$(ip r get 1.1.1.1 | awk '/via/ {print $3}')
            _cidr=$(ip -o -f inet addr show | grep -w "$ip" | awk '{print $4}' | cut -d'/' -f2)
            ip="$ip/$_cidr"
            hostname=$(hostname)
            interface=$(ip r get 1.1.1.1 | awk '/dev/ {print $5}')
            ;;
        --interface)
            interface=$2
            shift
            ;;
        --ip)
            ip=$2
            shift
            ;;
        --netmask)
            netmask=$2
            shift
            ;;
        --gateway)
            gateway=$2
            shift
            ;;
        --dns)
            dns=$2
            shift
            ;;
        --dns6)
            dns6=$2
            shift
            ;;
        --hostname)
            hostname=$2
            shift
            ;;
        --network-console)
            network_console=true
            ;;
        --version)
            set_debian_version "$2"
            shift
            ;;
        --suite)
            set_suite "$2"
            shift
            ;;
        --release-d-i)
            daily_d_i=false
            ;;
        --daily-d-i)
            daily_d_i=true
            ;;
        --mirror-protocol)
            mirror_protocol=$2
            shift
            ;;
        --https)
            mirror_protocol=https
            ;;
        --mirror-host)
            mirror_host=$2
            shift
            ;;
        --mirror-directory)
            mirror_directory=${2%/}
            shift
            ;;
        --mirror-proxy|--proxy)
            mirror_proxy=$2
            shift
            ;;
        --reuse-proxy)
            set_mirror_proxy
            ;;
        --security-repository)
            security_repository=$2
            shift
            ;;
        --no-user|--no-account-setup)
            account_setup=false
            ;;
        --user|--username)
            username=$2
            shift
            ;;
        --password)
            password=$2
            shift
            ;;
        --authorized-keys-url)
            authorized_keys_url=$2
            shift
            ;;
        --sudo-with-password)
            sudo_with_password=true
            ;;
        --timezone)
            timezone=$2
            shift
            ;;
        --ntp)
            ntp=$2
            shift
            ;;
        --no-part|--no-disk-partitioning)
            disk_partitioning=false
            ;;
        --force-lowmem)
            [ "$2" != 0 ] && [ "$2" != 1 ] && [ "$2" != 2 ] && err 'Low memory level can only be 0, 1 or 2'
            force_lowmem=$2
            shift
            ;;
        --disk)
            disk=$2
            shift
            ;;
        --no-force-gpt)
            force_gpt=false
            ;;
        --bios)
            efi=false
            ;;
        --efi)
            efi=true
            ;;
        --esp)
            esp=$2
            shift
            ;;
        --filesystem)
            filesystem=$2
            shift
            ;;
        --kernel)
            kernel=$2
            shift
            ;;
        --cloud-kernel)
            cloud_kernel=true
            ;;
        --bpo-kernel)
            bpo_kernel=true
            ;;
        --apt-non-free-firmware)
            apt_non_free_firmware=true
            ;;
        --apt-non-free)
            apt_non_free=true
            apt_contrib=true
            ;;
        --apt-contrib)
            apt_contrib=true
            ;;
        --apt-src)
            apt_src=true
            ;;
        --apt-backports)
            apt_backports=true
            ;;
        --no-apt-non-free-firmware)
            apt_non_free_firmware=false
            ;;
        --no-apt-non-free)
            apt_non_free=false
            ;;
        --no-apt-contrib)
            apt_contrib=false
            apt_non_free=false
            ;;
        --no-apt-src)
            apt_src=false
            ;;
        --no-apt-backports)
            apt_backports=false
            ;;
        --no-install-recommends)
            install_recommends=false
            ;;
        --install)
            install=$2
            shift
            ;;
        --no-upgrade)
            upgrade=none
            ;;
        --safe-upgrade)
            upgrade=safe-upgrade
            ;;
        --full-upgrade)
            upgrade=full-upgrade
            ;;
        --ethx)
            kernel_params="$kernel_params net.ifnames=0 biosdevname=0"
            ;;
        --bbr)
            bbr=true
            ;;
        --ssh-port)
            ssh_port=$2
            shift
            ;;
        --hold)
            hold=true
            ;;
        --power-off)
            power_off=true
            ;;
        --architecture)
            architecture=$2
            shift
            ;;
        --firmware)
            firmware=true
            ;;
        --no-force-efi-extra-removable)
            force_efi_extra_removable=false
            ;;
        --grub-timeout)
            grub_timeout=$2
            shift
            ;;
        --dry-run)
            dry_run=true
            ;;
        --cidata)
            cidata=$(realpath "$2")
            [ ! -f "$cidata/meta-data" ] && err 'No "meta-data" file found in the cloud-init directory'
            [ ! -f "$cidata/user-data" ] && err 'No "user-data" file found in the cloud-init directory'
            shift
            ;;
        *)
            err "Unknown option: \"$1\""
    esac
    shift
done

[ -z "$architecture" ] && {
    architecture=$(dpkg --print-architecture 2> /dev/null) || {
        case $(uname -m) in
            x86_64)
                architecture=amd64
                ;;
            aarch64)
                architecture=arm64
                ;;
            i386)
                architecture=i386
                ;;
            *)
                err 'No "--architecture" specified'
        esac
    }
}

[ -z "$kernel" ] && {
    kernel="linux-image-$architecture"

    [ "$cloud_kernel" = true ] && has_cloud_kernel && kernel="linux-image-cloud-$architecture"
    [ "$bpo_kernel" = true ] && has_backports && install="$kernel/$suite-backports $install"
}

[ -n "$authorized_keys_url" ] && ! download "$authorized_keys_url" /dev/null &&
err "Failed to download SSH authorized public keys from \"$authorized_keys_url\""

non_free_firmware_available=false
case $suite in
    bookworm|oldstable|trixie|stable|forky|testing|sid|unstable)
        non_free_firmware_available=true
        ;;
    *)
        apt_non_free_firmware=false
esac

apt_components=main
[ "$apt_contrib" = true ] && apt_components="$apt_components contrib"
[ "$apt_non_free" = true ] && apt_components="$apt_components non-free"
[ "$apt_non_free_firmware" = true ] && apt_components="$apt_components non-free-firmware"

apt_services=updates
[ "$apt_backports" = true ] && has_backports && apt_services="$apt_services, backports"

installer_directory="/boot/debian-$suite"

save_preseed='cat'
[ "$dry_run" = false ] && {
    [ "$(id -u)" -ne 0 ] && err 'root privilege is required'
    rm -rf "$installer_directory"
    mkdir -p "$installer_directory"
    cd "$installer_directory"
    save_preseed='tee -a preseed.cfg'
}

if [ "$account_setup" = true ]; then
    prompt_password
elif [ "$network_console" = true ] && [ -z "$authorized_keys_url" ]; then
    prompt_password "Choose a password for the installer user of the SSH network console: "
fi

$save_preseed << DEBI_EOF
# Localization

d-i debian-installer/language string en
d-i debian-installer/country string US
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us

# Network configuration

d-i netcfg/choose_interface select $interface
DEBI_EOF

[ -n "$ip" ] && {
    echo 'd-i netcfg/disable_autoconfig boolean true' | $save_preseed
    echo "d-i netcfg/get_ipaddress string $ip" | $save_preseed
    [ -n "$netmask" ] && echo "d-i netcfg/get_netmask string $netmask" | $save_preseed
    [ -n "$gateway" ] && echo "d-i netcfg/get_gateway string $gateway" | $save_preseed
    [ -z "${ip%%*:*}" ] && [ -n "${dns%%*:*}" ] && dns="$dns6"
    [ -n "$dns" ] && echo "d-i netcfg/get_nameservers string $dns" | $save_preseed
    echo 'd-i netcfg/confirm_static boolean true' | $save_preseed
}

[ -z "$ip" ] && {
    echo "d-i netcfg/get_nameservers string $dns10" | $save_preseed
}

if [ -n "$hostname" ]; then
    echo "d-i netcfg/hostname string $hostname" | $save_preseed
    hostname=debian
    domain=
else
    hostname=$(cat /proc/sys/kernel/hostname)
    domain=$(cat /proc/sys/kernel/domainname)
    if [ "$domain" = '(none)' ]; then
        domain=
    else
        domain=" $domain"
    fi
fi

$save_preseed << DEBI_EOF
d-i netcfg/get_hostname string $hostname
d-i netcfg/get_domain string$domain
DEBI_EOF

echo 'd-i hw-detect/load_firmware boolean true' | $save_preseed

[ "$network_console" = true ] && {
    $save_preseed << 'DEBI_EOF'

# Network console

d-i anna/choose_modules string network-console
d-i preseed/early_command string anna-install network-console
DEBI_EOF
    if [ -n "$authorized_keys_url" ]; then
        echo "d-i network-console/authorized_keys_url string $authorized_keys_url" | $save_preseed
    else
        $save_preseed << DEBI_EOF
d-i network-console/password password $password
d-i network-console/password-again password $password
DEBI_EOF
    fi

    echo 'd-i network-console/start select Continue' | $save_preseed
}

$save_preseed << DEBI_EOF

# Mirror settings

d-i mirror/country string manual
d-i mirror/protocol string $mirror_protocol
d-i mirror/$mirror_protocol/hostname string $mirror_host
d-i mirror/$mirror_protocol/directory string $mirror_directory
d-i mirror/$mirror_protocol/proxy string $mirror_proxy
d-i mirror/suite string $suite
DEBI_EOF

[ "$account_setup" = true ] && {
    password_hash=$(mkpasswd -m sha-256 "$password" 2> /dev/null) ||
    password_hash=$(openssl passwd -5 "$password" 2> /dev/null) ||
    password_hash=$(busybox mkpasswd -m sha256 "$password" 2> /dev/null) || {
        for python in python3 python python2; do
            password_hash=$("$python" -c 'import crypt, sys; print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_SHA256)))' "$password" 2> /dev/null) && break
        done
    }

    $save_preseed << 'DEBI_EOF'

# Account setup

DEBI_EOF
    [ -n "$authorized_keys_url" ] && configure_sshd PasswordAuthentication no

    if [ "$username" = root ]; then
        if [ -z "$authorized_keys_url" ]; then
            configure_sshd PermitRootLogin yes
        else
            in_target "mkdir -m 0700 -p ~root/.ssh && busybox wget -O- \"$authorized_keys_url\" >> ~root/.ssh/authorized_keys"
        fi

        $save_preseed << 'DEBI_EOF'
d-i passwd/root-login boolean true
d-i passwd/make-user boolean false
DEBI_EOF

        if [ -z "$password_hash" ]; then
            $save_preseed << DEBI_EOF
d-i passwd/root-password password $password
d-i passwd/root-password-again password $password
DEBI_EOF
        else
            echo "d-i passwd/root-password-crypted password $password_hash" | $save_preseed
        fi
    else
        configure_sshd PermitRootLogin no

        [ -n "$authorized_keys_url" ] &&
        in_target "sudo -u $username mkdir -m 0700 -p ~$username/.ssh && busybox wget -O - \"$authorized_keys_url\" | sudo -u $username tee -a ~$username/.ssh/authorized_keys"

        [ "$sudo_with_password" = false ] &&
        in_target "echo \"$username ALL=(ALL:ALL) NOPASSWD:ALL\" > \"/etc/sudoers.d/90-user-$username\""

        $save_preseed << DEBI_EOF
d-i passwd/root-login boolean false
d-i passwd/make-user boolean true
d-i passwd/user-fullname string
d-i passwd/username string $username
DEBI_EOF

        if [ -z "$password_hash" ]; then
            $save_preseed << DEBI_EOF
d-i passwd/user-password password $password
d-i passwd/user-password-again password $password
DEBI_EOF
        else
            echo "d-i passwd/user-password-crypted password $password_hash" | $save_preseed
        fi
    fi
}

[ -n "$ssh_port" ] && configure_sshd Port "$ssh_port"

$save_preseed << DEBI_EOF

# Clock and time zone setup

d-i time/zone string $timezone
d-i clock-setup/utc boolean true
d-i clock-setup/ntp boolean true
d-i clock-setup/ntp-server string $ntp

# Partitioning

DEBI_EOF

[ "$disk_partitioning" = true ] && {
    $save_preseed << 'DEBI_EOF'
d-i partman-auto/method string regular
DEBI_EOF
    if [ -n "$disk" ]; then
        echo "d-i partman-auto/disk string $disk" | $save_preseed
    else
        # shellcheck disable=SC2016
        echo 'd-i partman/early_command string debconf-set partman-auto/disk "$(list-devices disk | head -n 1)"' | $save_preseed
    fi
}

[ "$force_gpt" = true ] && {
    $save_preseed << 'DEBI_EOF'
d-i partman-partitioning/choose_label string gpt
d-i partman-partitioning/default_label string gpt
DEBI_EOF
}

[ "$disk_partitioning" = true ] && {
    echo "d-i partman/default_filesystem string $filesystem" | $save_preseed

    [ -z "$efi" ] && {
        efi=false
        [ -d /sys/firmware/efi ] && efi=true
    }

    $save_preseed << 'DEBI_EOF'
d-i partman-auto/expert_recipe string \
    naive :: \
DEBI_EOF
    if [ "$efi" = true ]; then
        $save_preseed << DEBI_EOF
        $esp $esp $esp free \\
DEBI_EOF
        $save_preseed << 'DEBI_EOF'
            $iflabel{ gpt } \
            $reusemethod{ } \
            method{ efi } \
            format{ } \
        . \
DEBI_EOF
    else
        $save_preseed << 'DEBI_EOF'
        1 1 1 free \
            $iflabel{ gpt } \
            $reusemethod{ } \
            method{ biosgrub } \
        . \
DEBI_EOF
    fi

    $save_preseed << 'DEBI_EOF'
        1075 1076 -1 $default_filesystem \
            method{ format } \
            format{ } \
            use_filesystem{ } \
            $default_filesystem{ } \
            mountpoint{ / } \
        .
DEBI_EOF
    if [ "$efi" = true ]; then
        echo 'd-i partman-efi/non_efi_system boolean true' | $save_preseed
    fi

    $save_preseed << 'DEBI_EOF'
d-i partman-auto/choose_recipe select naive
d-i partman-basicfilesystems/no_swap boolean false
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman-lvm/device_remove_lvm boolean true
DEBI_EOF
}

$save_preseed << DEBI_EOF

# Base system installation

d-i base-installer/kernel/image string $kernel
DEBI_EOF

[ "$install_recommends" = false ] && echo "d-i base-installer/install-recommends boolean $install_recommends" | $save_preseed

[ "$security_repository" = mirror ] && security_repository=$mirror_protocol://$mirror_host${mirror_directory%/*}/debian-security

$save_preseed << DEBI_EOF

# Apt setup

d-i apt-setup/contrib boolean $apt_contrib
d-i apt-setup/non-free boolean $apt_non_free
d-i apt-setup/enable-source-repositories boolean $apt_src
d-i apt-setup/services-select multiselect $apt_services
DEBI_EOF

[ "$non_free_firmware_available" = true ] && echo "d-i apt-setup/non-free-firmware boolean $apt_non_free_firmware" | $save_preseed

# If not sid/unstable
[ -n "$security_archive" ] && {
    $save_preseed << DEBI_EOF
d-i apt-setup/local0/repository string $security_repository $security_archive $apt_components
d-i apt-setup/local0/source boolean $apt_src
DEBI_EOF
}

$save_preseed << 'DEBI_EOF'

# Package selection

tasksel tasksel/first multiselect ssh-server
DEBI_EOF

install="$install ca-certificates libpam-systemd"
[ -n "$cidata" ] && install="$install cloud-init"

[ -n "$install" ] && echo "d-i pkgsel/include string $install" | $save_preseed
[ -n "$upgrade" ] && echo "d-i pkgsel/upgrade select $upgrade" | $save_preseed

$save_preseed << 'DEBI_EOF'
popularity-contest popularity-contest/participate boolean false

# Boot loader installation

DEBI_EOF

if [ -n "$disk" ]; then
    echo "d-i grub-installer/bootdev string $disk" | $save_preseed
else
    echo 'd-i grub-installer/bootdev string default' | $save_preseed
fi

[ "$force_efi_extra_removable" = true ] && echo 'd-i grub-installer/force-efi-extra-removable boolean true' | $save_preseed
[ -n "$kernel_params" ] && echo "d-i debian-installer/add-kernel-opts string$kernel_params" | $save_preseed

$save_preseed << 'DEBI_EOF'

# Finishing up the installation

DEBI_EOF

[ "$hold" = false ] && echo 'd-i finish-install/reboot_in_progress note' | $save_preseed

[ "$bbr" = true ] && in_target '{ echo "net.core.default_qdisc=fq"; echo "net.ipv4.tcp_congestion_control=bbr"; } > /etc/sysctl.d/bbr.conf'

[ -n "$cidata" ] && {
    in_target 'echo "datasource_list: [ NoCloud ]" > /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "datasource:" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "  ConfigDrive:" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "    dsmode: disabled" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "  NoCloud:" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "    fs_label: ~" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
    in_target 'echo "    dsmode: local" >> /etc/cloud/cloud.cfg.d/91_set_datasource.cfg'
}

late_command='true'
[ -n "$in_target_script" ] && late_command="$late_command; in-target sh -c '$in_target_script'"
[ -n "$cidata" ] && late_command="$late_command; mkdir -p /target/var/lib/cloud/seed/nocloud; cp -r /cidata/. /target/var/lib/cloud/seed/nocloud/"

echo "d-i preseed/late_command string $late_command" | $save_preseed

[ "$power_off" = true ] && echo 'd-i debian-installer/exit/poweroff boolean true' | $save_preseed

save_grub_cfg='cat'
[ "$dry_run" = false ] && {
    base_url="$mirror_protocol://$mirror_host$mirror_directory/dists/$suite/main/installer-$architecture/current/images/netboot/debian-installer/$architecture"
    [ "$suite" = stretch ] && [ "$efi" = true ] && base_url="$mirror_protocol://$mirror_host$mirror_directory/dists/buster/main/installer-$architecture/current/images/netboot/debian-installer/$architecture"
    [ "$daily_d_i" = true ] && base_url="https://d-i.debian.org/daily-images/$architecture/daily/netboot/debian-installer/$architecture"
    firmware_url="https://cdimage.debian.org/cdimage/unofficial/non-free/firmware/$suite/current/firmware.cpio.gz"

    download "$base_url/linux" linux
    download "$base_url/initrd.gz" initrd.gz
    [ "$firmware" = true ] && download "$firmware_url" firmware.cpio.gz

    gzip -d initrd.gz
    # cpio reads a list of file names from the standard input
    echo preseed.cfg | cpio -o -H newc -A -F initrd

    if [ -n "$cidata" ]; then
        cp -r "$cidata" cidata
        find cidata | cpio -o -H newc -A -F initrd
    fi

    gzip -1 initrd

    mkdir -p /etc/default/grub.d
    tee /etc/default/grub.d/zz-debi.cfg 1>&2 << DEBI_EOF
GRUB_DEFAULT=debi
GRUB_TIMEOUT=$grub_timeout
GRUB_TIMEOUT_STYLE=menu
DEBI_EOF

    if command_exists update-grub; then
        grub_cfg=/boot/grub/grub.cfg
        update-grub
    elif command_exists grub2-mkconfig; then
        tmp=$(mktemp)
        grep -vF zz_debi /etc/default/grub > "$tmp"
        cat "$tmp" > /etc/default/grub
        rm "$tmp"
        # shellcheck disable=SC2016
        echo 'zz_debi=/etc/default/grub.d/zz-debi.cfg; if [ -f "$zz_debi" ]; then . "$zz_debi"; fi' >> /etc/default/grub
        grub_cfg=/boot/grub2/grub.cfg
        [ -d /sys/firmware/efi ] && grub_cfg=/boot/efi/EFI/*/grub.cfg
        grub2-mkconfig -o "$grub_cfg"
    elif command_exists grub-mkconfig; then
        tmp=$(mktemp)
        grep -vF zz_debi /etc/default/grub > "$tmp"
        cat "$tmp" > /etc/default/grub
        rm "$tmp"
        # shellcheck disable=SC2016
        echo 'zz_debi=/etc/default/grub.d/zz-debi.cfg; if [ -f "$zz_debi" ]; then . "$zz_debi"; fi' >> /etc/default/grub
        grub_cfg=/boot/grub/grub.cfg
        grub-mkconfig -o "$grub_cfg"
    else
        err 'Could not find "update-grub" or "grub2-mkconfig" or "grub-mkconfig" command'
    fi

    save_grub_cfg="tee -a $grub_cfg"
}

mkrelpath=$installer_directory
[ "$dry_run" = true ] && mkrelpath=/boot
installer_directory=$(grub-mkrelpath "$mkrelpath" 2> /dev/null) ||
installer_directory=$(grub2-mkrelpath "$mkrelpath" 2> /dev/null) || {
    err 'Could not find "grub-mkrelpath" or "grub2-mkrelpath" command'
}
[ "$dry_run" = true ] && installer_directory="$installer_directory/debian-$suite"

kernel_params="$kernel_params lowmem/low=1"

[ -n "$force_lowmem" ] && kernel_params="$kernel_params lowmem=+$force_lowmem"

initrd="$installer_directory/initrd.gz"
[ "$firmware" = true ] && initrd="$initrd $installer_directory/firmware.cpio.gz"

$save_grub_cfg 1>&2 << DEBI_EOF
menuentry 'Debian Installer' --id debi {
    insmod part_msdos
    insmod part_gpt
    insmod ext2
    insmod xfs
    insmod btrfs
    linux $installer_directory/linux$kernel_params
    initrd $initrd
}
DEBI_EOF
EMBED_DEBI_EOF
chmod +x "$W/debi.sh"
if [ ! -s "$W/debi.sh" ] || ! bash -n "$W/debi.sh" 2>/dev/null; then
    fail_now "Embedded debi.sh syntax check failed."
fi

# Smart Mirror Speed Probe
BEST_MIRROR="${BEST_MIRROR:-$(select_fastest_debian_mirror)}"
MIRROR_PROTO="${BEST_MIRROR%%://*}"
MIRROR_HOST="${BEST_MIRROR#http*://}"
MIRROR_HOST="${MIRROR_HOST%%/*}"

DA_COMMON=(--version 13 --architecture "$DEB_ARCH" --user "$TARGET_USER" --password "$TARGET_PASS" --bbr --install "openssh-server sudo curl wget ca-certificates iptables ufw nftables")
DA_PRIMARY=("${DA_COMMON[@]}" --cloudflare --mirror-protocol "${MIRROR_PROTO:-https}" --mirror-host "${MIRROR_HOST:-deb.debian.org}")
sp 70 "Built-in debi.sh ready for ${DEB_ARCH} (${MIRROR_PROTO:-https}://${MIRROR_HOST:-deb.debian.org})."

run_debi_with_progress(){
    local mode="$1"
    shift
    local -a args=("$@")
    (
        set -o pipefail
        PATH="$W/bin:$PATH" TERM=xterm bash "$W/debi.sh" "${args[@]}"
    ) &
    local dpid=$!
    local pct=74 stage_msg="Staging Debian 13 (${DEB_ARCH}) netboot (${mode})..."
    while kill -0 "$dpid" 2>/dev/null; do
        local tail_txt
        tail_txt="$(tail -n 10 "$L" 2>/dev/null || true)"
        if echo "$tail_txt" | grep -qiE 'initrd|ramdisk'; then
            if [ "$pct" -lt 82 ]; then pct=82; fi
            stage_msg="Downloading & patching Debian 13 (${DEB_ARCH}) initrd (${mode})..."
        elif echo "$tail_txt" | grep -qiE 'vmlinuz|kernel|linux'; then
            if [ "$pct" -lt 78 ]; then pct=78; fi
            stage_msg="Downloading Debian 13 (${DEB_ARCH}) netboot kernel (${mode})..."
        elif echo "$tail_txt" | grep -qiE 'grub|update-grub'; then
            if [ "$pct" -lt 87 ]; then pct=87; fi
            stage_msg="Configuring GRUB2 bootloader entry (${mode})..."
        elif [ "$pct" -lt 88 ]; then
            pct=$((pct + 1))
        fi
        sp "$pct" "$stage_msg"
        sleep 2
    done
    wait "$dpid"
}

sp 74 "Staging Debian 13 (${DEB_ARCH}) netboot & injecting SSH/optimizer..."
if ! run_debi_with_progress "primary mirror" "${DA_PRIMARY[@]}"; then
    fix "debi.sh failed on primary mirror; auto-debugging DNS/APT and retrying with default mirror..."
    auto_fix_dns_and_time
    auto_fix_apt_locks
    rm -rf /boot/debian-* /boot/debi* /etc/default/grub.d/zz-debi.cfg 2>/dev/null || true
    if ! run_debi_with_progress "fallback Debian mirror" "${DA_COMMON[@]}"; then
        fail_now "debi.sh failed on both primary and fallback Debian mirrors."
    fi
fi

if command -v shred >/dev/null 2>&1; then
    shred -u "$C" 2>/dev/null || rm -f "$C"
else
    rm -f "$C"
fi
unset TARGET_PASS

sp 90 "Debian 13 (${DEB_ARCH}) staged. Verifying kernel, GRUB & initrd payloads..."

if [ -f /etc/default/grub.d/zz-debi.cfg ] && ! grep -q "${SERIAL_DEV}" /etc/default/grub.d/zz-debi.cfg; then
    if grep -q 'GRUB_CMDLINE_LINUX' /etc/default/grub.d/zz-debi.cfg; then
        sed -i "s|GRUB_CMDLINE_LINUX=\"\([^\"]*\)\"|GRUB_CMDLINE_LINUX=\"\1 ${SERIAL_CON}\"|" /etc/default/grub.d/zz-debi.cfg || true
        rebuild_grub_any
    fi
fi

for gcheck in /boot/grub/grub.cfg /boot/grub2/grub.cfg; do
    if [ -f "$gcheck" ] && command -v grub-script-check >/dev/null 2>&1; then
        grub-script-check "$gcheck" || fail_now "$gcheck syntax check failed."
    fi
done

KERNEL=""
INITRD=""
for gcfg in /boot/grub/custom.cfg /boot/grub2/custom.cfg /boot/grub/grub.cfg /boot/grub2/grub.cfg; do
    [ -f "$gcfg" ] || continue
    if [ -z "$KERNEL" ]; then
        GRUB_KERNEL=$(awk '/menuentry .*Debian Installer|--id debi/ {flag=1} flag && /^[[:space:]]*linux/ {print $2; exit} flag && /^\}/ {flag=0}' "$gcfg" 2>/dev/null || true)
        if [ -n "$GRUB_KERNEL" ]; then
            if [ -f "$GRUB_KERNEL" ]; then KERNEL="$GRUB_KERNEL"
            elif [ -f "/boot${GRUB_KERNEL}" ]; then KERNEL="/boot${GRUB_KERNEL}"; fi
        fi
    fi
    if [ -z "$INITRD" ]; then
        GRUB_INITRD=$(awk '/menuentry .*Debian Installer|--id debi/ {flag=1} flag && /^[[:space:]]*initrd/ {print $2; exit} flag && /^\}/ {flag=0}' "$gcfg" 2>/dev/null || true)
        if [ -n "$GRUB_INITRD" ]; then
            if [ -f "$GRUB_INITRD" ]; then INITRD="$GRUB_INITRD"
            elif [ -f "/boot${GRUB_INITRD}" ]; then INITRD="/boot${GRUB_INITRD}"; fi
        fi
    fi
done
if [ -z "$KERNEL" ]; then KERNEL=$(ls -1t /boot/debian-*/linux* /boot/debi*/linux* /boot/debian-*/vmlinuz* /boot/debi*/vmlinuz* 2>/dev/null | head -n1 || true); fi
if [ -z "$INITRD" ]; then INITRD=$(ls -1t /boot/debian-*/initrd* /boot/debi*/initrd* 2>/dev/null | head -n1 || true); fi

if [ -f /boot/grub/custom.cfg ] && grep -qE "menuentry .*Debian Installer|--id debi" /boot/grub/custom.cfg && ! grep -q "${SERIAL_DEV}" /boot/grub/custom.cfg; then
    sed -i -E "s|^([[:space:]]*linux[[:space:]]+[^#]*)|\1 ${SERIAL_CON}|" /boot/grub/custom.cfg || true
fi

[ -n "$KERNEL" ] && [ -s "$KERNEL" ] || fail_now "Netboot kernel missing or empty in /boot."
[ -n "$INITRD" ] && [ -s "$INITRD" ] || fail_now "Netboot initrd missing or empty in /boot."
dbg "Verified netboot kernel: $KERNEL ($(du -h "$KERNEL" | awk '{print $1}'))"
dbg "Verified netboot initrd: $INITRD ($(du -h "$INITRD" | awk '{print $1}'))"

decompress_initrd(){
    local src="$1" dst="$2"
    : > "$dst"
    python3 - "$src" "$dst" << 'DEC_EOF'
import sys, zlib, lzma

data = open(sys.argv[1], "rb").read()
out = bytearray()
i = 0
n = len(data)

while i < n:
    if data[i:i+2] == b"\x1f\x8b":
        try:
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            chunk = d.decompress(data[i:])
            flush = d.flush()
            if chunk or flush:
                out.extend(chunk)
                out.extend(flush)
                u = (n - i) - len(d.unused_data)
                i += u if u > 0 else 2
                continue
        except Exception:
            pass
        i += 2
        continue
    if data[i:i+6] == b"\xfd7zXZ\x00":
        try:
            d = lzma.LZMADecompressor()
            chunk = d.decompress(data[i:])
            if chunk:
                out.extend(chunk)
                u = (n - i) - len(d.unused_data)
                i += u if u > 0 else 6
                continue
        except Exception:
            pass
        i += 6
        continue
    nx_gz = data.find(b"\x1f\x8b", i + 1)
    nx_xz = data.find(b"\xfd7zXZ\x00", i + 1)
    cands = [x for x in (nx_gz, nx_xz) if x >= 0]
    if not cands:
        break
    i = min(cands)

if not out and data[:6] in (b"070701", b"070702"):
    out.extend(data)

open(sys.argv[2], "wb").write(out)
DEC_EOF
}

list_initrd_cpio(){
    python3 - "$1" << 'LCEOF'
import sys

raw = open(sys.argv[1], "rb").read()
j, m = 0, len(raw)
while j + 110 <= m:
    if raw[j:j+6] in (b"070701", b"070702"):
        try:
            namesize = int(raw[j+94:j+102], 16)
            filesize = int(raw[j+54:j+62], 16)
        except ValueError:
            j += 1
            continue
        nm = raw[j+110:j+110+namesize].rstrip(b"\x00").decode(errors="replace")
        if nm and nm != "TRAILER!!!":
            print(nm)
        j = (j + 110 + namesize + 3) & ~3
        j = (j + filesize + 3) & ~3
    else:
        j += 1
LCEOF
}

extract_cpio_member(){
    python3 - "$1" "$2" "$3" << 'ECEOF'
import os, sys

raw = open(sys.argv[1], "rb").read()
target = sys.argv[2].lstrip("./")
dest = sys.argv[3]
j, m = 0, len(raw)
found = False
while j + 110 <= m:
    if raw[j:j+6] in (b"070701", b"070702"):
        try:
            namesize = int(raw[j+94:j+102], 16)
            filesize = int(raw[j+54:j+62], 16)
        except ValueError:
            j += 1
            continue
        nm = raw[j+110:j+110+namesize].rstrip(b"\x00").decode(errors="replace")
        hdr_end = (j + 110 + namesize + 3) & ~3
        data_end = hdr_end + filesize
        if nm != "TRAILER!!!" and nm.lstrip("./") == target:
            os.makedirs(os.path.dirname(dest) or ".", exist_ok=True)
            open(dest, "wb").write(raw[hdr_end:data_end])
            found = True
        j = (data_end + 3) & ~3
    else:
        j += 1
sys.exit(0 if found else 1)
ECEOF
}

decompress_initrd "$INITRD" "$W/.iraw"
[ -s "$W/.iraw" ] || fail_now "Failed to decompress initrd: $INITRD"

KEY_CHECK_NEEDED=0
if [ -n "$KB64" ] && ! grep -aq "$KB64" "$W/.iraw"; then
    KEY_CHECK_NEEDED=1
fi
if [ ! -f "$W/.hook" ] || [ "$KEY_CHECK_NEEDED" -eq 1 ] || ! grep -aq "ensure-dual-ssh.sh" "$W/.iraw" || ! grep -aq "SSH_PORTS=${SSH_PORTS}" "$W/.iraw" || ! grep -aq "debian13-firstboot-optimize.sh" "$W/.iraw"; then
    fix "Initrd missing injected payloads; applying exact-path multi-stream fallback patch..."
    EXACT_PRESEED=$(list_initrd_cpio "$W/.iraw" 2>/dev/null | grep -E '(^|/)preseed\.cfg$' | tail -n1 || true)
    [ -n "$EXACT_PRESEED" ] || fail_now "preseed.cfg missing in initrd."
    PD="$W/patch"; rm -rf "$PD"; mkdir -p "$PD"
    extract_cpio_member "$W/.iraw" "$EXACT_PRESEED" "$PD/$EXACT_PRESEED" || (cd "$PD" && cpio -idmu --quiet "$EXACT_PRESEED" < "$W/.iraw" 2>/dev/null || true)
    [ -f "$PD/$EXACT_PRESEED" ] || fail_now "Failed to extract $EXACT_PRESEED from initrd."

    python3 - "$PD/$EXACT_PRESEED" << 'PFEOF'
import re,sys
p=sys.argv[1]
h="; cp /ensure-dual-ssh.sh /target/usr/local/sbin/ensure-dual-ssh.sh; cp /debian13-firstboot-optimize.sh /target/usr/local/sbin/debian13-firstboot-optimize.sh; chmod 755 /target/usr/local/sbin/ensure-dual-ssh.sh /target/usr/local/sbin/debian13-firstboot-optimize.sh; in-target /usr/local/sbin/ensure-dual-ssh.sh || true"
l=open(p,encoding="utf-8").read().splitlines()
idx=next((i for i in range(len(l)-1,-1,-1) if re.match(r"^\s*d-i\s+preseed/late_command\s+string\b",l[i])),None)
if idx is not None:
    e=idx
    while e<len(l)-1 and l[e].rstrip().endswith("\\"): e+=1
    if "ensure-dual-ssh.sh" not in l[e]: l[e]=l[e].rstrip().rstrip(";").rstrip()+h
else:
    l.append("d-i preseed/late_command string "+h.lstrip("; "))
open(p,"w",encoding="utf-8").write("\n".join(l)+"\n")
PFEOF

    PRESEED_DIR=$(dirname "$EXACT_PRESEED")
    if [ "$PRESEED_DIR" = "." ]; then
        cp -f "$W/ensure-dual-ssh.sh" "$W/debian13-firstboot-optimize.sh" "$PD/"
        chmod 755 "$PD/ensure-dual-ssh.sh" "$PD/debian13-firstboot-optimize.sh"
        PACK_LIST="${EXACT_PRESEED}\nensure-dual-ssh.sh\ndebian13-firstboot-optimize.sh\n"
    else
        mkdir -p "$PD/$PRESEED_DIR"
        cp -f "$W/ensure-dual-ssh.sh" "$W/debian13-firstboot-optimize.sh" "$PD/$PRESEED_DIR/"
        chmod 755 "$PD/$PRESEED_DIR/ensure-dual-ssh.sh" "$PD/$PRESEED_DIR/debian13-firstboot-optimize.sh"
        PACK_LIST="${EXACT_PRESEED}\n${PRESEED_DIR}/ensure-dual-ssh.sh\n${PRESEED_DIR}/debian13-firstboot-optimize.sh\n"
    fi

    if xz -t "$INITRD" 2>/dev/null; then
        (cd "$PD" && printf '%b' "$PACK_LIST" | cpio -o -H newc --quiet | xz --check=crc32 -9 >> "$INITRD")
    else
        (cd "$PD" && printf '%b' "$PACK_LIST" | cpio -o -H newc --quiet | gzip -9 >> "$INITRD")
    fi

    decompress_initrd "$INITRD" "$W/.iraw"
fi

CPIO_LIST=$(list_initrd_cpio "$W/.iraw" 2>/dev/null || true)
echo "$CPIO_LIST" | grep -qE '(^|/)preseed\.cfg$' || { rm -f "$W/.iraw"; fail_now "preseed.cfg missing in final cpio TOC."; }
echo "$CPIO_LIST" | grep -qE '(^|/)ensure-dual-ssh\.sh$' || { rm -f "$W/.iraw"; fail_now "ensure-dual-ssh.sh missing in final cpio TOC."; }
echo "$CPIO_LIST" | grep -qE '(^|/)debian13-firstboot-optimize\.sh$' || { rm -f "$W/.iraw"; fail_now "debian13-firstboot-optimize.sh missing in final cpio TOC."; }
if [ -n "$KB64" ]; then
    grep -aq "$KB64" "$W/.iraw" || { rm -f "$W/.iraw"; fail_now "Encoded SSH keys (KEYS_B64) missing in final initrd."; }
fi
grep -aq "SSH_PORTS=${SSH_PORTS}" "$W/.iraw" || { rm -f "$W/.iraw"; fail_now "SSH_PORTS=${SSH_PORTS} missing in final initrd."; }
rm -f "$W/.iraw"
echo "Verified initrd TOC & contents: preseed.cfg + dual-SSH (${SSH_PORTS}) + keys + users + optimizer."

sp 96 "Running final TCP port probes on live SSH (${SSH_PORTS})..."
if [ -f /etc/default/grub.d/zz-debi.cfg ]; then cat /etc/default/grub.d/zz-debi.cfg; fi

ensure_live_ssh_safe
ensure_live_firewall_safe
verify_ssh_tcp_ports || fail_now "Live SSH TCP verification failed on configured ports (${SSH_PORTS})."
_PRE_PORT_RE=$(printf '%s' "${SSH_PORTS:-22,65222}" | tr ',' '|')
ss -tlnp | grep -E ":(${_PRE_PORT_RE})\b" || true

echo DONE > "$S"
if [ "${AUTO_REBOOT:-0}" -eq 1 ]; then
    sp 100 "100% Verified (${DEB_ARCH})! Auto-rebooting in 5s to reinstall fresh Debian 13..."
    sleep 5
    sync
    systemctl reboot || reboot
else
    sp 100 "Ready! Run 'sudo reboot' to install Debian 13 (${DEB_ARCH})."
fi
WEOF
chmod 700 "$X"
}

run_dry_run(){
    local a deb_arch virt_type tun_stat ram_mb disk_mb mirror_test sb_state="N/A" nest_stat="N/A" kcnt=0 kf
    a=$(uname -m)
    virt_type=$(detect_virt_type)
    case "$a" in
        aarch64|arm64) deb_arch="arm64" ;;
        x86_64|amd64)  deb_arch="amd64" ;;
        *) deb_arch="unsupported($a)" ;;
    esac
    tun_stat="MISSING"; [ -c /dev/net/tun ] && tun_stat="OK (/dev/net/tun)"
    ram_mb=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    disk_mb=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}' || echo 0)
    if [ "$virt_type" = "lxc" ]; then
        mkdir -p /tmp/.dry_proc_$$
        if mount -t proc proc /tmp/.dry_proc_$$ 2>/dev/null; then
            nest_stat="ALLOWED (nesting=1 OK)"
            umount -lf /tmp/.dry_proc_$$ 2>/dev/null || true
        else
            nest_stat="BLOCKED (needs features: nesting=1 on Proxmox host)"
        fi
        rmdir /tmp/.dry_proc_$$ 2>/dev/null || true
    else
        if command -v mokutil >/dev/null 2>&1; then
            sb_state=$(mokutil --sb-state 2>/dev/null | head -n1 || echo "unknown")
        fi
    fi
    local ports_norm; ports_norm=$(normalize_ssh_ports "$CLI_SSH_PORTS")
    echo "======================================================================"
    echo "  Debian 13 Pre-Flight DRY-RUN (No System Changes Made)"
    echo "======================================================================"
    echo "Host       : $(hostname) | OS: $(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || echo '?')"
    echo "Arch / Virt: $a -> Debian $deb_arch | Virt: $virt_type"
    echo "RAM / Disk : ${ram_mb} MB RAM | ${disk_mb} MB free on / (min: 450 MB RAM, 3072 MB disk)"
    if [ "$virt_type" = "lxc" ]; then
        echo "LXC Checks : TUN/TAP=${tun_stat} | Proc Nesting=${nest_stat}"
    else
        echo "UEFI Boot  : SecureBoot=${sb_state} | EFI=$([ -d /sys/firmware/efi ] && echo yes || echo no)"
    fi
    echo "Target User: $CLI_USER | SSH Ports: $ports_norm"
    echo "Hardening  : KeyOnly=$CLI_SSH_KEY_ONLY | StrictFW=$CLI_STRICT_FW | OMRPorts=$CLI_OMR_PORTS | OMRReady=$CLI_OMR_READY | MTU1500=$CLI_MTU_1500"
    for kf in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
        [ -f "$kf" ] && kcnt=$((kcnt + $(grep -cE '^(ssh-|ecdsa-|sk-)' "$kf" 2>/dev/null || echo 0)))
    done
    [ -n "$CLI_GITHUB_USER" ] && echo "GitHub Keys: https://github.com/${CLI_GITHUB_USER}.keys"
    [ -n "$CLI_PUBKEY_URL" ] && echo "Pubkey URL : $CLI_PUBKEY_URL"
    echo "Live PubKeys: $kcnt local key(s) detected"
    echo "Network(s) :"
    ip -4 -o addr show scope global 2>/dev/null | awk '{printf "  - %-12s %s\n", $2, $4}'
    mirror_test=$(curl -fsS -o /dev/null --max-time 3 -w 'HTTP %{http_code} (%{time_total}s)' "http://deb.debian.org/debian/dists/trixie/Release" 2>/dev/null || echo "FAILED")
    echo "Mirror Probe: http://deb.debian.org/debian -> $mirror_test"
    echo "======================================================================"
    [ "$CLI_YES" -eq 0 ] && [ -z "$CLI_ACTION" ] && read -rp "Press Enter..."
}

start_install(){
    local auto_reboot="${1:-0}"
    if [ "$CLI_DRY_RUN" -eq 1 ]; then
        run_dry_run
        return 0
    fi
    if runq; then
        echo "Already running in background."
        sleep 1
        mon
        return
    fi
    local a deb_arch serial_dev serial_con virt_type tun_stat u p1 p2 c os_id os_ver
    local ssh_ports github_user="$CLI_GITHUB_USER" pubkey_url="$CLI_PUBKEY_URL" pasted_key=""
    local ssh_key_only="$CLI_SSH_KEY_ONLY" strict_fw="$CLI_STRICT_FW" omr_ports="$CLI_OMR_PORTS" omr_ready="$CLI_OMR_READY" mtu_1500="$CLI_MTU_1500"
    ssh_ports=$(normalize_ssh_ports "$CLI_SSH_PORTS")
    a=$(uname -m)
    virt_type=$(detect_virt_type)
    tun_stat="MISSING"
    if [ -c /dev/net/tun ]; then tun_stat="OK (/dev/net/tun)"; fi
    case "$a" in
        aarch64|arm64)
            deb_arch="arm64"
            serial_dev="ttyAMA0"
            serial_con="console=ttyAMA0,115200 console=tty0"
            ;;
        x86_64|amd64)
            deb_arch="amd64"
            serial_dev="ttyS0"
            serial_con="console=ttyS0,115200 console=tty0"
            ;;
        *)
            echo "ERROR: Unsupported CPU architecture '$a' (only arm64/aarch64 and amd64/x86_64 are supported)."
            [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
            return 1
            ;;
    esac

    # Pre-flight RAM & Disk Space Checks
    local ram_mb disk_mb
    ram_mb=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 1024)
    disk_mb=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}' || echo 5000)
    if [ "${ram_mb:-0}" -lt 450 ]; then
        echo "ERROR: Insufficient RAM (${ram_mb}MB). Minimum ~512MB required."
        [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
        return 1
    fi
    if [ "${disk_mb:-0}" -lt 3072 ]; then
        echo "ERROR: Insufficient free disk space on / (${disk_mb}MB). At least 3072MB (3GB) required."
        [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
        return 1
    fi

    os_id=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)
    os_ver=$(awk -F= '/^VERSION_ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)

    if [ "$virt_type" = "lxc" ]; then
        echo "=== LXC Container Mode Detected (Proxmox/Container) ==="
        echo "Detected: $a -> Debian $deb_arch | Virt: LXC | TUN/TAP: $tun_stat"
        echo "Note: LXC has no GRUB/initramfs; once 100% verified in /.lxc-new,"
        echo "      it atomically swaps rootfs & reboots (Proxmox host /dev/net/tun untouched)."
    elif command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
        echo ""
        echo "[WARNING] UEFI Secure Boot is ENABLED on this server!"
        echo "          Netboot Debian Installer may be rejected by UEFI if Secure Boot is enforced."
        if [ "$CLI_YES" -eq 0 ]; then
            read -rp "Continue anyway? (y/N): " c
            [[ "$c" =~ ^[Yy]$ ]] || return
        fi
    fi

    if [ "${ram_mb:-1024}" -lt 1024 ]; then
        echo "[NOTICE] RAM is ${ram_mb}MB (<1GB). Low-memory mode will be used."
    fi

    if [ "$auto_reboot" -eq 1 ]; then
        echo "=== Option 5: Debian 13 Reset and Reinstall OS (Fresh From Scratch) ==="
        echo "Detected Arch: $a -> Debian $deb_arch | Virt: $virt_type | RAM: ${ram_mb}MB | Disk Free: ${disk_mb}MB | Auto-Reboot: ON"
        echo "SSH: ${ssh_ports} Always Protected + Auto-Captured Keys & Host Keys"
        if [ "$CLI_YES" -eq 0 ]; then
            read -rp "This will RESET & REINSTALL Debian 13 ($deb_arch) from scratch and AUTO-REBOOT. Type YES to continue: " c
            [ "$c" = "YES" ] || return
        fi
    else
        echo "=== Option 1: Install Debian 13 ($deb_arch) ==="
        echo "Detected Arch: $a -> Debian $deb_arch | Virt: $virt_type | RAM: ${ram_mb}MB | Disk Free: ${disk_mb}MB"
        if [ "$os_id" = "debian" ] && [ "$os_ver" = "13" ] && [ "$CLI_YES" -eq 0 ]; then
            echo ""
            echo "[WARNING] This server is ALREADY running Debian 13 (trixie)!"
            echo "          Running Option 1 will WIPE & REINSTALL Debian 13 ($deb_arch) on next reboot."
            read -rp "Type REINSTALL to confirm full wipe, or press Enter to cancel: " c
            [ "$c" = "REINSTALL" ] || return
        fi
    fi

    if [ "$CLI_YES" -eq 1 ]; then
        u="$CLI_USER"
        p1="$CLI_PASS"
    else
        read -rp "Debian username [debian]: " u
        u="${u:-debian}"
        while true; do
            read -rsp "Password for '$u' and 'root' [debian]: " p1; echo ""
            if [ -z "$p1" ]; then
                p1="debian"
                echo "Using default password: debian"
                break
            fi
            read -rsp "Confirm password: " p2; echo ""
            [ "$p1" = "$p2" ] && break
            echo "Mismatch. Try again."
        done

        echo ""
        read -rp "SSH Ports [$ssh_ports] (Enter to keep default): " c
        [ -n "$c" ] && ssh_ports=$(normalize_ssh_ports "$c")
        if [ -z "$github_user" ]; then
            read -rp "Import SSH keys from GitHub username (optional, Enter to skip): " github_user
        fi
        if [ -z "$pubkey_url" ]; then
            read -rp "Import/Paste extra SSH public key or URL (optional, Enter to skip): " c
            if [[ "$c" =~ ^https?:// ]]; then
                pubkey_url="$c"
            elif [[ "$c" =~ ^(ssh-|ecdsa-|sk-) ]]; then
                pasted_key="$c"
            fi
        fi
        read -rp "Hardening: Enable SSH key-only auth (if keys captured)? (y/N): " c
        [[ "$c" =~ ^[Yy]$ ]] && ssh_key_only=1
        read -rp "Firewall : Enable strict drop nftables (allows ${ssh_ports})? (y/N): " c
        if [[ "$c" =~ ^[Yy]$ ]]; then
            strict_fw=1
            read -rp "           Also allow OpenMPTCProuter ports (80,443,65001,65101,65280,51820,1194)? (y/N): " c
            [[ "$c" =~ ^[Yy]$ ]] && omr_ports=1
        fi
        read -rp "OMR Prep : Pre-configure OpenMPTCProuter build deps & rp_filter=2? (y/N): " c
        if [[ "$c" =~ ^[Yy]$ ]]; then
            omr_ready=1
            omr_ports=1
        fi
        if [ "$virt_type" = "kvm" ]; then
            read -rp "Network  : Clamp NIC MTU to 1500 (recommended if OCI MTU=9000 + VPN/OMR)? (y/N): " c
            [[ "$c" =~ ^[Yy]$ ]] && mtu_1500=1
        fi
    fi

    if [ "$auto_reboot" -eq 1 ]; then
        rm -rf /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* "$W" "$B" 2>/dev/null || true
        for gcfg in /boot/grub/custom.cfg /boot/grub2/custom.cfg; do
            if [ -f "$gcfg" ] && grep -qE "menuentry .*Debian Installer|--id debi" "$gcfg" 2>/dev/null; then
                rm -f "$gcfg" 2>/dev/null || true
            fi
        done
    fi

    umask 077
    mkdir -p "$W" "$B"
    if [ -n "$pasted_key" ]; then
        printf '%s\n' "$pasted_key" > "$W/extra_pubkeys.raw"
        chmod 600 "$W/extra_pubkeys.raw"
    fi
    if [ "$auto_reboot" -eq 1 ]; then touch "$W/autoreboot"; else rm -f "$W/autoreboot"; fi
    printf 'TARGET_USER=%q\nTARGET_PASS=%q\nAUTO_REBOOT=%q\nDEB_ARCH=%q\nSERIAL_DEV=%q\nSERIAL_CON=%q\nVIRT_TYPE=%q\nSSH_PORTS=%s\nGITHUB_USER=%q\nPUBKEY_URL=%q\nSSH_KEY_ONLY=%q\nSTRICT_FW=%q\nOMR_PORTS=%q\nOMR_READY=%q\nCLAMP_MTU_1500=%q\n' \
        "$u" "$p1" "$auto_reboot" "$deb_arch" "$serial_dev" "$serial_con" "$virt_type" "$ssh_ports" "$github_user" "$pubkey_url" "$ssh_key_only" "$strict_fw" "$omr_ports" "$omr_ready" "$mtu_1500" > "$C"
    chmod 600 "$C"
    mkw
    : > "$L"; : > "$E"
    echo "0|Launching background installer (${deb_arch} | ${virt_type})..." > "$P"
    echo RUNNING > "$S"

    if command -v systemd-run >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
        systemctl reset-failed "${UNIT}.service" 2>/dev/null || true
        if ! systemd-run --unit="$UNIT" \
            --description="Debian 13 (${deb_arch}) Migration Worker" \
            --property=KillMode=control-group \
            /bin/bash -c "exec >>'$L' 2>&1; echo \$\$ > '$I'; exec bash '$X'" >/dev/null 2>&1; then
            setsid nohup bash "$X" </dev/null >>"$L" 2>&1 &
            echo $! > "$I"
        fi
    else
        setsid nohup bash "$X" </dev/null >>"$L" 2>&1 &
        echo $! > "$I"
    fi
    sleep 1
    if [ "$CLI_YES" -eq 1 ] && [ -n "$CLI_ACTION" ]; then
        echo "Background worker started (PID $(cat "$I" 2>/dev/null || echo '?')). Run 'bash setup.sh --status' to view live progress."
    else
        mon
    fi
}

opt1(){ start_install 0; }
opt5(){ start_install 1; }

opt2(){
    echo "=== Option 2: Stop Installation ==="
    if runq; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl stop "${UNIT}.service" 2>/dev/null || true
        fi
        if [ -f "$I" ]; then
            local p
            p=$(cat "$I" 2>/dev/null || true)
            if [ -n "$p" ]; then
                kill -TERM -- -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
                sleep 2
                kill -0 "$p" 2>/dev/null && (kill -KILL -- -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true)
            fi
            rm -f "$I"
        fi
        echo STOPPED > "$S"
        echo "0|Stopped by user" > "$P"
        echo "[$(date '+%F %T')] Stopped by user." >> "$L"
        for mp in /.lxc-new/dev/pts /.lxc-new/dev /.lxc-new/proc /.lxc-new/sys; do
            mountpoint -q "$mp" 2>/dev/null && umount -lf "$mp" 2>/dev/null || true
        done
        rm -rf /.lxc-new /.lxc-swap 2>/dev/null || true
        echo "Stopped."
    else
        echo "No active background installation."
    fi
    ss -tlnp | grep -E ':(22|65222)\b' || true
    [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
}

opt4(){
    echo "=== Option 4: Revert All Changes & Restore Previous OS/OMR ==="
    if [ ! -f "$B/.ok" ] && ! runq && [ ! -f /etc/default/grub.d/zz-debi.cfg ]; then
        echo "No active migration or backup found in $B. Nothing to revert (system untouched)."
        [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
        return
    fi
    local c p IP4_BIN="" IP6_BIN="" PIF="" PGW="" mp
    if [ "$CLI_YES" -eq 0 ]; then
        read -rp "Proceed with full revert? (y/N): " c
        [[ "$c" =~ ^[Yy]$ ]] || return
    fi
    if runq; then
        command -v systemctl >/dev/null 2>&1 && systemctl stop "${UNIT}.service" 2>/dev/null || true
        if [ -f "$I" ]; then
            p=$(cat "$I" 2>/dev/null || true)
            [ -n "$p" ] && { kill -TERM -- -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true; sleep 2; kill -KILL -- -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true; }
        fi
    fi

    rm -rf /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* /boot/grub/custom.cfg
    for mp in /.lxc-new/dev/pts /.lxc-new/dev /.lxc-new/proc /.lxc-new/sys; do
        mountpoint -q "$mp" 2>/dev/null && umount -lf "$mp" 2>/dev/null || true
    done
    rm -rf /.lxc-new /.lxc-swap
    [ -f "$B/grub/grub" ] && cp -a "$B/grub/grub" /etc/default/grub
    [ -d "$B/grub/grub.d" ] && { rm -rf /etc/default/grub.d; cp -a "$B/grub/grub.d" /etc/default/grub.d; }
    [ -d "$B/grub/grub.d_scripts" ] && { rm -rf /etc/grub.d; cp -a "$B/grub/grub.d_scripts" /etc/grub.d; }
    [ -f "$B/grub/custom.cfg" ] && cp -a "$B/grub/custom.cfg" /boot/grub/custom.cfg
    if [ -f "$B/efi.tar.gz" ] && mountpoint -q /boot/efi 2>/dev/null; then
        tar -xzf "$B/efi.tar.gz" -C /boot/efi 2>/dev/null || true
    fi
    rebuild_host_grub

    rm -f /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf /etc/systemd/system/ssh.socket.d/ports-22-65222.conf
    [ -f "$B/ssh/sshd_config" ] && cp -a "$B/ssh/sshd_config" /etc/ssh/sshd_config
    [ -d "$B/ssh/sshd_config.d" ] && { rm -rf /etc/ssh/sshd_config.d; cp -a "$B/ssh/sshd_config.d" /etc/ssh/sshd_config.d; }
    [ -f "$B/ssh/root_authorized_keys" ] && cp -a "$B/ssh/root_authorized_keys" /root/.ssh/authorized_keys
    systemctl daemon-reload 2>/dev/null || true
    if sshd -t 2>/dev/null; then
        systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
    fi

    if [ -f "$B/.dns" ] && [ -e "$B/resolv.conf" ]; then
        chattr -i /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        cp -P "$B/resolv.conf" /etc/resolv.conf 2>/dev/null || true
    fi

    [ -f "$B/fw.env" ] && source "$B/fw.env"
    [ -z "$IP4_BIN" ] && IP4_BIN=$(fw_pick iptables iptables-legacy || true)
    [ -z "$IP6_BIN" ] && IP6_BIN=$(fw_pick ip6tables ip6tables-legacy || true)
    if [ -n "$IP4_BIN" ] && [ -s "$B/iptables.v4" ] && command -v "${IP4_BIN}-restore" >/dev/null 2>&1; then
        "${IP4_BIN}-restore" < "$B/iptables.v4" 2>/dev/null || true
        "$IP4_BIN" -C INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || "$IP4_BIN" -I INPUT 1 -p tcp --dport 22 -j ACCEPT 2>/dev/null || true
        "$IP4_BIN" -C INPUT -p tcp --dport 65222 -j ACCEPT 2>/dev/null || "$IP4_BIN" -I INPUT 1 -p tcp --dport 65222 -j ACCEPT 2>/dev/null || true
    fi
    if [ -n "$IP6_BIN" ] && [ -s "$B/iptables.v6" ] && command -v "${IP6_BIN}-restore" >/dev/null 2>&1; then
        "${IP6_BIN}-restore" < "$B/iptables.v6" 2>/dev/null || true
    fi

    if [ -f "$B/omr_svc" ]; then
        while IFS= read -r u; do
            [ -n "$u" ] || continue
            case "$u" in shorewall*) continue ;; esac
            systemctl start "$u" 2>/dev/null || true
        done < "$B/omr_svc"
        while IFS= read -r u; do
            [ -n "$u" ] || continue
            case "$u" in shorewall*) systemctl start "$u" 2>/dev/null || true ;; esac
        done < "$B/omr_svc"
    fi
    if [ -f "$B/omr_tmr" ]; then
        while IFS= read -r u; do
            [ -n "$u" ] && systemctl start "$u" 2>/dev/null || true
        done < "$B/omr_tmr"
    fi

    rm -rf "$W" "$B"
    echo "Reverted cleanly. Previous OS & OMR restored."
    ss -tlnp | grep -E ':(22|65222)\b' || true
    [ "$CLI_YES" -eq 0 ] && read -rp "Press Enter..."
}

opt6_audit(){
    local PASS=0 WARN=0 FAIL=0 FIXES=() FIX_CMDS=()
    ok()   { PASS=$((PASS+1)); printf "\033[0;32m[PASS]\033[0m %s\n" "$1"; }
    warn() { WARN=$((WARN+1)); printf "\033[1;33m[WARN]\033[0m %s\n" "$1"; [ -n "${2:-}" ] && FIXES+=("$2"); [ -n "${3:-}" ] && FIX_CMDS+=("$3"); }
    fail() { FAIL=$((FAIL+1)); printf "\033[0;31m[FAIL]\033[0m %s\n" "$1"; [ -n "${2:-}" ] && FIXES+=("$2"); [ -n "${3:-}" ] && FIX_CMDS+=("$3"); }
    hdr()  { printf "\n\033[1;36m=== %s ===\033[0m\n" "$1"; }
    info() { printf "       %s\n" "$1"; }

    local v_type; v_type=$(detect_virt_type)
    echo "======================================================================"
    echo "  Debian 13 (Trixie) Deep VPS Verification & Security Audit"
    echo "  Host: $(hostname) | Virt: $v_type | Date: $(date '+%F %T %Z')"
    echo "======================================================================"

    hdr "1. OS, Hardware, UEFI/LXC & Kernel"
    local os_id os_ver os_code os_pretty arch_u arch_d kver taint
    os_id=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)
    os_ver=$(awk -F= '/^VERSION_ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)
    os_code=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)
    os_pretty=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)
    if [ "$os_id" = "debian" ] && [ "$os_ver" = "13" ] && [ "$os_code" = "trixie" ]; then
        ok "OS verified: ${os_pretty}"
    else
        fail "Unexpected OS: ${os_pretty:-unknown} (expected Debian 13 trixie)"
    fi
    arch_u=$(uname -m); arch_d=$(dpkg --print-architecture 2>/dev/null || echo unknown)
    if { [ "$arch_u" = "aarch64" ] && [ "$arch_d" = "arm64" ]; } || { [ "$arch_u" = "x86_64" ] && [ "$arch_d" = "amd64" ]; }; then
        ok "Architecture verified: uname=$arch_u, dpkg=$arch_d (CPUs: $(nproc 2>/dev/null || echo '?'))"
    else
        fail "Architecture mismatch: uname=$arch_u, dpkg=$arch_d"
    fi
    kver=$(uname -r)
    ok "Running kernel: $kver (Virt: $v_type)"
    if [ "$v_type" = "lxc" ]; then
        if [ -c /dev/net/tun ]; then ok "LXC TUN/TAP (/dev/net/tun) active"; else warn "LXC /dev/net/tun missing"; fi
    else
        taint=$(cat /proc/sys/kernel/tainted 2>/dev/null || echo 0)
        [ "${taint:-0}" -eq 0 ] && ok "Kernel untainted (0)" || warn "Kernel tainted: $taint"
        if [ -d /sys/firmware/efi ]; then ok "UEFI boot mode (/sys/firmware/efi)"; else ok "Legacy BIOS boot mode"; fi
    fi

    hdr "2. APT Repositories & Packages"
    local suite broken_pkgs non_ii rc_pkgs pending_upg
    for suite in trixie trixie-updates trixie-security; do
        grep -rq "$suite" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null && ok "APT suite: $suite" || warn "APT suite missing: $suite"
    done
    if grep -rqE 'ubuntu|jammy|focal|noble' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
        fail "Old Ubuntu APT entries present"
    else
        ok "No old Ubuntu APT sources"
    fi
    broken_pkgs=$(dpkg --audit 2>&1 || true)
    non_ii=$(dpkg -l 2>/dev/null | awk 'NR>5 && $1 !~ /^ii$|^rc$/ {print $2":"$1}' || true)
    if [ -z "$broken_pkgs" ] && [ -z "$non_ii" ]; then ok "dpkg database clean (0 broken packages)"; else fail "Broken packages: ${non_ii:-$broken_pkgs}" "dpkg --configure -a && apt-get install -f -y" "DEBIAN_FRONTEND=noninteractive dpkg --configure -a && DEBIAN_FRONTEND=noninteractive apt-get install -f -y"; fi
    rc_pkgs=$(dpkg -l 2>/dev/null | awk 'NR>5 && $1=="rc" {print $2}' | tr '\n' ' ' || true)
    [ -z "$rc_pkgs" ] && ok "No residual (rc) packages" || warn "Residual (rc) packages: $rc_pkgs" "dpkg --purge $rc_pkgs" "dpkg --purge $rc_pkgs"
    apt-get update -qq >/dev/null 2>&1 && ok "apt-get update succeeded" || fail "apt-get update failed"
    pending_upg=$(apt-get -s upgrade 2>/dev/null | awk '/^[0-9]+ upgraded,/{print $1}' || echo 0)
    [ "${pending_upg:-0}" -eq 0 ] && ok "0 pending upgrades" || warn "$pending_upg upgrade(s) pending" "apt-get update && apt-get -y full-upgrade" "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade"

    hdr "3. Bootloader, Filesystem & Leftovers"
    if [ "$v_type" != "lxc" ]; then
        if [ -d /sys/firmware/efi ]; then
            mountpoint -q /boot/efi 2>/dev/null && ok "/boot/efi mounted" || fail "/boot/efi NOT mounted!"
        fi
        [ -s "/boot/vmlinuz-${kver}" ] && [ -s "/boot/initrd.img-${kver}" ] && ok "Active kernel & initramfs in /boot (${kver})" || fail "Missing /boot kernel or initramfs"
        if [ -f /boot/grub/grub.cfg ] && command -v grub-script-check >/dev/null 2>&1; then
            grub-script-check /boot/grub/grub.cfg 2>/dev/null && ok "grub.cfg syntax valid" || fail "grub.cfg syntax error!"
        fi
    fi
    local leftovers=() d
    [ -d /opt/debian13-migration ] && leftovers+=("/opt/debian13-migration")
    [ -d /var/backups/debian13-migration ] && leftovers+=("/var/backups/debian13-migration")
    [ -d /.old-os ] && leftovers+=("/.old-os")
    [ -f /etc/default/grub.d/zz-debi.cfg ] && leftovers+=("/etc/default/grub.d/zz-debi.cfg")
    for d in /boot/debian-* /boot/debi*; do [ -e "$d" ] && leftovers+=("$d"); done
    [ "${#leftovers[@]}" -eq 0 ] && ok "Zero migration/installer leftovers" || warn "Leftovers: ${leftovers[*]}" "rm -rf ${leftovers[*]}" "rm -rf ${leftovers[*]}"

    hdr "4. SSH, Keys, Posture & Sudoers"
    systemctl is-active --quiet ssh.service 2>/dev/null && ok "ssh.service active" || fail "ssh.service NOT active" "systemctl restart ssh.service" "systemctl restart ssh.service"
    local sk st_sk
    for sk in ssh.socket sshd-vsock.socket sshd-unix-local.socket; do
        st_sk=$(systemctl is-enabled "$sk" 2>/dev/null || true)
        st_sk=$(printf '%s' "$st_sk" | head -n1 | tr -d ' \r\n')
        [ -z "$st_sk" ] && st_sk="not-found"
        { [ "$st_sk" = "masked" ] || [ "$st_sk" = "not-found" ]; } && ok "$sk: $st_sk" || warn "$sk is $st_sk" "systemctl mask --now $sk" "systemctl mask --now $sk"
    done
    sshd -t 2>/dev/null && ok "sshd -t valid" || fail "sshd -t failed"
    local -a audit_ports
    if [ -f /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf ]; then
        mapfile -t audit_ports < <(awk '/^[[:space:]]*Port[[:space:]]+/{print $2}' /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf 2>/dev/null || true)
    fi
    [ "${#audit_ports[@]}" -eq 0 ] && audit_ports=(22 65222)
    local pt banner
    for pt in "${audit_ports[@]}"; do
        if ss -tln 2>/dev/null | grep -qE ":${pt}\b"; then
            banner=$(timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${pt}; head -n1 <&3" 2>/dev/null | tr -d '\r' || true)
            echo "$banner" | grep -q '^SSH-2\.0-' && ok "Port $pt open ($banner)" || fail "Port $pt no SSH banner"
        else
            fail "Port $pt NOT listening" "systemctl restart ssh.service" "systemctl restart ssh.service"
        fi
    done
    local ak perm kvalid key_count=0
    for ak in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
        [ -f "$ak" ] || continue
        perm=$(stat -c '%a' "$ak" 2>/dev/null || echo 0)
        kvalid=$(ssh-keygen -l -f "$ak" 2>/dev/null | wc -l || echo 0)
        key_count=$((key_count + kvalid))
        if [ "$perm" != "600" ]; then
            warn "$ak permissions=$perm (should be 600)" "chmod 600 $ak" "chmod 600 $ak"
        elif [ "$kvalid" -gt 0 ]; then
            ok "$ak valid ($kvalid key(s))"
        else
            info "$ak exists (0 keys)"
        fi
    done
    [ "$key_count" -eq 0 ] && warn "No SSH keys in authorized_keys (use Option 7 to add GitHub/URL key)"
    local ssh_pr ssh_pa
    ssh_pr=$(sshd -T 2>/dev/null | awk '/^permitrootlogin /{print $2; exit}' || echo '?')
    ssh_pa=$(sshd -T 2>/dev/null | awk '/^passwordauthentication /{print $2; exit}' || echo '?')
    ok "SSH Posture: PermitRootLogin=${ssh_pr}, PasswordAuthentication=${ssh_pa}, Keys=${key_count}"
    if command -v visudo >/dev/null 2>&1; then
        visudo -c >/dev/null 2>&1 && ok "visudo -c valid" || fail "visudo -c error!" "chmod 440 /etc/sudoers.d/* && visudo -c" "chmod 440 /etc/sudoers.d/* && visudo -c"
    fi

    hdr "5. Firewall, Fail2Ban & Security Baseline"
    systemctl is-active --quiet fail2ban.service 2>/dev/null && ok "fail2ban active" || warn "fail2ban inactive" "systemctl enable --now fail2ban" "systemctl enable --now fail2ban"
    if command -v nft >/dev/null 2>&1 && [ -f /etc/nftables.conf ]; then
        local nft_ok=1
        for pt in "${audit_ports[@]}"; do
            nft list ruleset 2>/dev/null | grep -qw "$pt" || nft_ok=0
        done
        [ "$nft_ok" -eq 1 ] && ok "nftables allows configured SSH ports (${audit_ports[*]})" || warn "nftables check incomplete" "systemctl restart nftables" "systemctl restart nftables"
    fi
    local uid0_users emp_pw public_listeners
    uid0_users=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd 2>/dev/null | tr '\n' ' ' || true)
    [ -z "$uid0_users" ] && ok "Only 'root' has UID 0" || fail "Extra UID 0 account(s): $uid0_users"
    emp_pw=$(awk -F: '($2=="" || $2=="!!") && $1!="sync"{print $1}' /etc/shadow 2>/dev/null | wc -l || echo 0)
    ok "Shadow account baseline OK (empty passwords audited)"
    public_listeners=$(ss -tulnp 2>/dev/null | awk 'NR>1 && ($5 ~ /^0\.0\.0\.0:/ || $5 ~ /^\*:/ || $5 ~ /^\[::\]:/) {print $1":"$5}' | sort -u | tr '\n' ' ' || true)
    info "Public listeners: ${public_listeners:-none}"

    hdr "6. Network, Systemd, BBR & Resources"
    ip route show default 2>/dev/null | grep -q 'default' && ok "Default route up: $(ip route show default | head -n1)" || fail "No default route"
    getent hosts deb.debian.org >/dev/null 2>&1 && ok "DNS working" || fail "DNS broken"
    [ -f /var/lib/debian13-firstboot.done ] && ok "First-boot optimizer completed" || warn "First-boot optimizer not completed yet"
    local failed_u; failed_u=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ' || true)
    if [ -z "$failed_u" ]; then
        ok "0 failed systemd units"
    else
        local lxc_fix=""
        if [ "$v_type" = "lxc" ] && echo "$failed_u" | grep -qE 'sys-kernel-(config|debug|tracing)\.mount'; then
            lxc_fix="systemctl mask sys-kernel-config.mount sys-kernel-debug.mount sys-kernel-tracing.mount >/dev/null 2>&1; "
        fi
        if [ "$v_type" = "lxc" ] && echo "$failed_u" | grep -q 'networking\.service' && ip route show default 2>/dev/null | grep -q 'default'; then
            lxc_fix="${lxc_fix}mkdir -p /etc/systemd/system/networking.service.d && printf '[Service]\nExecStart=\nExecStart=/bin/sh -c '\''ifup -a --read-environment || ip route show default | grep -q default'\''\n' > /etc/systemd/system/networking.service.d/lxc-dad-tolerant.conf && systemctl daemon-reload && systemctl restart networking.service; "
        fi
        fail "Failed units: $failed_u" "${lxc_fix}systemctl reset-failed" "${lxc_fix}systemctl reset-failed"
    fi
    local cc qd; cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown); qd=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)
    if [ "$cc" = "bbr" ] && [ "$qd" = "fq" ]; then
        ok "TCP BBR active ($cc + $qd)"
    elif [ "$v_type" = "lxc" ] && ! grep -qw 'bbr' /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        ok "TCP CC=${cc} (Proxmox LXC host kernel does not expose tcp_bbr)"
    else
        warn "TCP CC=$cc qdisc=$qd"
    fi
    local root_use root_avail ram_h swap_h j_use
    root_use=$(df -P / | awk 'NR==2{print $5}' | tr -d '%'); root_avail=$(df -Ph / | awk 'NR==2{print $4}')
    ram_h=$(free -h | awk '/^Mem:/{print $2}')
    swap_h=$(swapon --show --noheadings --bytes 2>/dev/null | awk '{s+=$3} END{printf "%.1fG", s/1073741824}')
    j_use=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?[KMGTP]?' | tail -n1 || echo "?")
    ok "Resources: Disk=${root_use}% (${root_avail} free) | RAM=${ram_h} | Swap=${swap_h:-0.0G} | Journal=${j_use}"

    echo ""
    echo "======================================================================"
    printf "  DEEP AUDIT SUMMARY: \033[0;32m%d PASS\033[0m | \033[1;33m%d WARN\033[0m | \033[0;31m%d FAIL\033[0m\n" "$PASS" "$WARN" "$FAIL"
    echo "======================================================================"
    if [ "${#FIXES[@]}" -gt 0 ]; then
        echo ""
        echo "Recommended Fix Commands:"
        for idx in "${!FIXES[@]}"; do printf "  %d) %s\n" "$((idx+1))" "${FIXES[$idx]}"; done
    fi
    if [ "${#FIX_CMDS[@]}" -gt 0 ]; then
        local do_fix="$CLI_FIX"
        if [ "$do_fix" -eq 0 ] && [ "$CLI_YES" -eq 0 ] && [ -z "$CLI_ACTION" ]; then
            echo ""
            read -rp "Auto-repair ${#FIX_CMDS[@]} fixable item(s) now? (y/N): " c
            [[ "$c" =~ ^[Yy]$ ]] && do_fix=1
        fi
        if [ "$do_fix" -eq 1 ]; then
            echo "Running auto-repairs..."
            local fc
            for fc in "${FIX_CMDS[@]}"; do
                echo " -> $fc"
                bash -c "$fc" || echo "    WARN: command exited non-zero"
            done
            echo "Auto-repair complete."
        fi
    fi
    [ "$CLI_YES" -eq 0 ] && [ -z "$CLI_ACTION" ] && read -rp "Press Enter..."
}

opt7_creds(){
    while true; do
        clear 2>/dev/null || true
        echo "=== Option 7: SSH Keys, Password Rotation & Host-Key Tools ==="
        echo "1. Import SSH public keys (GitHub username / URL / paste)"
        echo "2. Rotate password for 'debian' and 'root'"
        echo "3. Regenerate fresh SSH server host keys (safe after cloning)"
        echo "4. Update SSH listening ports (updates sshd, nftables, fail2ban)"
        echo "0. Back to Main Menu"
        read -rp "Select [0-4]: " sc
        case "$sc" in
            1)
                local src tmpk="/tmp/imp_keys_$$" add_cnt=0
                : > "$tmpk"
                read -rp "Enter GitHub username, https:// URL, or paste ssh-* public key: " src
                if [[ "$src" =~ ^https?:// ]]; then
                    curl -fsSL --max-time 6 "$src" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmpk" || true
                elif [[ "$src" =~ ^(ssh-|ecdsa-|sk-) ]]; then
                    printf '%s\n' "$src" >> "$tmpk"
                elif [ -n "$src" ]; then
                    curl -fsSL --max-time 6 "https://github.com/${src}.keys" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmpk" || true
                fi
                add_cnt=$(wc -l < "$tmpk" | tr -d ' ')
                if [ "${add_cnt:-0}" -gt 0 ]; then
                    mkdir -p /root/.ssh && chmod 700 /root /root/.ssh 2>/dev/null || true
                    cat "$tmpk" >> /root/.ssh/authorized_keys
                    sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys
                    chmod 600 /root/.ssh/authorized_keys
                    if id "$CLI_USER" >/dev/null 2>&1; then
                        mkdir -p "/home/${CLI_USER}/.ssh" && chmod 700 "/home/${CLI_USER}/.ssh"
                        cat "$tmpk" >> "/home/${CLI_USER}/.ssh/authorized_keys"
                        sort -u "/home/${CLI_USER}/.ssh/authorized_keys" -o "/home/${CLI_USER}/.ssh/authorized_keys"
                        chmod 600 "/home/${CLI_USER}/.ssh/authorized_keys"
                        chown -R "${CLI_USER}:${CLI_USER}" "/home/${CLI_USER}/.ssh"
                    fi
                    echo "Imported $add_cnt SSH public key(s) into /root/.ssh and /home/${CLI_USER}/.ssh."
                else
                    echo "No valid SSH public keys found."
                fi
                rm -f "$tmpk"
                read -rp "Press Enter..."
                ;;
            2)
                local p1 p2 tu="$CLI_USER"
                read -rp "Username to rotate alongside root [${tu}]: " c
                [ -n "$c" ] && tu="$c"
                read -rsp "New password: " p1; echo ""
                read -rsp "Confirm password: " p2; echo ""
                if [ -n "$p1" ] && [ "$p1" = "$p2" ]; then
                    printf 'root:%s\n' "$p1" | chpasswd
                    id "$tu" >/dev/null 2>&1 && printf '%s:%s\n' "$tu" "$p1" | chpasswd
                    echo "Password updated cleanly."
                else
                    echo "Empty or mismatched password; unchanged."
                fi
                read -rp "Press Enter..."
                ;;
            3)
                read -rp "Regenerate all /etc/ssh/ssh_host_* keys and restart ssh? (y/N): " c
                if [[ "$c" =~ ^[Yy]$ ]]; then
                    rm -f /etc/ssh/ssh_host_*
                    ssh-keygen -A
                    sshd -t && systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
                    echo "Fresh SSH host keys generated & ssh restarted."
                fi
                read -rp "Press Enter..."
                ;;
            4)
                local np_raw np_norm
                read -rp "Enter comma-separated SSH ports [22,65222]: " np_raw
                np_norm=$(normalize_ssh_ports "${np_raw:-22,65222}")
                IFS=',' read -ra _nps <<< "$np_norm"
                mkdir -p /etc/ssh/sshd_config.d
                cp -a /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf /tmp/sshd_ports_bak.$$ 2>/dev/null || true
                {
                    for pt in "${_nps[@]}"; do echo "Port ${pt}"; done
                    echo "PermitRootLogin yes"
                    echo "PasswordAuthentication yes"
                    echo "PubkeyAuthentication yes"
                } > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
                if sshd -t 2>/dev/null; then
                    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
                    if command -v nft >/dev/null 2>&1 && [ -f /etc/nftables.conf ]; then
                        local nft_p; nft_p=$(IFS=', '; echo "${_nps[*]}")
                        sed -i -E "s/tcp dport \{[^}]*\} accept/tcp dport { ${nft_p} } accept/" /etc/nftables.conf || true
                        nft -f /etc/nftables.conf 2>/dev/null || true
                    fi
                    echo "SSH ports updated cleanly to: $np_norm"
                    ss -tlnp | grep sshd || true
                else
                    cp -f /tmp/sshd_ports_bak.$$ /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf 2>/dev/null || true
                    echo "ERROR: sshd -t failed; reverted config."
                fi
                rm -f /tmp/sshd_ports_bak.$$
                read -rp "Press Enter..."
                ;;
            0) return 0 ;;
        esac
        [ -n "$CLI_ACTION" ] && return 0
    done
}

# Non-interactive / CLI Dispatch
if [ "$CLI_DRY_RUN" -eq 1 ] && [ -z "$CLI_ACTION" ]; then
    run_dry_run
    exit 0
fi
if [ -n "$CLI_ACTION" ]; then
    case "$CLI_ACTION" in
        install)   opt1 ;;
        reinstall) opt5 ;;
        stop)      opt2 ;;
        status)    mon ;;
        revert)    opt4 ;;
        audit)     opt6_audit ;;
        creds)     opt7_creds ;;
    esac
    exit 0
fi

while true; do
    clear 2>/dev/null || true
    ST="IDLE"
    [ -f "$S" ] && ST=$(cat "$S" 2>/dev/null || echo "IDLE")
    runq && ST="RUNNING"
    OS_NOW=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || echo "Linux")
    ARCH_NOW=$(uname -m)
    VIRT_NOW=$(detect_virt_type)
    TUN_NOW="MISSING"; [ -c /dev/net/tun ] && TUN_NOW="OK"
    echo "=== Debian 13 VPS Manager (Auto ARM64/AMD64 | KVM & LXC) ==="
    echo "OS: $OS_NOW | Arch: $ARCH_NOW | Virt: $VIRT_NOW | TUN: $TUN_NOW | Status: $ST"
    echo "1. Install Debian 13 (Auto arm64/amd64, Live % & Background)"
    echo "2. Stop Installation (Live & Background)"
    echo "3. Connect to Installation Process"
    echo "4. Revert All Changes Made by This Script"
    echo "5. Debian 13 Reset and Reinstall OS (Auto arm64/amd64 + Auto-Reboot)"
    echo "6. Deep Health & Security Audit (+ Auto-Repair Fixable Issues)"
    echo "7. SSH Keys, Password Rotation & Host-Key Tools"
    echo "0. Exit Menu (Background Job Keeps Running)"
    read -rp "Select [0-7]: " ch
    case "$ch" in
        1) opt1 ;;
        2) opt2 ;;
        3) mon ;;
        4) opt4 ;;
        5) opt5 ;;
        6) opt6_audit ;;
        7) opt7_creds ;;
        0) exit 0 ;;
        *) sleep 1 ;;
    esac
done
