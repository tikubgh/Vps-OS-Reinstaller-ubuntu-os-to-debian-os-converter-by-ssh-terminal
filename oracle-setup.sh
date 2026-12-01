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
        read -rp "Press Enter..."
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
        echo "=== Debian 13 ($(uname -m)) Live Monitor (Auto-Debug & Auto-Fix) ==="
        echo "Status : $st"
        printf "Progress: "; bar "$pct"; echo ""
        echo "Stage  : $stg"
        echo "SSH    : Ports 22 & 65222 (Protected + Same Keys & Host Keys)"
        echo "------------------------------------------------------------"
        [ -f "$L" ] && tail -n 14 "$L"
        echo "------------------------------------------------------------"
        if [ "$st" = "DONE" ]; then
            if [ -f "$W/autoreboot" ]; then
                echo "[100% VERIFIED] Auto-rebooting into fresh Debian 13 installer (5s)..."
                echo "SSH ports 22 & 65222 + captured keys will come back up automatically after install (~7-12m)."
            else
                echo "[100% READY] OMR stopped; SSH 22 & 65222 verified; NO auto-reboot."
                echo "Run 'sudo reboot' to install Debian 13, or Option 4 to revert."
            fi
            break
        elif [ "$st" = "FAILED" ]; then
            echo "[FAILED] Current OS & SSH (ports 22 & 65222) kept safe; NO reboot triggered."
            [ -s "$E" ] && echo "Last Error: $(cat "$E")"
            echo "Check $L or use Option 4 to revert."
            break
        elif [ "$st" = "STOPPED" ]; then
            echo "[STOPPED] Use Option 4 to revert & restore OMR."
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
    read -rp "Press Enter..."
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

sp(){
    echo "${1}|${2}" > "${P}.tmp" && mv "${P}.tmp" "$P"
    echo "[$(date '+%F %T')] [${1}%] ${2}"
}

dbg(){ echo "[$(date '+%F %T')] [AUTO-DEBUG] $*"; }
fix(){ echo "[$(date '+%F %T')] [AUTO-FIX]   $*"; }

emergency_ssh_guard(){
    set +e
    trap - ERR
    echo "[$(date '+%F %T')] [AUTO-HEAL] Protecting live SSH (22 & 65222) and disarming incomplete boot files..."
    rm -rf /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* 2>/dev/null || true
    if [ -f "$B/grub/custom.cfg" ]; then
        cp -a "$B/grub/custom.cfg" /boot/grub/custom.cfg 2>/dev/null || true
    else
        rm -f /boot/grub/custom.cfg 2>/dev/null || true
    fi
    update-grub >/dev/null 2>&1 || grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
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

capture_live_ssh_keys(){
    mkdir -p "$B/ssh"
    local tmp_k="$W/keys.raw.tmp"
    : > "$tmp_k"
    local kf
    for kf in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
        if [ -f "$kf" ]; then
            sed 's/^.*command="echo .*Please login as the user.*sleep [0-9]*;exit [0-9]*"[ ,]*//' "$kf" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || true
        fi
    done
    # Also fetch from Oracle Cloud instance metadata if available
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 2 -H "Authorization: Bearer Oracle" "http://169.254.169.254/opc/v2/instance/metadata/ssh_authorized_keys" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || true
        curl -fsS --max-time 2 "http://169.254.169.254/opc/v1/instance/metadata/ssh_authorized_keys" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$tmp_k" || true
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

    cat > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf << 'SEOF'
Port 22
Port 65222
PubkeyAuthentication yes
PubkeyAcceptedAlgorithms +ssh-rsa
SEOF

    if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
        sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    fi

    if ! sshd -t 2>/dev/null; then
        fix "sshd -t failed; removing PubkeyAcceptedAlgorithms for compatibility."
        sed -i '/^PubkeyAcceptedAlgorithms/d' /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
    fi
    if ! sshd -t 2>/dev/null; then
        fix "sshd -t still failed; enforcing minimal dual-port config."
        printf 'Port 22\nPort 65222\nPubkeyAuthentication yes\n' > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
    fi
    sshd -t

    if systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null; then
        fix "Detected active ssh.socket on host; overriding socket ports 22 & 65222."
        mkdir -p /etc/systemd/system/ssh.socket.d
        cat > /etc/systemd/system/ssh.socket.d/ports-22-65222.conf << 'HSOF'
[Socket]
ListenStream=
ListenStream=22
ListenStream=65222
HSOF
        systemctl daemon-reload 2>/dev/null || true
        systemctl restart ssh.socket 2>/dev/null || true
    fi

    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || systemctl restart ssh 2>/dev/null || true
}

ensure_live_firewall_safe(){
    local fw pt
    for fw in "$IP4" "$IP6"; do
        [ -z "$fw" ] && continue
        "$fw" -P INPUT ACCEPT 2>/dev/null || true
        "$fw" -P OUTPUT ACCEPT 2>/dev/null || true
        "$fw" -D OUTPUT -j ACCEPT 2>/dev/null || true
        "$fw" -I OUTPUT 1 -j ACCEPT 2>/dev/null || true
        "$fw" -D INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
        "$fw" -I INPUT 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
        for pt in 22 65222; do
            "$fw" -D INPUT -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
            "$fw" -I INPUT 1 -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
        done
    done
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        ufw allow 22/tcp >/dev/null 2>&1 || true
        ufw allow 65222/tcp >/dev/null 2>&1 || true
    fi
}

verify_ssh_tcp_ports(){
    local pt ok=0
    for pt in 22 65222; do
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
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a >/dev/null 2>&1 || true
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
    local boot_mb efi_mb
    boot_mb=$(df -Pm /boot 2>/dev/null | awk 'NR==2{print $4}' || echo 200)
    if [ "${boot_mb:-200}" -lt 120 ]; then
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
        # Flush high-priority OMR policy rules if any are hijacking lookup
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

: > "$E"
echo RUNNING > "$S"

sp 2 "Starting Debian 13 ($(uname -m)) staging with Full Auto-Debug (PID $$)"
sp 5 "Detecting firewall, network routes, UEFI Secure Boot & backing up state..."

IP4=$(fw_pick iptables iptables-legacy || true)
IP6=$(fw_pick ip6tables ip6tables-legacy || true)
echo "Firewall backends: IPv4=${IP4:-none} IPv6=${IP6:-none}"

PIF=$(ip route show default 2>/dev/null | awk '/default/{print $5;exit}' || true)
PGW=$(ip route show default 2>/dev/null | awk '/default/{print $3;exit}' || true)
if [ -z "$PIF" ]; then
    PIF=$(ip -o link show up 2>/dev/null | awk -F': ' '$2!="lo"{print $2; exit}' | cut -d'@' -f1 || true)
fi

if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
    dbg "NOTICE: UEFI Secure Boot appears ENABLED. Ensure OCI Shielded Secure Boot allows Debian EFI or disable if boot stalls."
fi

mkdir -p "$B/ssh" "$B/grub"
printf 'IP4_BIN=%q\nIP6_BIN=%q\nPIF=%q\nPGW=%q\n' "$IP4" "$IP6" "$PIF" "$PGW" > "$B/fw.env"

if [ ! -f "$B/.ok" ]; then
    cp -a /etc/ssh/sshd_config "$B/ssh/sshd_config"
    if [ -d /etc/ssh/sshd_config.d ]; then cp -a /etc/ssh/sshd_config.d "$B/ssh/sshd_config.d"; fi
    if [ -f /root/.ssh/authorized_keys ]; then cp -a /root/.ssh/authorized_keys "$B/ssh/root_authorized_keys"; fi
    if [ -f /etc/default/grub ]; then cp -a /etc/default/grub "$B/grub/grub"; fi
    if [ -d /etc/default/grub.d ]; then cp -a /etc/default/grub.d "$B/grub/grub.d"; fi
    if [ -d /etc/grub.d ]; then cp -a /etc/grub.d "$B/grub/grub.d_scripts"; fi
    if [ -f /boot/grub/custom.cfg ]; then cp -a /boot/grub/custom.cfg "$B/grub/custom.cfg"; fi
    if [ -e /etc/resolv.conf ]; then cp -P /etc/resolv.conf "$B/resolv.conf" 2>/dev/null || true; fi
    ip route show > "$B/routes.orig" 2>/dev/null || true
    ip rule show > "$B/iprules.orig" 2>/dev/null || true
    if mountpoint -q /boot/efi 2>/dev/null; then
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

sp 24 "Clearing Shorewall and locking SSH firewall rules..."
touch "$B/omr_svc" "$B/omr_tmr"
for sw in shorewall shorewall6; do
    if command -v "$sw" >/dev/null 2>&1; then
        if systemctl is-active --quiet "$sw" 2>/dev/null; then echo "${sw}.service" >> "$B/omr_svc"; fi
        "$sw" clear >/dev/null 2>&1 || true
    fi
done
ensure_live_firewall_safe

sp 28 "Stopping OpenMPTCProuter timers, services, tunnels & checking default route..."
RX='^(omr|openmptcprouter|shadowsocks|ss-server|glorytun|mlvpn|dsvpn|openvpn|wg-quick|v2ray|xray|6tunnel|tayga|tinyproxy|iperf3|unbound|fail2ban)'
while IFS= read -r u; do
    if [ -n "$u" ]; then echo "$u" >> "$B/omr_tmr"; echo "Stopping $u"; systemctl stop "$u" 2>/dev/null || true; fi
done < <(systemctl list-units --type=timer --state=active --no-legend 2>/dev/null | awk '{print $1}' | grep -Ei "$RX" || true)
while IFS= read -r u; do
    if [ -n "$u" ]; then echo "$u" >> "$B/omr_svc"; echo "Stopping $u"; systemctl stop "$u" 2>/dev/null || true; fi
done < <(systemctl list-units --type=service --state=active,activating --no-legend 2>/dev/null | awk '{print $1}' | grep -Ei "$RX" || true)
sort -u "$B/omr_svc" -o "$B/omr_svc"
sort -u "$B/omr_tmr" -o "$B/omr_tmr"

while IFS= read -r nif; do
    if [ -n "$nif" ] && [ "$nif" != "$PIF" ]; then echo "Down $nif"; ip link set "$nif" down 2>/dev/null || true; fi
done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -E '^(tun|gt|mlvpn|dsvpn|wg|omr|gre|sit)[0-9a-zA-Z_-]*$' || true)

auto_recover_route_after_omr
auto_fix_dns_and_time
verify_ssh_tcp_ports || dbg "WARN: One local SSH port probe failed; check sshd."
sp 34 "OpenMPTCProuter stopped safely; route, SSH & DNS active."

sp 37 "Checking prerequisites, APT locks & /boot space..."
export DEBIAN_FRONTEND=noninteractive
auto_fix_apt_locks
auto_fix_boot_space
NP=()
for cp in curl:curl cpio:cpio gzip:gzip xz:xz-utils tar:tar python3:python3 fuser:psmisc openssl:openssl; do
    if ! command -v "${cp%%:*}" >/dev/null 2>&1; then NP+=("${cp##*:}"); fi
done
if [ "${#NP[@]}" -gt 0 ]; then
    apt-get update -qq || true
    if ! apt-get install -y -qq "${NP[@]}"; then
        fix "Retrying prerequisite install after dpkg --configure -a and -f install..."
        auto_fix_apt_locks
        apt-get install -f -y -qq || true
        apt-get install -y -qq "${NP[@]}"
    fi
fi

sp 42 "Archiving captured SSH public keys, server host keys & existing users..."
TK="$W/keys.pub"
: > "$TK"
if [ -s "$CAPTURED_KEYS" ]; then
    cp -f "$CAPTURED_KEYS" "$TK"
fi
for kf in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    if [ -f "$kf" ]; then
        sed 's/^.*command="echo .*Please login as the user.*sleep [0-9]*;exit [0-9]*"[ ,]*//' "$kf" 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' >> "$TK" || true
    fi
done
awk 'NF && !seen[$0]++' "$TK" > "${TK}.tmp" && mv "${TK}.tmp" "$TK"
chmod 600 "$TK"
cp -f "$TK" "$CAPTURED_KEYS" && chmod 600 "$CAPTURED_KEYS"
KB64=""
if [ -s "$TK" ]; then
    KB64=$(base64 -w0 "$TK")
fi

# Generate SHA-512 crypt hash so plaintext password is NEVER embedded into persistent scripts
PASS_HASH=""
if command -v openssl >/dev/null 2>&1; then
    PASS_HASH=$(printf '%s\n' "$TARGET_PASS" | openssl passwd -6 -stdin 2>/dev/null || true)
fi
if [ -z "$PASS_HASH" ]; then
    PASS_HASH=$(python3 -c 'import crypt,sys; print(crypt.crypt(sys.stdin.read().rstrip("\n"), crypt.mksalt(crypt.METHOD_SHA512)))' <<< "$TARGET_PASS" 2>/dev/null || true)
fi
[ -z "$PASS_HASH" ] && fail_now "Could not generate SHA-512 password hash."
PHB64=$(printf '%s' "$PASS_HASH" | base64 -w0)

HB64=""
if compgen -G "/etc/ssh/ssh_host_*" >/dev/null; then
    HB64=$( (cd /etc/ssh && tar -czf - ssh_host_*) | base64 -w0 )
fi

# Archive all existing non-system users (e.g., ubuntu) so they survive into Debian 13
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

sp 50 "Building Debian 13 dual-SSH guard, wildcard network & first-boot optimizer..."
{
echo '#!/usr/bin/env bash'
echo 'set -u'
printf 'TARGET_USER=%q\nPASS_HASH_B64=%q\nKEYS_B64=%q\nHOSTKEYS_B64=%q\nEXTRA_USERS_B64=%q\n' \
    "$TARGET_USER" "$PHB64" "$KB64" "$HB64" "$EUB64"
cat << 'BEOF'
mkdir -p /run/sshd /etc/ssh/sshd_config.d /root/.ssh /etc/systemd/system-generators
chmod 700 /root /root/.ssh 2>/dev/null || chmod 700 /root/.ssh
chmod 440 /etc/sudoers.d/* 2>/dev/null || true
ln -sf /dev/null /etc/systemd/system-generators/systemd-ssh-generator 2>/dev/null || true

if [ ! -f /var/lib/debian13-sources.verified ]; then
cat > /etc/apt/sources.list << 'AEOF'
deb http://deb.debian.org/debian trixie main contrib non-free non-free-firmware
deb http://deb.debian.org/debian trixie-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security trixie-security main contrib non-free non-free-firmware
AEOF
rm -f /etc/apt/sources.list.d/debian13-verified
mkdir -p /var/lib
touch /var/lib/debian13-sources.verified
fi

# Wildcard OCI DHCP fallback network config (protects against ens3 vs enp0s3 vs eth0 rename)
mkdir -p /etc/systemd/network /etc/systemd/resolved.conf.d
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
cat > /etc/systemd/resolved.conf.d/10-fallback-dns.conf << 'RSEOF'
[Resolve]
FallbackDNS=1.1.1.1 8.8.8.8 9.9.9.9
RSEOF
systemctl enable systemd-networkd.service 2>/dev/null || true
systemctl enable systemd-resolved.service 2>/dev/null || true

if [ -n "$HOSTKEYS_B64" ] && [ ! -f /etc/ssh/.hostkeys-restored ]; then
    rm -f /etc/ssh/ssh_host_*
    printf '%s' "$HOSTKEYS_B64" | base64 -d | tar -xzf - -C /etc/ssh 2>/dev/null || true
    chown root:root /etc/ssh/ssh_host_* 2>/dev/null || true
    chmod 600 /etc/ssh/ssh_host_*_key 2>/dev/null || true
    chmod 644 /etc/ssh/ssh_host_*.pub 2>/dev/null || true
    touch /etc/ssh/.hostkeys-restored
fi

# Apply SHA-512 password hash safely (no plaintext stored)
RP_HASH=$(printf '%s' "$PASS_HASH_B64" | base64 -d)
if [ -n "$RP_HASH" ]; then
    printf 'root:%s\n' "$RP_HASH" | chpasswd -e 2>/dev/null || true
    if [ "$TARGET_USER" != "root" ] && id "$TARGET_USER" >/dev/null 2>&1; then
        printf '%s:%s\n' "$TARGET_USER" "$RP_HASH" | chpasswd -e 2>/dev/null || true
    fi
fi

# Recreate preserved non-system users (e.g., ubuntu) + sudo + SSH keys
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

cat > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf << 'DSOF'
Port 22
Port 65222
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
PubkeyAcceptedAlgorithms +ssh-rsa
DSOF
sed -i -E 's/^[[:space:]]*Port[[:space:]]+/#Port /g' /etc/ssh/sshd_config
if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi
if ! sshd -t 2>/dev/null; then
    sed -i '/^PubkeyAcceptedAlgorithms/d' /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
fi
if ! sshd -t 2>/dev/null; then
    printf 'Port 22\nPort 65222\nPermitRootLogin yes\nPasswordAuthentication yes\nPubkeyAuthentication yes\n' > /etc/ssh/sshd_config.d/00-dual-ssh-ports.conf
fi

mkdir -p /etc/systemd/system/ssh.socket.d
cat > /etc/systemd/system/ssh.socket.d/override.conf << 'SSOF'
[Socket]
ListenStream=
ListenStream=22
ListenStream=65222
SSOF

# Persistent nftables rules allowing 22 & 65222 across every reboot
if command -v nft >/dev/null 2>&1; then
cat > /etc/nftables.conf << 'NFEOF'
#!/usr/sbin/nft -f
flush ruleset
table inet filter {
    chain input {
        type filter hook input priority filter; policy accept;
        iif lo accept
        ct state established,related accept
        tcp dport { 22, 65222 } accept
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
    chain output {
        type filter hook output priority filter; policy accept;
    }
}
NFEOF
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
    if ! ss -tln 2>/dev/null | grep -qE ':22\b' || ! ss -tln 2>/dev/null | grep -qE ':65222\b'; then
        if sshd -t 2>/dev/null; then
            systemctl restart --no-block ssh 2>/dev/null || systemctl restart --no-block sshd 2>/dev/null || true
        fi
    fi
    for fwg in "iptables iptables-legacy" "ip6tables ip6tables-legacy"; do
        for fw in $fwg; do
            if command -v "$fw" >/dev/null 2>&1 && "$fw" -L -n >/dev/null 2>&1; then
                for pt in 22 65222; do
                    "$fw" -D INPUT -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
                    "$fw" -I INPUT 1 -p tcp --dport "$pt" -j ACCEPT 2>/dev/null || true
                done
                break
            fi
        done
    done
    if command -v ufw >/dev/null 2>&1; then
        ufw allow 22/tcp >/dev/null 2>&1 || true
        ufw allow 65222/tcp >/dev/null 2>&1 || true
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
    printf 'DEB_ARCH=%q\nSERIAL_DEV=%q\nSERIAL_CON=%q\n' "$DEB_ARCH" "$SERIAL_DEV" "$SERIAL_CON"
} >> "$W/debian13-firstboot-optimize.sh"
cat >> "$W/debian13-firstboot-optimize.sh" << 'OEOF2'

# Silence systemd-ssh-generator AF_VSOCK console/dmesg errors cleanly & fix sudoers permissions
mkdir -p /etc/systemd/system-generators
ln -sf /dev/null /etc/systemd/system-generators/systemd-ssh-generator 2>/dev/null || true
systemctl mask sshd-vsock.socket sshd-unix-local.socket 2>/dev/null || true
chmod 440 /etc/sudoers.d/* 2>/dev/null || true

# Prefer IPv4 in getaddrinfo when no global IPv6 default route exists (prevents wget/apt IPv6 hangs)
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
PKGS=(curl wget git htop btop nano vim tmux screen unzip zip tar jq net-tools dnsutils iproute2 iputils-ping mtr-tiny lsof rsync ca-certificates gnupg lsb-release sudo bash-completion chrony fail2ban python3-systemd unattended-upgrades apt-listchanges nftables irqbalance)
if ! apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${PKGS[@]}"; then
    lg "Batch install hit an issue; installing packages individually..."
    for p in "${PKGS[@]}"; do
        apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$p" || lg "WARN: skipped $p"
    done
fi

lg "Applying BBR, kernel network tuning, ulimits & OCI serial console..."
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
vm.swappiness = 10
fs.file-max = 1048576
SYOF
sysctl --system >/dev/null 2>&1 || true

mkdir -p /etc/security/limits.d
cat > /etc/security/limits.d/99-vps-limits.conf << 'LMEOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
LMEOF

# Auto-create 2G swapfile if total RAM < 4GB, no active swap, and >= 8GB disk free
ram_mb=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 4096)
disk_gb=$(df -BG / 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}' || echo 0)
if [ "${ram_mb:-4096}" -lt 4096 ] && [ -z "$(swapon --show --noheadings 2>/dev/null)" ] && [ "${disk_gb:-0}" -ge 8 ] && [ ! -f /swapfile ]; then
    lg "Low RAM (${ram_mb}MB) detected; creating 2G swapfile..."
    fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile >/dev/null 2>&1 || true
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

if [ -f /etc/default/grub ]; then
    if ! grep -q "${SERIAL_DEV}" /etc/default/grub; then
        sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"${SERIAL_CON}\"|" /etc/default/grub || true
        update-grub >/dev/null 2>&1 || true
    fi
fi

mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-vps-size.conf << 'JROF'
[Journal]
SystemMaxUse=200M
MaxRetentionSec=14day
JROF
systemctl restart systemd-journald 2>/dev/null || true
systemctl enable --now chrony 2>/dev/null || true
systemctl enable --now fstrim.timer 2>/dev/null || true
systemctl enable --now irqbalance 2>/dev/null || true

cat > /etc/apt/apt.conf.d/20auto-upgrades << 'UAOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
UAOF
cat > /etc/apt/apt.conf.d/52-no-auto-reboot << 'NROF'
Unattended-Upgrade::Automatic-Reboot "false";
NROF

if command -v fail2ban-server >/dev/null 2>&1; then
cat > /etc/fail2ban/jail.local << 'F2OF'
[DEFAULT]
backend = systemd
bantime = 1h
findtime = 10m
maxretry = 10
[sshd]
enabled = true
port = 22,65222
F2OF
systemctl enable --now fail2ban 2>/dev/null || true
fi

apt-get autoremove -y >/dev/null 2>&1 || true
apt-get autoclean -y >/dev/null 2>&1 || true
/usr/local/sbin/ensure-dual-ssh.sh || true

{
    echo "=========================================="
    echo " Debian 13 (Trixie) ${DEB_ARCH} - Ready"
    echo "=========================================="
    grep -E '^(PRETTY_NAME|VERSION)=' /etc/os-release 2>/dev/null || true
    echo "Kernel : $(uname -r) ($(uname -m))"
    echo "TCP CC : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    echo "Swap   : $(swapon --show --noheadings --bytes 2>/dev/null | awk '{printf "%.1fG ", $3/1073741824}' || echo none)"
    echo "SSH    : $(ss -tln 2>/dev/null | awk '{print $4}' | grep -E ':(22|65222)$' | tr '\n' ' ')"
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
sp 60 "Payloads, wildcard network & initrd injector ready."

sp 64 "Downloading & checking bohanyang/debi flags..."
for try in 1 2 3; do
    if curl -fsSL --retry 3 --retry-delay 2 "https://raw.githubusercontent.com/bohanyang/debi/master/debi.sh" -o "$W/debi.sh"; then
        if [ -s "$W/debi.sh" ] && bash -n "$W/debi.sh" 2>/dev/null; then
            break
        fi
    fi
    fix "debi.sh fetch/syntax attempt $try failed; retrying..."
    auto_fix_dns_and_time
    sleep 2
done
chmod +x "$W/debi.sh"
if [ ! -s "$W/debi.sh" ] || ! bash -n "$W/debi.sh" 2>/dev/null; then
    fail_now "debi.sh download or syntax check failed."
fi

# Auto-detect architecture fallback if unset
if [ -z "${DEB_ARCH:-}" ]; then
    case "$(uname -m)" in
        aarch64|arm64) DEB_ARCH="arm64"; SERIAL_DEV="ttyAMA0"; SERIAL_CON="console=ttyAMA0,115200 console=tty0" ;;
        x86_64|amd64)  DEB_ARCH="amd64"; SERIAL_DEV="ttyS0";   SERIAL_CON="console=ttyS0,115200 console=tty0" ;;
        *) fail_now "Unsupported architecture: $(uname -m)" ;;
    esac
fi

# Dynamically check supported debi.sh flags
DA_COMMON=(--version 13 --architecture "$DEB_ARCH" --user "$TARGET_USER" --password "$TARGET_PASS" --install "openssh-server sudo curl wget ca-certificates iptables ufw nftables")
if grep -q -- '--bbr' "$W/debi.sh"; then DA_COMMON+=(--bbr); fi
DA_CF=("${DA_COMMON[@]}")
if grep -q -- '--cloudflare' "$W/debi.sh"; then DA_CF+=(--cloudflare); fi
sp 70 "debi.sh verified for ${DEB_ARCH} (supported flags checked)."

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
            [ "$pct" -lt 82 ] && pct=82
            stage_msg="Downloading & patching Debian 13 (${DEB_ARCH}) initrd (${mode})..."
        elif echo "$tail_txt" | grep -qiE 'vmlinuz|kernel|linux'; then
            [ "$pct" -lt 78 ] && pct=78
            stage_msg="Downloading Debian 13 (${DEB_ARCH}) netboot kernel (${mode})..."
        elif echo "$tail_txt" | grep -qiE 'grub|update-grub'; then
            [ "$pct" -lt 87 ] && pct=87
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
if ! run_debi_with_progress "Cloudflare mirror" "${DA_CF[@]}"; then
    fix "debi.sh failed with Cloudflare mirror; auto-debugging DNS/APT and retrying with default mirror..."
    auto_fix_dns_and_time
    auto_fix_apt_locks
    rm -rf /boot/debian-* /boot/debi* /etc/default/grub.d/zz-debi.cfg 2>/dev/null || true
    if ! run_debi_with_progress "default Debian mirror" "${DA_COMMON[@]}"; then
        fail_now "debi.sh failed on both Cloudflare and default Debian mirrors."
    fi
fi

# Scrub plaintext password file now that debi.sh no longer needs it
if command -v shred >/dev/null 2>&1; then
    shred -u "$C" 2>/dev/null || rm -f "$C"
else
    rm -f "$C"
fi
unset TARGET_PASS

sp 90 "Debian 13 (${DEB_ARCH}) staged. Verifying kernel, GRUB & initrd payloads..."

# Inject cloud serial console into GRUB config if missing, then validate grub.cfg
if [ -f /etc/default/grub.d/zz-debi.cfg ] && ! grep -q "${SERIAL_DEV}" /etc/default/grub.d/zz-debi.cfg; then
    if grep -q 'GRUB_CMDLINE_LINUX' /etc/default/grub.d/zz-debi.cfg; then
        sed -i "s|GRUB_CMDLINE_LINUX=\"\([^\"]*\)\"|GRUB_CMDLINE_LINUX=\"\1 ${SERIAL_CON}\"|" /etc/default/grub.d/zz-debi.cfg || true
        update-grub >/dev/null 2>&1 || grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
    fi
fi

if [ -f /boot/grub/grub.cfg ] && command -v grub-script-check >/dev/null 2>&1; then
    grub-script-check /boot/grub/grub.cfg || fail_now "/boot/grub/grub.cfg syntax check failed."
fi

# Auto-locate actual Debian Installer kernel & initrd (never match host Ubuntu/OMR kernel)
KERNEL=""
INITRD=""
for gcfg in /boot/grub/custom.cfg /boot/grub/grub.cfg; do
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

# Also ensure serial console is present in custom.cfg if debi.sh placed menuentry there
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

for fn in (lambda b: lzma.decompress(b), lambda b: zlib.decompress(b, 16 + zlib.MAX_WBITS)):
    try:
        chunk = fn(data)
        if chunk:
            open(sys.argv[2], "wb").write(chunk)
            sys.exit(0)
    except Exception:
        pass

while i < n:
    if data[i:i+2] == b"\x1f\x8b":
        try:
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            out.extend(d.decompress(data[i:]))
            u = (n - i) - len(d.unused_data)
            i += u if u > 0 else 2
            continue
        except Exception:
            i += 2
            continue
    if data[i:i+6] == b"\xfd7zXZ\x00":
        try:
            d = lzma.LZMADecompressor()
            out.extend(d.decompress(data[i:]))
            u = (n - i) - len(d.unused_data)
            i += u if u > 0 else 6
            continue
        except Exception:
            i += 6
            continue
    nx_gz = data.find(b"\x1f\x8b", i + 1)
    nx_xz = data.find(b"\xfd7zXZ\x00", i + 1)
    cands = [x for x in (nx_gz, nx_xz) if x >= 0]
    if not cands:
        break
    i = min(cands)

open(sys.argv[2], "wb").write(out)
DEC_EOF
}

decompress_initrd "$INITRD" "$W/.iraw"
[ -s "$W/.iraw" ] || fail_now "Failed to decompress initrd: $INITRD"

KEY_CHECK_NEEDED=0
if [ -n "$KB64" ] && ! grep -aq "$KB64" "$W/.iraw"; then
    KEY_CHECK_NEEDED=1
fi
if [ ! -f "$W/.hook" ] || [ "$KEY_CHECK_NEEDED" -eq 1 ] || ! grep -aq "ensure-dual-ssh.sh" "$W/.iraw" || ! grep -aq "Port 65222" "$W/.iraw" || ! grep -aq "debian13-firstboot-optimize.sh" "$W/.iraw"; then
    fix "Initrd missing injected payloads; applying exact-path multi-stream fallback patch..."
    EXACT_PRESEED=$(cpio -it --quiet < "$W/.iraw" 2>/dev/null | grep -E '(^|/)preseed\.cfg$' | head -n1 || true)
    [ -n "$EXACT_PRESEED" ] || fail_now "preseed.cfg missing in initrd."
    PD="$W/patch"; rm -rf "$PD"; mkdir -p "$PD"
    (cd "$PD" && cpio -idmu --quiet "$EXACT_PRESEED" < "$W/.iraw" 2>/dev/null || true)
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

CPIO_LIST=$(cpio -it --quiet < "$W/.iraw" 2>/dev/null || true)
echo "$CPIO_LIST" | grep -qE '(^|/)preseed\.cfg$' || { rm -f "$W/.iraw"; fail_now "preseed.cfg missing in final cpio TOC."; }
echo "$CPIO_LIST" | grep -qE '(^|/)ensure-dual-ssh\.sh$' || { rm -f "$W/.iraw"; fail_now "ensure-dual-ssh.sh missing in final cpio TOC."; }
echo "$CPIO_LIST" | grep -qE '(^|/)debian13-firstboot-optimize\.sh$' || { rm -f "$W/.iraw"; fail_now "debian13-firstboot-optimize.sh missing in final cpio TOC."; }
if [ -n "$KB64" ]; then
    grep -aq "$KB64" "$W/.iraw" || { rm -f "$W/.iraw"; fail_now "Encoded SSH keys (KEYS_B64) missing in final initrd."; }
fi
grep -aq "Port 65222" "$W/.iraw" || { rm -f "$W/.iraw"; fail_now "Port 65222 missing in final initrd."; }
rm -f "$W/.iraw"
echo "Verified initrd TOC & contents: preseed.cfg + dual-SSH (22 & 65222) + keys + users + optimizer."

sp 96 "Running final TCP port probes on live SSH (22 & 65222)..."
if [ -f /etc/default/grub.d/zz-debi.cfg ]; then cat /etc/default/grub.d/zz-debi.cfg; fi

ensure_live_ssh_safe
ensure_live_firewall_safe
verify_ssh_tcp_ports || fail_now "Live SSH TCP verification failed on port 22 or 65222."
ss -tlnp | grep -E ':(22|65222)\b' || true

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

start_install(){
    local auto_reboot="${1:-0}"
    if runq; then
        echo "Already running in background."
        sleep 1
        mon
        return
    fi
    local a deb_arch serial_dev serial_con u p1 p2 c os_id os_ver
    a=$(uname -m)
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
            read -rp "Press Enter..."
            return
            ;;
    esac
    os_id=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)
    os_ver=$(awk -F= '/^VERSION_ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)

    if [ "$auto_reboot" -eq 1 ]; then
        echo "=== Option 5: Debian 13 Reset and Reinstall OS (Fresh From Scratch) ==="
        echo "Detected Arch: $a -> Debian $deb_arch | Serial: $serial_dev | Auto-Reboot: ON"
        echo "SSH: 22 & 65222 Always Protected + Auto-Captured Keys & Host Keys"
        read -rp "This will RESET & REINSTALL Debian 13 ($deb_arch) from scratch and AUTO-REBOOT. Type YES to continue: " c
        [ "$c" = "YES" ] || return
    else
        echo "=== Option 1: Install Debian 13 ($deb_arch) ==="
        echo "Detected Arch: $a -> Debian $deb_arch | SSH: 22 & 65222 + Auto-Captured Keys | OMR: Auto-Stop"
        if [ "$os_id" = "debian" ] && [ "$os_ver" = "13" ]; then
            echo ""
            echo "[WARNING] This server is ALREADY running Debian 13 (trixie)!"
            echo "          Running Option 1 will WIPE & REINSTALL Debian 13 ($deb_arch) on next reboot."
            read -rp "Type REINSTALL to confirm full wipe, or press Enter to cancel: " c
            [ "$c" = "REINSTALL" ] || return
        fi
    fi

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

    if [ "$auto_reboot" -eq 1 ]; then
        rm -rf /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* "$W" "$B" 2>/dev/null || true
    fi

    umask 077
    mkdir -p "$W" "$B"
    if [ "$auto_reboot" -eq 1 ]; then touch "$W/autoreboot"; else rm -f "$W/autoreboot"; fi
    printf 'TARGET_USER=%q\nTARGET_PASS=%q\nAUTO_REBOOT=%q\nDEB_ARCH=%q\nSERIAL_DEV=%q\nSERIAL_CON=%q\n' \
        "$u" "$p1" "$auto_reboot" "$deb_arch" "$serial_dev" "$serial_con" > "$C"
    chmod 600 "$C"
    mkw
    : > "$L"; : > "$E"
    echo "0|Launching background installer (${deb_arch})..." > "$P"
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
    mon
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
        echo "Stopped."
    else
        echo "No active background installation."
    fi
    ss -tlnp | grep -E ':(22|65222)\b' || true
    read -rp "Press Enter..."
}

opt4(){
    echo "=== Option 4: Revert All Changes & Restore OMR ==="
    if [ ! -f "$B/.ok" ] && ! runq && [ ! -f /etc/default/grub.d/zz-debi.cfg ]; then
        echo "No active migration or backup found in $B. Nothing to revert (system untouched)."
        read -rp "Press Enter..."
        return
    fi
    local c p u IP4_BIN="" IP6_BIN="" PIF="" PGW=""
    read -rp "Proceed with full revert? (y/N): " c
    [[ "$c" =~ ^[Yy]$ ]] || return
    if runq; then
        command -v systemctl >/dev/null 2>&1 && systemctl stop "${UNIT}.service" 2>/dev/null || true
        if [ -f "$I" ]; then
            p=$(cat "$I" 2>/dev/null || true)
            [ -n "$p" ] && { kill -TERM -- -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true; sleep 2; kill -KILL -- -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true; }
        fi
    fi

    rm -rf /etc/default/grub.d/zz-debi.cfg /boot/debian-* /boot/debi* /boot/grub/custom.cfg
    [ -f "$B/grub/grub" ] && cp -a "$B/grub/grub" /etc/default/grub
    [ -d "$B/grub/grub.d" ] && { rm -rf /etc/default/grub.d; cp -a "$B/grub/grub.d" /etc/default/grub.d; }
    [ -d "$B/grub/grub.d_scripts" ] && { rm -rf /etc/grub.d; cp -a "$B/grub/grub.d_scripts" /etc/grub.d; }
    [ -f "$B/grub/custom.cfg" ] && cp -a "$B/grub/custom.cfg" /boot/grub/custom.cfg
    if [ -f "$B/efi.tar.gz" ] && mountpoint -q /boot/efi 2>/dev/null; then
        tar -xzf "$B/efi.tar.gz" -C /boot/efi 2>/dev/null || true
    fi
    update-grub 2>/dev/null || grub-mkconfig -o /boot/grub/grub.cfg 2>/dev/null || true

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

    # Start non-shorewall OMR services first, then timers, then shorewall last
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
    echo "Reverted cleanly. Ubuntu 22.04 & OMR restored."
    ss -tlnp | grep -E ':(22|65222)\b' || true
    read -rp "Press Enter..."
}

while true; do
    clear 2>/dev/null || true
    ST="IDLE"
    [ -f "$S" ] && ST=$(cat "$S" 2>/dev/null || echo "IDLE")
    runq && ST="RUNNING"
    OS_NOW=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || echo "Linux")
    ARCH_NOW=$(uname -m)
    echo "=== Debian 13 VPS Manager (Auto-Detect ARM64 / AMD64) ==="
    echo "OS: $OS_NOW | Arch: $ARCH_NOW | Status: $ST"
    echo "1. Install Debian 13 (Auto arm64/amd64, Live % & Background)"
    echo "2. Stop Installation (Live & Background)"
    echo "3. Connect to Installation Process"
    echo "4. Revert All Changes Made by This Script"
    echo "5. Debian 13 Reset and Reinstall OS (Auto arm64/amd64 + Auto-Reboot)"
    echo "0. Exit Menu (Background Job Keeps Running)"
    read -rp "Select [0-5]: " ch
    case "$ch" in
        1) opt1 ;;
        2) opt2 ;;
        3) mon ;;
        4) opt4 ;;
        5) opt5 ;;
        0) exit 0 ;;
        *) sleep 1 ;;
    esac
done
