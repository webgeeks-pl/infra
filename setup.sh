#!/usr/bin/env bash
# Webgeeks VPS setup: Vikunja + n8n + Postgres + Caddy on an Oracle A1 instance.
# Follows the "Webgeeks VPS: Vikunja + n8n secure setup" doc, Steps 0B-9.
#
# Usage (on the VM, from a clone of this repo):
#   sudo ./setup.sh                    # run every stage (safe to re-run)
#   sudo ./setup.sh --only docker,stack
#   sudo ./setup.sh --start            # also start the containers at the end
#   sudo ./setup.sh --unlock-n8n       # after creating the n8n owner: open n8n to everyone
#
# Every stage checks before it changes anything, so re-running is harmless.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ALL_STAGES="preflight packages users ssh firewall docker keepalive stack backup"
STAGES="$ALL_STAGES"
START=false
UNLOCK=false
ADMIN_IP=""

# ---------- output helpers ----------
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; D=$'\e[2m'; N=$'\e[0m'
else B=""; G=""; Y=""; R=""; D=""; N=""; fi
TODO=()
stage() { echo; echo "${B}== $* ==${N}"; }
ok()    { echo "  ${G}✓${N} $*"; }
skip()  { echo "  ${D}• $* (already done)${N}"; }
warn()  { echo "  ${Y}! $*${N}"; }
todo()  { TODO+=("$*"); warn "TODO: $*"; }
die()   { echo "${R}✗ $*${N}" >&2; exit 1; }

# ---------- arguments ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --only)  [[ $# -ge 2 ]] || die "--only needs a list, e.g. --only docker,stack"
             STAGES="preflight ${2//,/ }"; shift 2 ;;
    --start) START=true; shift ;;
    --admin-ip) [[ $# -ge 2 ]] || die "--admin-ip needs an IP"; ADMIN_IP="$2"; shift 2 ;;
    --unlock-n8n) UNLOCK=true; STAGES="preflight"; shift ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

# ---------- config ----------
[[ -f "$REPO_DIR/setup.conf" ]] || die "Missing setup.conf. Copy setup.conf.example to setup.conf and edit it."
# shellcheck source=setup.conf.example
source "$REPO_DIR/setup.conf"
: "${ADMIN_USERS:?set in setup.conf}" "${TIMEZONE:?}" "${VIKUNJA_DOMAIN:?}" "${N8N_DOMAIN:?}" \
  "${ACME_EMAIL:?}" "${VIKUNJA_VERSION:?}" "${N8N_VERSION:?}" "${POSTGRES_VERSION:?}"
STACK_DIR="${STACK_DIR:-/opt/stack}"
BACKUP_CRON="${BACKUP_CRON:-30 3 * * *}"
KEEPALIVE_CMD="${KEEPALIVE_CMD:-}"
KEEPALIVE_USER="${KEEPALIVE_USER:-nobody}"
ENV_FILE="$STACK_DIR/.env"

# ---------- small helpers ----------
# Write a file only if its content changed. Returns 0 if written, 1 if unchanged.
write_if_changed() {
  local path="$1" mode="$2" tmp
  tmp="$(mktemp)"; cat > "$tmp"
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then rm -f "$tmp"; return 1; fi
  install -m "$mode" "$tmp" "$path"; rm -f "$tmp"; return 0
}

# Set KEY=value in the stack .env (replace the line if present, append otherwise).
set_env() {
  local key="$1" value="$2"
  if grep -q "^${key}=" "$ENV_FILE"; then
    local esc; esc="$(printf '%s' "$value" | sed 's/[\/&|]/\\&/g')"
    sed -i "s|^${key}=.*|${key}=${esc}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
  fi
}

# Generate a secret only if it isn't in .env yet. Never regenerate: Postgres and
# n8n keep using the first value, and changing it breaks them.
ensure_secret() {
  local key="$1"
  if grep -q "^${key}=." "$ENV_FILE"; then skip "$key"; else
    set_env "$key" "$(openssl rand -hex 32)"; ok "generated $key"; NEW_SECRETS=true
  fi
}

# ---------- stages ----------
stage_preflight() {
  stage "Preflight"
  [[ $EUID -eq 0 ]] || die "Run as root: sudo ./setup.sh"
  # shellcheck source=/dev/null
  . /etc/os-release
  [[ "$ID" == "ubuntu" ]] || die "This script targets Ubuntu (found: $ID)."
  ok "Ubuntu $VERSION_ID on $(uname -m)"
  [[ "$(uname -m)" == "aarch64" ]] || warn "Not an ARM (aarch64) machine. Fine, but not the Oracle A1 setup the doc assumes."
  for u in $ADMIN_USERS; do
    [[ -s "$REPO_DIR/keys/$u.pub" ]] || die "Missing SSH key keys/$u.pub for user $u. Without it this user would be locked out."
  done
  ok "SSH keys present for: $ADMIN_USERS"
}

stage_packages() {
  stage "System packages, timezone, automatic updates"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get -y -qq full-upgrade
  apt-get -y -qq install ca-certificates curl gnupg openssl rsync fail2ban \
    unattended-upgrades netfilter-persistent iptables-persistent dnsutils >/dev/null
  ok "packages installed / up to date"

  if [[ "$(timedatectl show -p Timezone --value)" == "$TIMEZONE" ]]; then skip "timezone $TIMEZONE"
  else timedatectl set-timezone "$TIMEZONE"; ok "timezone set to $TIMEZONE"; fi

  if write_if_changed /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  then ok "unattended security upgrades enabled"; else skip "unattended upgrades"; fi

  systemctl enable --now fail2ban >/dev/null 2>&1
  ok "fail2ban running (protects sshd by default)"

  [[ -f /var/run/reboot-required ]] && todo "A reboot is required after upgrades: sudo reboot (then re-run this script)"
  return 0
}

stage_users() {
  stage "Admin users and SSH keys"
  getent group stack >/dev/null || { groupadd stack; ok "created group stack"; }
  for u in $ADMIN_USERS; do
    if id "$u" >/dev/null 2>&1; then skip "user $u exists"
    else adduser --disabled-password --gecos "" "$u" >/dev/null; ok "created user $u"; fi
    usermod -aG sudo,stack "$u"
    # Passwordless sudo: these users have no password (key-only login), so a
    # password prompt would lock them out of sudo. SSH keys are the protection.
    if write_if_changed "/etc/sudoers.d/90-$u" 0440 <<<"$u ALL=(ALL) NOPASSWD:ALL"; then
      visudo -cf "/etc/sudoers.d/90-$u" >/dev/null || { rm -f "/etc/sudoers.d/90-$u"; die "sudoers check failed for $u"; }
      ok "sudo for $u"
    else skip "sudo for $u"; fi
    install -d -m 700 -o "$u" -g "$u" "/home/$u/.ssh"
    if write_if_changed "/home/$u/.ssh/authorized_keys" 0600 < "$REPO_DIR/keys/$u.pub"; then
      chown "$u:$u" "/home/$u/.ssh/authorized_keys"; ok "installed SSH key for $u"
    else skip "SSH key for $u"; fi
  done
}

stage_ssh() {
  stage "SSH hardening"
  local conf=/etc/ssh/sshd_config.d/99-hardening.conf
  if write_if_changed "$conf" 0644 <<EOF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
AllowUsers $ADMIN_USERS
EOF
  then
    if sshd -t; then
      systemctl reload ssh
      ok "SSH locked down: keys only, no root, only: $ADMIN_USERS"
      todo "Test 'ssh <user>@<ip>' from a NEW terminal before closing this session. The 'ubuntu' user can no longer log in."
    else
      rm -f "$conf"; die "sshd config test failed; removed $conf, nothing changed."
    fi
  else skip "SSH hardening"; fi
}

stage_firewall() {
  stage "Firewall (Oracle iptables rules, no UFW)"
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    warn "UFW is active. On Oracle images it conflicts with the built-in iptables rules; consider 'ufw disable'."
  fi
  # Two places per rule: the live ruleset (works now) and Oracle's saved file
  # /etc/iptables/rules.v4 (survives reboot). We edit the file directly instead of
  # 'netfilter-persistent save', which would also capture Docker's own chains
  # once Docker is installed and break things on the next boot.
  local rules=/etc/iptables/rules.v4 proto port reject_line line
  [[ -f "$rules" ]] || die "$rules not found. Is this a stock Oracle Ubuntu image?"
  for rule in tcp:80 tcp:443 udp:443; do
    proto="${rule%%:*}"; port="${rule##*:}"
    # Live ruleset: insert above the final REJECT rule, otherwise the REJECT wins.
    if iptables -C INPUT -p "$proto" -m state --state NEW -m "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
      skip "live: allow $proto/$port"
    else
      reject_line="$(iptables -L INPUT --line-numbers -n | awk '$2=="REJECT"{print $1; exit}')"
      if [[ -n "$reject_line" ]]; then
        iptables -I INPUT "$reject_line" -p "$proto" -m state --state NEW -m "$proto" --dport "$port" -j ACCEPT
      else
        iptables -A INPUT -p "$proto" -m state --state NEW -m "$proto" --dport "$port" -j ACCEPT
        warn "no REJECT rule in the live INPUT chain; appended instead"
      fi
      ok "live: allow $proto/$port"
    fi
    # Saved file: same rule, placed before the first INPUT REJECT line.
    line="-A INPUT -p $proto -m state --state NEW -m $proto --dport $port -j ACCEPT"
    if grep -qxF -- "$line" "$rules"; then
      skip "saved: allow $proto/$port"
    elif grep -q '^-A INPUT .*-j REJECT' "$rules"; then
      cp -n "$rules" "$rules.orig"   # one-time backup of Oracle's original file
      sed -i "0,/^-A INPUT .*-j REJECT/s//${line//\//\\/}\n&/" "$rules"
      ok "saved: allow $proto/$port"
    else
      die "No '-A INPUT ... -j REJECT' line in $rules; add the rule by hand: $line"
    fi
  done
  todo "In the Oracle console, the subnet's Security List must allow TCP 80, TCP 443 (and UDP 443) from 0.0.0.0/0 (Step 0A)."
}

stage_docker() {
  stage "Docker Engine + Compose (official repository)"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    skip "docker $(docker --version | awk '{print $3}' | tr -d ,)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck source=/dev/null
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get -y -qq install docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin >/dev/null
    systemctl enable --now docker >/dev/null 2>&1
    ok "docker installed: $(docker --version)"
  fi
  for u in $ADMIN_USERS; do
    if id -nG "$u" | grep -qw docker; then skip "$u in docker group"
    else usermod -aG docker "$u"; ok "$u added to docker group (log out/in to apply)"; fi
  done
}

stage_keepalive() {
  stage "Idle-reclamation prevention (Step 0B)"
  if [[ -z "$KEEPALIVE_CMD" ]]; then
    todo "KEEPALIVE_CMD is empty in setup.conf. Install the KOTS idle-prevention script, set KEEPALIVE_CMD, re-run with --only keepalive. Do this in the first week."
    return 0
  fi
  local bin="${KEEPALIVE_CMD%% *}"
  [[ -x "$bin" ]] || { todo "KEEPALIVE_CMD points to '$bin', which doesn't exist or isn't executable. Install the KOTS script there first."; return 0; }
  if write_if_changed /etc/systemd/system/keep-alive.service 0644 <<EOF
[Unit]
Description=Keep OCI Always Free instance from idle reclamation
After=network-online.target

[Service]
ExecStart=$KEEPALIVE_CMD
Restart=always
RestartSec=30
Nice=19
CPUSchedulingPolicy=idle
CPUWeight=1
IOSchedulingClass=idle
MemoryMax=512M
NoNewPrivileges=true
User=$KEEPALIVE_USER

[Install]
WantedBy=multi-user.target
EOF
  then
    systemctl daemon-reload
    systemctl enable keep-alive >/dev/null 2>&1
    systemctl restart keep-alive
    ok "keep-alive service installed and (re)started"
  else
    systemctl enable --now keep-alive >/dev/null 2>&1
    skip "keep-alive service"
  fi
  if systemctl is-active --quiet keep-alive; then ok "keep-alive is running"
  else warn "keep-alive is NOT running: check 'journalctl -u keep-alive'"; fi
}

stage_stack() {
  stage "Stack files and secrets in $STACK_DIR"
  install -d -m 2770 -o root -g stack "$STACK_DIR" "$STACK_DIR/backups"
  # Postgres reads its init script as its own user inside the container, so this
  # folder must be world-readable. It holds no secrets (they come from .env).
  install -d -m 2775 -o root -g stack "$STACK_DIR/postgres-init"
  # Copy repo files; never touch .env, data or backups on the server.
  rsync -a --chown=root:stack --chmod=F0660 \
    "$REPO_DIR/stack/compose.yml" "$REPO_DIR/stack/Caddyfile" "$STACK_DIR/"
  rsync -a --chown=root:stack --chmod=F0750 "$REPO_DIR/stack/backup.sh" "$STACK_DIR/"
  rsync -a --chown=root:stack --chmod=D2775,F0755 "$REPO_DIR/stack/postgres-init/" "$STACK_DIR/postgres-init/"
  ok "compose.yml, Caddyfile, postgres-init, backup.sh copied"

  # Vikunja runs as UID 1000 inside its container.
  install -d -m 0750 -o 1000 -g 1000 "$STACK_DIR/vikunja-files"
  ok "vikunja-files owned by UID 1000"

  # .env: reuse existing, else import from secrets.env (decrypted from team-secrets), else start empty.
  NEW_SECRETS=false
  if [[ -f "$ENV_FILE" ]]; then skip ".env exists, keeping its secrets"
  elif [[ -f "$REPO_DIR/secrets.env" ]]; then
    install -m 0640 -o root -g stack "$REPO_DIR/secrets.env" "$ENV_FILE"; ok "imported secrets.env"
  else
    install -m 0640 -o root -g stack /dev/null "$ENV_FILE"; ok "created empty .env"
  fi
  chown root:stack "$ENV_FILE"; chmod 0640 "$ENV_FILE"

  # Non-secret settings always follow setup.conf (so version bumps flow through).
  set_env TZ "$TIMEZONE"
  set_env VIKUNJA_DOMAIN "$VIKUNJA_DOMAIN"
  set_env N8N_DOMAIN "$N8N_DOMAIN"
  set_env ACME_EMAIL "$ACME_EMAIL"
  set_env VIKUNJA_VERSION "$VIKUNJA_VERSION"
  set_env N8N_VERSION "$N8N_VERSION"
  set_env POSTGRES_VERSION "$POSTGRES_VERSION"
  # Public sign-up stays closed from the very first start; accounts are created
  # from the command line instead (see TODO), so there is no window to abuse.
  set_env VIKUNJA_ENABLE_REGISTRATION false
  ok "settings from setup.conf written to .env"

  for s in POSTGRES_PASSWORD VIKUNJA_DB_PASSWORD N8N_DB_PASSWORD VIKUNJA_SECRET N8N_ENCRYPTION_KEY; do
    ensure_secret "$s"
  done
  if $NEW_SECRETS; then
    todo "New secrets were generated. Copy $ENV_FILE to your laptop and encrypt it into team-secrets (sops -e). Losing N8N_ENCRYPTION_KEY means re-entering every n8n credential."
  fi
  # A decrypted secrets file must not stay lying around in the repo clone.
  if [[ -f "$REPO_DIR/secrets.env" ]]; then
    shred -u "$REPO_DIR/secrets.env"; ok "securely deleted secrets.env from the repo folder"
  fi

  if command -v docker >/dev/null; then
    docker compose -f "$STACK_DIR/compose.yml" --project-directory "$STACK_DIR" config --quiet \
      && ok "compose.yml + .env validate"
  else
    warn "docker not installed yet; skipped compose validation (run the docker stage)"
  fi
}

stage_backup() {
  stage "Backups (restic -> Google Drive via rclone, Step 9)"
  if command -v restic >/dev/null && command -v rclone >/dev/null; then skip "restic and rclone installed"
  else
    DEBIAN_FRONTEND=noninteractive apt-get -y -qq install restic rclone >/dev/null
    ok "restic and rclone installed"
  fi
  restic self-update >/dev/null 2>&1 && ok "restic updated to latest" || true

  if [[ ! -f /root/.config/rclone/rclone.conf ]] || ! grep -q '^\[gdrive\]' /root/.config/rclone/rclone.conf; then
    todo "Connect Google Drive: sudo rclone config  (remote name 'gdrive', type drive, scope drive.file, authorize from your laptop with: rclone authorize \"drive\")"
  else
    chmod 600 /root/.config/rclone/rclone.conf; skip "rclone remote 'gdrive'"
  fi

  if [[ ! -f /root/.restic-env ]]; then
    todo "Create /root/.restic-env (chmod 600) with RESTIC_REPOSITORY=rclone:gdrive:backups/oracle-vps and RESTIC_PASSWORD, then: source /root/.restic-env && restic init. Re-run with --only backup to enable the nightly job."
    return 0
  fi
  chmod 600 /root/.restic-env
  if write_if_changed /etc/cron.d/stack-backup 0644 <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$BACKUP_CRON root $STACK_DIR/backup.sh >> /var/log/stack-backup.log 2>&1
EOF
  then ok "nightly backup scheduled ($BACKUP_CRON)"; else skip "nightly backup cron"; fi
  todo "Run one backup by hand once the stack is up: sudo $STACK_DIR/backup.sh ; then test a restore (Step 9)."
}

stage_start() {
  stage "Start the stack"
  local ip; ip="$(curl -fsS4 https://ifconfig.me || true)"
  for d in "$VIKUNJA_DOMAIN" "$N8N_DOMAIN"; do
    if [[ -n "$ip" ]] && dig +short A "$d" | grep -qx "$ip"; then ok "$d -> $ip"
    else warn "$d does not resolve to this server ($ip) yet. Caddy will keep retrying certificates until it does."; fi
  done

  # Until the n8n owner exists, whoever opens n8n first becomes its owner. So on
  # the first start, Caddy only lets YOUR IP through to n8n (everyone else: 403).
  if [[ -f "$STACK_DIR/.n8n-owner-created" ]]; then
    skip "n8n owner exists, n8n open to everyone"
  else
    if [[ -z "$ADMIN_IP" ]]; then
      # The IP this SSH session comes from (works under sudo, unlike $SSH_CLIENT).
      ADMIN_IP="$(who -m 2>/dev/null | sed -n 's/.*(\([0-9a-fA-F.:]*\)).*/\1/p')"
    fi
    [[ -n "$ADMIN_IP" ]] || die "Couldn't detect your IP. Re-run with --admin-ip <your public IP> (see https://ifconfig.me on your laptop)."
    set_env N8N_SETUP_ALLOW_IP "$ADMIN_IP"
    ok "n8n locked to $ADMIN_IP until you create the owner"
  fi

  (cd "$STACK_DIR" && docker compose pull -q && docker compose up -d)
  ok "containers started"
  echo
  echo "${B}Next:${N}"
  if [[ ! -f "$STACK_DIR/.n8n-owner-created" ]]; then
    echo "  1. From THIS network ($ADMIN_IP), open https://$N8N_DOMAIN, create the owner (shared Webgeeks email), turn on 2FA."
    echo "  2. Then open n8n to everyone else: sudo ./setup.sh --unlock-n8n"
  fi
  echo "  3. Create each Vikunja account (you'll be asked for a password; registration stays closed):"
  for u in $ADMIN_USERS; do
    echo "       cd $STACK_DIR && docker compose exec vikunja /app/vikunja/vikunja user create -u $u -e <email>"
  done
  echo "     Then log in at https://$VIKUNJA_DOMAIN and turn on 2FA in each account's settings."
  echo "  Logs: cd $STACK_DIR && docker compose logs -f caddy"
}

stage_unlock() {
  stage "Open n8n to everyone (owner created)"
  [[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found; run the stack stage first."
  sed -i '/^N8N_SETUP_ALLOW_IP=/d' "$ENV_FILE"
  touch "$STACK_DIR/.n8n-owner-created"
  (cd "$STACK_DIR" && docker compose up -d caddy)
  ok "n8n reachable for everyone; its own login (+2FA) protects it from here"
}

# ---------- run ----------
for s in $STAGES; do
  [[ " $ALL_STAGES " == *" $s "* ]] || die "Unknown stage '$s'. Stages: $ALL_STAGES"
  "stage_$s"
done
$START && stage_start
$UNLOCK && stage_unlock

stage "Done"
if [[ ${#TODO[@]} -eq 0 ]]; then ok "Nothing left to do."
else
  echo "${B}Manual steps left:${N}"
  for i in "${!TODO[@]}"; do echo "  $((i + 1)). ${TODO[$i]}"; done
fi
$START || echo "  When DNS points here and the TODOs above are handled: sudo ./setup.sh --only stack --start"
