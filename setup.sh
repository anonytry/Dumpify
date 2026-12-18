#!/usr/bin/env bash
set -Eeuo pipefail

log()  { echo -e "[\033[32mINFO\033[0m]: $*"; }
warn() { echo -e "[\033[33mWARN\033[0m]: $*"; }
err()  { echo -e "[\033[31mERROR\033[0m]: $*" >&2; }
die()  { err "$*"; exit 1; }

has() { command -v "$1" >/dev/null 2>&1; }

# privilege escalation
if has sudo; then
    SUDO=(sudo)
elif has doas; then
    SUDO=(doas)
elif [[ "$(id -u)" -eq 0 ]]; then
    SUDO=()
else
    warn "No sudo/doas; trying without privilege escalation."
    SUDO=()
fi

run_root() {
    if [[ ${#SUDO[@]} -gt 0 ]]; then
        "${SUDO[@]}" "$@"
    else
        "$@"
    fi
}

install_apt() {
    log "Updating apt repositories..."
    run_root apt-get update -y >/dev/null
    local pkgs=(
        unace unrar zip unzip p7zip-full p7zip-rar sharutils rar uudeview mpack arj cabextract
        device-tree-compiler liblzma-dev python3-pip brotli liblz4-tool axel gawk aria2 detox cpio
        rename liblz4-dev curl ripgrep jq git zstd file lz4
    )
    for pkg in "${pkgs[@]}"; do
        log "Installing ${pkg}..."
        run_root apt-get install -y "$pkg" >/dev/null 2>&1 || warn "Failed: ${pkg}"
    done
    # fallbacks
    run_root apt-get install -y lz4 >/dev/null 2>&1 || true
}

install_dnf() {
    local pkgs=(
        unace unrar zip unzip sharutils uudeview arj cabextract file-roller dtc python3-pip brotli
        axel aria2 detox cpio lz4 python3-devel xz-devel p7zip p7zip-plugins ripgrep jq git zstd file
    )
    for pkg in "${pkgs[@]}"; do
        log "Installing ${pkg}..."
        run_root dnf install -y "$pkg" >/dev/null 2>&1 || warn "Failed: ${pkg}"
    done
}

install_pacman() {
    local pkgs=(
        unace unrar zip unzip p7zip sharutils uudeview arj cabextract file-roller dtc python-pip brotli
        axel gawk aria2 detox cpio lz4 ripgrep jq git zstd file base-devel
    )
    for pkg in "${pkgs[@]}"; do
        log "Installing ${pkg}..."
        run_root pacman -Sy --noconfirm --needed "$pkg" >/dev/null 2>&1 || warn "Failed: ${pkg}"
    done
}

if has apt-get; then
    install_apt
elif has dnf; then
    install_dnf
elif has pacman; then
    install_pacman
else
    warn "No supported package manager found; install deps manually."
fi

# Install uv (needed for uvx extract-dtb / vmlinux-to-elf)
if ! has uvx; then
    log "Installing uv..."
    curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1 || warn "uv install failed"
fi

# Make uv available in current shell/Actions next steps
for p in "$HOME/.local/bin" "$HOME/.cargo/bin"; do
    if [[ -d "$p" ]]; then
        export PATH="$p:$PATH"
        if [[ -n "${GITHUB_PATH:-}" ]]; then
            echo "$p" >> "$GITHUB_PATH"
        fi
    fi
done

has uvx || warn "uvx not found on PATH; boot/dtb/elf extraction may fail."
log "Setup done."
