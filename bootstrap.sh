#!/usr/bin/env bash
set -euo pipefail

# MyOS COA 2 Bootstrap Script (Ubuntu Server 26.04 LTS Minimal) Usage: ./bootstrap.sh [--dry-run]

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=true
  echo "[INFO] Running in DRY-RUN mode (no system changes)."
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

run_cmd() {
  if $DRY_RUN; then
    echo "[DRY-RUN] $*"
  else
    "$@"
  fi
}

read_list() {
  local file="$1"
  grep -Ev '^\s*(#|$)' "$file" | sed 's/#.*//' | xargs -r -n1 echo || true
}

echo "=== [1/8] Purging bloat packages (remove.txt) ==="
if [[ -f "$REPO_DIR/remove.txt" ]]; then
  mapfile -t REMOVE_PKGS < <(read_list "$REPO_DIR/remove.txt")
  if ((${#REMOVE_PKGS[@]} > 0)); then
    run_cmd sudo apt-get purge -y "${REMOVE_PKGS[@]}" || true
    run_cmd sudo apt-get autoremove -y
  fi
fi

echo "=== [2/8] Installing core packages (packagesV2.txt) ==="
run_cmd sudo apt-get update
mapfile -t INSTALL_PKGS < <(read_list "$REPO_DIR/packagesV2.txt")
if ((${#INSTALL_PKGS[@]} > 0)); then
  run_cmd sudo apt-get install -y "${INSTALL_PKGS[@]}"
fi

echo "=== [3/8] Installing external repos & CLI tools (non-fatal if repo missing) ==="
CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-resolute}")"

if command -v flatpak >/dev/null 2>&1; then
  run_cmd sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || echo "[WARN] Flathub remote-add failed; continue."
fi

if ! command -v brave-browser >/dev/null 2>&1; then
  run_cmd bash -c "
    sudo install -m 0755 -d /usr/share/keyrings
    curl -fsSL https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg | sudo tee /usr/share/keyrings/brave-browser-archive-keyring.gpg >/dev/null
    sudo chmod 0644 /usr/share/keyrings/brave-browser-archive-keyring.gpg
    cat <<'EOF' | sudo tee /etc/apt/sources.list.d/brave-browser-release.sources >/dev/null
Types: deb
URIs: https://brave-browser-apt-release.s3.brave.com
Suites: stable
Components: main
Architectures: amd64 arm64
Signed-By: /usr/share/keyrings/brave-browser-archive-keyring.gpg
EOF
    sudo apt-get update && sudo apt-get install -y brave-browser
  " || echo "[WARN] Brave install failed; continue."
fi

if ! command -v tailscale >/dev/null 2>&1; then
  run_cmd bash -c "
    sudo install -m 0755 -d /usr/share/keyrings
    curl -fsSL \"https://pkgs.tailscale.com/stable/ubuntu/$CODENAME.noarmor.gpg\" | sudo tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null
    sudo chmod 0644 /usr/share/keyrings/tailscale-archive-keyring.gpg
    echo \"deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu $CODENAME main\" | sudo tee /etc/apt/sources.list.d/tailscale.list >/dev/null
    sudo apt-get update && sudo apt-get install -y tailscale
  " || echo "[WARN] Tailscale install failed; continue."
fi

if command -v podman >/dev/null 2>&1; then
  if ! grep -q "^${TARGET_USER}:" /etc/subuid 2>/dev/null || ! grep -q "^${TARGET_USER}:" /etc/subgid 2>/dev/null; then
    run_cmd sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$TARGET_USER" || echo "[WARN] Failed to configure subuid/subgid for $TARGET_USER."
  fi
fi

CARGO_BIN=""
if [[ -x "$TARGET_HOME/.cargo/bin/cargo" ]]; then
  CARGO_BIN="$TARGET_HOME/.cargo/bin/cargo"
elif command -v cargo >/dev/null 2>&1; then
  CARGO_BIN="$(command -v cargo)"
else
  run_cmd sudo apt-get install -y cargo || echo "[WARN] apt cargo install failed."
  if command -v cargo >/dev/null 2>&1; then
    CARGO_BIN="$(command -v cargo)"
  fi
fi
if [[ -n "$CARGO_BIN" ]] && ! command -v bluetui >/dev/null 2>&1; then
  run_cmd "$CARGO_BIN" install bluetui || echo "[WARN] bluetui cargo install failed; waybar falls back to bluetoothctl."
fi
# Upstream: https://github.com/LargeModGames/spotatui (Rust TUI; prebuilt binary avoids 8GB RAM LTO compile)
if ! command -v spotatui >/dev/null 2>&1 && [[ ! -x "$TARGET_HOME/.local/bin/spotatui" ]]; then
  SPOTATUI_ARCH="$(uname -m)"
  if [[ "$SPOTATUI_ARCH" == "x86_64" || "$SPOTATUI_ARCH" == "aarch64" ]]; then
    run_cmd bash -euo pipefail -c '
      arch="$1"
      dest_dir="$2"
      asset="spotatui-linux-${arch}.tar.gz"
      base_url="https://github.com/LargeModGames/spotatui/releases/latest/download"
      tmp_dir="$(mktemp -d)"
      trap '\''rm -rf "$tmp_dir"'\'' EXIT
      curl -fsSL "${base_url}/${asset}" -o "${tmp_dir}/${asset}"
      curl -fsSL "${base_url}/${asset}.sha256" -o "${tmp_dir}/${asset}.sha256"
      (cd "$tmp_dir" && sha256sum -c "${asset}.sha256")
      tar -xzf "${tmp_dir}/${asset}" -C "$tmp_dir" spotatui
      install -Dm755 "${tmp_dir}/spotatui" "${dest_dir}/spotatui"
    ' _ "$SPOTATUI_ARCH" "$TARGET_HOME/.local/bin" || echo "[WARN] spotatui install failed; continue."
  else
    echo "[WARN] Unsupported architecture for spotatui prebuilt binary: $SPOTATUI_ARCH"
  fi
fi

echo "=== [4/8] Creating base directories & stowing dotfiles ==="
for dir in download photo photo/screenshots pdf; do
  if [[ ! -d "$TARGET_HOME/$dir" ]]; then
    run_cmd mkdir -p "$TARGET_HOME/$dir"
    run_cmd chown "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/$dir"
  fi
done
if [[ -d "$REPO_DIR/dotfiles" ]]; then
  if [[ -f "$TARGET_HOME/.profile" && ! -L "$TARGET_HOME/.profile" ]]; then
    run_cmd mkdir -p "$TARGET_HOME/myos-backup"
    run_cmd mv "$TARGET_HOME/.profile" "$TARGET_HOME/myos-backup/.profile.orig"
  fi
  for pkg_dir in "$REPO_DIR"/dotfiles/*/; do
    pkg="$(basename "$pkg_dir")"
    if [[ "$pkg" == "gnupg" ]]; then
      run_cmd mkdir -p -m 700 "$TARGET_HOME/.gnupg"
      run_cmd chown "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.gnupg"
      if [[ -f "$TARGET_HOME/.gnupg/sshcontrol" && ! -L "$TARGET_HOME/.gnupg/sshcontrol" ]]; then
        run_cmd mkdir -p "$TARGET_HOME/myos-backup"
        run_cmd mv "$TARGET_HOME/.gnupg/sshcontrol" "$TARGET_HOME/myos-backup/sshcontrol.orig"
      fi
    fi
    run_cmd stow --no-folding --restow -d "$REPO_DIR/dotfiles" -t "$TARGET_HOME" "$pkg"
  done
fi

echo "=== [5/8] Deploying system /etc configs (excluding netplan) ==="
if [[ -d "$REPO_DIR/etc/greetd" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/greetd/config.toml" /etc/greetd/config.toml
fi
if [[ -f "$REPO_DIR/etc/systemd/zram-generator.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/systemd/zram-generator.conf" /etc/systemd/zram-generator.conf
fi
if [[ -f "$REPO_DIR/etc/tlp.d/90-gram.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/tlp.d/90-gram.conf" /etc/tlp.d/90-gram.conf
fi
if [[ -f "$REPO_DIR/etc/sudoers.d/ssh-agent" ]]; then
  run_cmd sudo install -Dm440 -o root -g root "$REPO_DIR/etc/sudoers.d/ssh-agent" /etc/sudoers.d/ssh-agent
  if ! run_cmd sudo visudo -cf /etc/sudoers.d/ssh-agent; then
    echo "[ERROR] sudoers validation failed for /etc/sudoers.d/ssh-agent; removing it to avoid total sudo breakage." >&2
    run_cmd sudo rm -f /etc/sudoers.d/ssh-agent
    exit 1
  fi
fi
if [[ -f "$REPO_DIR/etc/local-sbin/myos-battery-ctl" ]]; then
  run_cmd sudo install -Dm755 -o root -g root "$REPO_DIR/etc/local-sbin/myos-battery-ctl" /usr/local/sbin/myos-battery-ctl
fi
if [[ -f "$REPO_DIR/etc/sudoers.d/myos-battery" ]]; then
  run_cmd sudo install -Dm440 -o root -g root "$REPO_DIR/etc/sudoers.d/myos-battery" /etc/sudoers.d/myos-battery
  if run_cmd sudo visudo -cf /etc/sudoers.d/myos-battery; then
    :
  else
    echo "[ERROR] sudoers validation failed for /etc/sudoers.d/myos-battery; removing it to avoid total sudo breakage."
    run_cmd sudo rm -f /etc/sudoers.d/myos-battery
    exit 1
  fi
fi
if [[ -f "$REPO_DIR/etc/security/authorized_keys" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/security/authorized_keys" /etc/security/authorized_keys
  for pam_file in /etc/pam.d/sudo /etc/pam.d/sudo-i; do
    if [[ -f "$pam_file" ]] && ! grep -q "pam_ssh_agent_auth.so" "$pam_file"; then
      run_cmd sudo sed -i '/^@include common-auth/i auth\tsufficient\tpam_ssh_agent_auth.so file=/etc/security/authorized_keys' "$pam_file"
    fi
  done
fi
if [[ -f "$REPO_DIR/dotfiles/gnupg/.local/bin/pinentry-labeled" ]]; then
  run_cmd sudo install -Dm755 -o root -g root "$REPO_DIR/dotfiles/gnupg/.local/bin/pinentry-labeled" /usr/local/bin/pinentry-labeled
fi
if [[ -f "$REPO_DIR/etc/security/limits.d/99-no-coredump.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/security/limits.d/99-no-coredump.conf" /etc/security/limits.d/99-no-coredump.conf
fi
if [[ -f "$REPO_DIR/etc/systemd/resolved.conf.d/99-dot.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/systemd/resolved.conf.d/99-dot.conf" /etc/systemd/resolved.conf.d/99-dot.conf
  run_cmd sudo systemctl restart systemd-resolved || true
fi
if [[ -f "$REPO_DIR/etc/NetworkManager/conf.d/99-mac-rand.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/NetworkManager/conf.d/99-mac-rand.conf" /etc/NetworkManager/conf.d/99-mac-rand.conf
fi
if [[ -f "$REPO_DIR/etc/NetworkManager/conf.d/99-dns-none.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/NetworkManager/conf.d/99-dns-none.conf" /etc/NetworkManager/conf.d/99-dns-none.conf
  if systemctl is-active --quiet NetworkManager.service; then
    mapfile -t NM_ACTIVE_UUIDS < <(nmcli -t -f UUID,TYPE con show --active 2>/dev/null | awk -F: '$2 != "loopback" {print $1}')
    run_cmd sudo systemctl restart NetworkManager || true
    run_cmd sudo systemctl restart systemd-resolved || true
    if ((${#NM_ACTIVE_UUIDS[@]} > 0)); then
      run_cmd sleep 2
      for nm_uuid in "${NM_ACTIVE_UUIDS[@]}"; do
        run_cmd sudo nmcli con up uuid "$nm_uuid" || true
      done
    fi
  fi
fi
if [[ -f "$REPO_DIR/etc/containers/containers.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/containers/containers.conf" /etc/containers/containers.conf
fi
if [[ -f "$REPO_DIR/etc/systemd/journald.conf.d/99-hardening.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/systemd/journald.conf.d/99-hardening.conf" /etc/systemd/journald.conf.d/99-hardening.conf
  run_cmd sudo systemctl restart systemd-journald || true
fi
if [[ -f "$REPO_DIR/etc/audit/rules.d/99-myos.rules" ]]; then
  run_cmd sudo install -Dm640 "$REPO_DIR/etc/audit/rules.d/99-myos.rules" /etc/audit/rules.d/99-myos.rules
  if command -v augenrules >/dev/null 2>&1; then
    run_cmd sudo augenrules --load || true
  fi
fi
if [[ -f /etc/apparmor.d/brave && -f /etc/apparmor.d/brave-browser-stable ]]; then
  run_cmd sudo mkdir -p /etc/apparmor.d/disable
  run_cmd sudo ln -sf /etc/apparmor.d/brave /etc/apparmor.d/disable/brave
  run_cmd sudo apparmor_parser -R /etc/apparmor.d/brave || true
  run_cmd sudo systemctl reload apparmor || true
fi
if [[ -f /etc/bluetooth/main.conf ]] && ! grep -q "^AutoEnable=false" /etc/bluetooth/main.conf; then
  run_cmd sudo sed -i 's/^#AutoEnable=.*/AutoEnable=false/' /etc/bluetooth/main.conf
fi
if [[ -f "$REPO_DIR/etc/ssh/sshd_config.d/01-hardening.conf" ]] && command -v sshd >/dev/null 2>&1; then
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    echo "[WARN] Running over SSH; skipping SSHD hardening cutover (intended for local laptop console only)."
  else
    SSHD_BAK_DIR=""
    if ! $DRY_RUN; then
      SSHD_BAK_DIR="$(mktemp -d)"
      [[ -f /etc/ssh/sshd_config.d/01-hardening.conf ]] && sudo cp -a /etc/ssh/sshd_config.d/01-hardening.conf "$SSHD_BAK_DIR/"
      [[ -f /etc/ssh/sshd_config.d/50-cloud-init.conf ]] && sudo cp -a /etc/ssh/sshd_config.d/50-cloud-init.conf "$SSHD_BAK_DIR/"
    fi
    run_cmd sudo rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf
    run_cmd sudo install -Dm644 "$REPO_DIR/etc/ssh/sshd_config.d/01-hardening.conf" /etc/ssh/sshd_config.d/01-hardening.conf
    if ! run_cmd sudo sshd -t; then
      echo "[ERROR] sshd -t failed; restoring previous SSHD config." >&2
      if ! $DRY_RUN && [[ -n "$SSHD_BAK_DIR" ]]; then
        if [[ -f "$SSHD_BAK_DIR/01-hardening.conf" ]]; then
          sudo cp -a "$SSHD_BAK_DIR/01-hardening.conf" /etc/ssh/sshd_config.d/01-hardening.conf
        else
          sudo rm -f /etc/ssh/sshd_config.d/01-hardening.conf
        fi
        if [[ -f "$SSHD_BAK_DIR/50-cloud-init.conf" ]]; then
          sudo cp -a "$SSHD_BAK_DIR/50-cloud-init.conf" /etc/ssh/sshd_config.d/50-cloud-init.conf
        fi
        rm -rf "$SSHD_BAK_DIR"
      fi
      exit 1
    fi
    [[ -n "$SSHD_BAK_DIR" ]] && rm -rf "$SSHD_BAK_DIR"
    if systemctl is-active --quiet ssh.service; then
      run_cmd sudo systemctl reload ssh.service
    fi
  fi
fi
if [[ -f "$REPO_DIR/etc/sysctl.d/99-hardening.conf" ]]; then
  run_cmd sudo install -Dm644 "$REPO_DIR/etc/sysctl.d/99-hardening.conf" /etc/sysctl.d/99-hardening.conf
  run_cmd sudo sysctl -e -p /etc/sysctl.d/99-hardening.conf || true
fi
if command -v ufw >/dev/null 2>&1; then
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    echo "[WARN] Running over SSH; skipping UFW baseline cutover (intended for local laptop console only)."
  else
    run_cmd sudo ufw default deny incoming
    run_cmd sudo ufw default allow outgoing
    run_cmd sudo ufw --force enable
  fi
fi
if command -v usbguard >/dev/null 2>&1; then
  if [[ ! -s /etc/usbguard/rules.conf ]]; then
    run_cmd sudo bash -c 'usbguard generate-policy > /etc/usbguard/rules.conf && chmod 600 /etc/usbguard/rules.conf'
  fi
  run_cmd sudo systemctl enable --now usbguard.service || true
fi

echo "=== [6/8] Applying services & groups (servicesV2.txt) ==="
if [[ -f "$REPO_DIR/servicesV2.txt" ]]; then
  while IFS= read -r line; do
    line="$(echo "$line" | sed 's/#.*//' | xargs)"
    [[ -z "$line" ]] && continue
    read -r scope action unit <<<"$line"
    case "$scope:$action" in
    system:enable) run_cmd sudo systemctl enable "$unit" || true ;;
    system:disable) run_cmd sudo systemctl disable "$unit" || true ;;
    user:enable) run_cmd systemctl --user enable "$unit" || true ;;
    user:disable) run_cmd systemctl --user disable "$unit" || true ;;
    group:*) run_cmd sudo usermod -aG "$action" "$TARGET_USER" ;;
    group-remove:*)
      if id -nG "$TARGET_USER" | grep -qw "$action"; then
        run_cmd sudo gpasswd -d "$TARGET_USER" "$action" || true
      fi
      ;;
    esac
  done <"$REPO_DIR/servicesV2.txt"
fi

echo "=== [7/8] Setting default editor (micro) & terminal (foot) ==="
if command -v micro >/dev/null 2>&1; then
  run_cmd sudo update-alternatives --set editor /usr/bin/micro || true
fi
if command -v foot >/dev/null 2>&1; then
  run_cmd sudo update-alternatives --set x-terminal-emulator /usr/bin/foot || true
fi
run_cmd git config --global core.editor micro

echo "=== [8/8] Final step: NetworkManager cutover ==="
if [[ -f "$REPO_DIR/etc/netplan/01-nm.yaml" ]]; then
  if [[ -f /etc/netplan/50-cloud-init.yaml ]]; then
    run_cmd mkdir -p "$TARGET_HOME/myos-backup"
    run_cmd sudo mv /etc/netplan/50-cloud-init.yaml "$TARGET_HOME/myos-backup/"
  fi
  run_cmd sudo install -Dm600 "$REPO_DIR/etc/netplan/01-nm.yaml" /etc/netplan/01-nm.yaml
  run_cmd sudo netplan apply
  run_cmd sudo systemctl disable systemd-networkd.service systemd-networkd.socket \
    systemd-networkd-wait-online.service networkd-dispatcher.service || true
fi

echo "=== Bootstrap complete. Reboot recommended. ==="
