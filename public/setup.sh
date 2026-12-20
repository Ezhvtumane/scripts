#!/usr/bin/env bash
set -euo pipefail

# ==== RUNTIME CONFIG ====
#   sudo ./setup.sh <username> <port> [public_key_url] [sshd_conf_url]
#   or set USERNAME, SSH_PORT, PUBLIC_KEY_URL, USERNAME_SSHD_CONF_URL in the environment.
# The URLs are optional and default to the current public repo files.
USERNAME="${1:-${USERNAME:-}}"
SSH_PORT="${2:-${SSH_PORT:-}}"
PUBLIC_KEY_URL="${3:-${PUBLIC_KEY_URL:-https://raw.githubusercontent.com/Ezhvtumane/scripts/refs/heads/main/public/keys}}"
USERNAME_SSHD_CONF_URL="${4:-${USERNAME_SSHD_CONF_URL:-https://raw.githubusercontent.com/Ezhvtumane/scripts/refs/heads/main/public/10-georgy.conf}}"
# ========================

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must be run as root" >&2
    exit 1
fi

if [ -z "$USERNAME" ] || [ -z "$SSH_PORT" ]; then
    echo "ERROR: username and SSH port are required" >&2
    echo "Usage: $0 <username> <port> [public_key_url] [sshd_conf_url]" >&2
    echo "   or set USERNAME, SSH_PORT, PUBLIC_KEY_URL, USERNAME_SSHD_CONF_URL in the environment" >&2
    exit 1
fi

case "$SSH_PORT" in
    ''|*[!0-9]*)
        echo "ERROR: SSH port must be a number" >&2
        exit 1
        ;;
esac
if [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
    echo "ERROR: SSH port must be between 1 and 65535" >&2
    exit 1
fi

for v in PUBLIC_KEY_URL USERNAME_SSHD_CONF_URL; do
    if [ -z "${!v}" ]; then
        echo "ERROR: $v resolved to an empty URL" >&2
        exit 1
    fi
done

export DEBIAN_FRONTEND=noninteractive

# 1. Update and upgrade system
apt-get update
apt-get upgrade -y

# 2. Install Docker repo
apt-get install -y ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

CODENAME=$(. /etc/os-release && echo "${VERSION_CODENAME:-trixie}")
ARCH=$(dpkg --print-architecture)

tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: ${CODENAME}
Components: stable
Architectures: ${ARCH}
Signed-By: /etc/apt/keyrings/docker.asc
EOF

apt-get update

# 3. Install Docker and packages
apt-get install -y docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin htop git vnstat btop nethogs
systemctl enable --now docker
systemctl enable --now vnstat

# 4. Create and activate swap (skip if already configured and active)
SWAPFILE=/swapfile
if grep -q "^${SWAPFILE}[[:space:]]" /etc/fstab; then
    if swapon --show | grep -q "^${SWAPFILE}[[:space:]]"; then
        echo "Swap already configured and active, skipping"
    else
        if [ ! -f "$SWAPFILE" ]; then
            dd if=/dev/zero of="$SWAPFILE" bs=1M count=512 status=none
            mkswap "$SWAPFILE"
        fi
        chmod 600 "$SWAPFILE"
        swapon "$SWAPFILE"
    fi
else
    # Never reformat a swapfile that is already in use.
    if ! swapon --show | grep -q "^${SWAPFILE}[[:space:]]"; then
        if [ ! -f "$SWAPFILE" ]; then
            dd if=/dev/zero of="$SWAPFILE" bs=1M count=512 status=none
            mkswap "$SWAPFILE"
        fi
        chmod 600 "$SWAPFILE"
        swapon "$SWAPFILE" || {
            echo "Existing $SWAPFILE is not a usable swapfile, reformatting"
            mkswap "$SWAPFILE"
            swapon "$SWAPFILE"
        }
    fi
    echo "${SWAPFILE} none swap sw 0 0" >> /etc/fstab
fi

# 5. Create key-only non-root user with Docker access
if ! id -u "$USERNAME" >/dev/null 2>&1; then
    adduser --disabled-password --gecos "" "$USERNAME"
fi

install -d -m 700 -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME/.ssh"
curl -fsSL "$PUBLIC_KEY_URL" -o "/home/$USERNAME/.ssh/authorized_keys"
if ! grep -qE '^(ssh-rsa|ssh-ed25519|ecdsa-sha2|sk-)' "/home/$USERNAME/.ssh/authorized_keys"; then
    echo "ERROR: downloaded file is not a valid SSH public key" >&2
    exit 1
fi
chown "$USERNAME:$USERNAME" "/home/$USERNAME/.ssh/authorized_keys"
chmod 600 "/home/$USERNAME/.ssh/authorized_keys"

usermod -aG docker "$USERNAME"

# 6. SSH server hardening: drop-in, SSH_PORT, disable SFTP
SSHD_MAIN="/etc/ssh/sshd_config"
SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"

if [ ! -f "$SSHD_MAIN" ]; then
    echo "ERROR: $SSHD_MAIN not found" >&2
    exit 1
fi

# Fetch the drop-in first so a failed download cannot leave configs half-modified.
DROPIN_TMP=$(mktemp)
trap 'rm -f "$DROPIN_TMP"' EXIT
curl -fsSL "$USERNAME_SSHD_CONF_URL" -o "$DROPIN_TMP"

# Backup everything before modifying hoster-managed configs
BACKUP_DIR="/root/sshd-config-backup-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"
cp -a "$SSHD_MAIN" "$BACKUP_DIR/sshd_config"
if [ -d "$SSHD_DROPIN_DIR" ]; then
    cp -a "$SSHD_DROPIN_DIR" "$BACKUP_DIR/"
fi
echo "Backup of SSH configs created in $BACKUP_DIR"

if [ -d "$SSHD_DROPIN_DIR" ]; then
    echo "Drop-in directory already exists: $SSHD_DROPIN_DIR"
else
    echo "Creating drop-in directory: $SSHD_DROPIN_DIR"
    install -d -m 755 "$SSHD_DROPIN_DIR"
fi

DROPIN_PATTERN="^[[:space:]]*Include[[:space:]]+${SSHD_DROPIN_DIR//./\\.}/"
if grep -qE "$DROPIN_PATTERN" "$SSHD_MAIN"; then
    echo "Include for $SSHD_DROPIN_DIR already present in $SSHD_MAIN"
else
    echo "Adding Include for $SSHD_DROPIN_DIR to $SSHD_MAIN"
    sed -i "1i Include ${SSHD_DROPIN_DIR}/*.conf" "$SSHD_MAIN"
fi

USERNAME_CONF="${SSHD_DROPIN_DIR}/10-${USERNAME}.conf"
install -m 644 "$DROPIN_TMP" "$USERNAME_CONF"
rm -f "$DROPIN_TMP"

# Port directives are additive in OpenSSH, so disable every existing one
# (including the hoster's Port 22) before declaring our single port.
# Also remove all Subsystem directives so no SFTP subsystem is registered.
shopt -s nullglob
for conf in "$SSHD_MAIN" "$SSHD_DROPIN_DIR"/*.conf; do
    sed -i -E '/^[[:space:]]*(Port|Subsystem)[[:space:]]+/s/^/#/' "$conf"
done
shopt -u nullglob

# Prepend so the directive sits outside any Match block in the downloaded file.
sed -i "1i Port ${SSH_PORT}" "$USERNAME_CONF"
chmod 644 "$USERNAME_CONF"

# Open the new port in UFW before sshd switches to it; remove the old SSH rule.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow "${SSH_PORT}/tcp"
    ufw delete allow 22/tcp 2>/dev/null || true
    ufw delete allow OpenSSH 2>/dev/null || true
    echo "UFW: allowed ${SSH_PORT}/tcp and removed default SSH (22) rules"
else
    echo "UFW not active/installed — open TCP ${SSH_PORT} in the hoster firewall separately"
fi

sshd -t
systemctl reload ssh

# Hard assertions on effective config
effective_ports=$(sshd -T | grep -i '^port ' || true)
if [ "$effective_ports" != "port ${SSH_PORT}" ]; then
    echo "ERROR: expected only 'port ${SSH_PORT}', got: ${effective_ports:-<none>}" >&2
    exit 1
fi

effective_subsystems=$(sshd -T | grep -i '^subsystem ' || true)
if [ -n "$effective_subsystems" ]; then
    echo "ERROR: SFTP subsystem still active: ${effective_subsystems}" >&2
    exit 1
fi

passwordauth=$(sshd -T | grep -i '^passwordauthentication ' | tail -1 || true)
if [ "$passwordauth" != "passwordauthentication no" ]; then
    echo "ERROR: password authentication still enabled: ${passwordauth:-<none>}" >&2
    exit 1
fi

kbdinteractive=$(sshd -T | grep -i '^kbdinteractiveauthentication ' | tail -1 || true)
if [ "$kbdinteractive" != "kbdinteractiveauthentication no" ]; then
    echo "ERROR: keyboard-interactive authentication still enabled: ${kbdinteractive:-<none>}" >&2
    exit 1
fi

permitroot=$(sshd -T | grep -i '^permitrootlogin ' | tail -1 || true)
if [ "$permitroot" != "permitrootlogin no" ]; then
    echo "ERROR: root login still enabled: ${permitroot:-<none>}" >&2
    exit 1
fi

pubkeyauth=$(sshd -T | grep -i '^pubkeyauthentication ' | tail -1 || true)
if [ "$pubkeyauth" != "pubkeyauthentication yes" ]; then
    echo "ERROR: public key authentication disabled: ${pubkeyauth:-<none>}" >&2
    exit 1
fi

echo "sshd effective config OK: ${effective_ports}, password/kbd-interactive auth disabled, root login disabled, pubkey auth enabled, no subsystems."

# 7. Verify Docker access before reboot
su - "$USERNAME" -c 'docker run --rm hello-world'

# 8. Manual firewall check before reboot
echo
echo "All checks passed. Before rebooting:"
echo "  - Open TCP ${SSH_PORT} in the hoster firewall / security group."
echo "  - Test login from another machine: ssh -p ${SSH_PORT} ${USERNAME}@<server-ip>"
read -r -p "Press Enter to reboot, or Ctrl-C to abort: " _

# 9. Reboot
reboot
