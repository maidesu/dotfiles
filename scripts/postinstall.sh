#!/usr/bin/env bash
set -euo pipefail

LOG=/var/log/postinstall.log


die()
{
    echo "ERROR: $*" >&2
    exit 1
}

require_root()
{
    [[ $EUID -eq 0 ]] || die "Run this script as root (e.g. sudo ./postinstall.sh)."
}

detect_os()
{
    CODENAME=$(awk -F= '/^VERSION_CODENAME=/{print $2}' /etc/os-release)
    VERSION_ID=$(awk -F= '/^VERSION_ID=/{gsub(/"/,""); print $2}' /etc/os-release)

    # Workaround: testing does not set this
    if [[ -z "$VERSION_ID" ]]; then
        case "$CODENAME" in
            forky) VERSION_ID="14" ;;
            duke) VERSION_ID="15" ;;
            *) die "VERSION_ID is not set properly." ;;
        esac
    fi

    echo "Codename: $CODENAME"
    echo "VERSION_ID: $VERSION_ID"
}

detect_user()
{
    TARGET_USER="${SUDO_USER:-}"
    TARGET_HOME=""
    [[ -n "$TARGET_USER" ]] || die "Run with sudo from your user (so SUDO_USER is set)."
    TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
    [[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "Could not resolve home for $TARGET_USER"
}

run_as_user()
{
    sudo -u "$TARGET_USER" -H bash -lc "$*"
}

list_steps()
{
    compgen -A function step_ | sed 's/^step_//' | sort
}

run_step()
{
    declare -F "step_$1" >/dev/null || die "Unknown step '$1'. Run '$0 list' for available steps."
    "step_$1"
}


step_apt_sources()
{
    apt install -y ca-certificates

    mv -f /etc/apt/sources.list /etc/apt/sources.list.bak || true
    touch /etc/apt/sources.list~

    cat >/etc/apt/sources.list.d/debian.sources <<EOF
Types: deb deb-src
URIs: https://deb.debian.org/debian
Suites: $CODENAME ${CODENAME}-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb deb-src
URIs: https://security.debian.org/debian-security
Suites: ${CODENAME}-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

    apt update
    apt -y full-upgrade --auto-remove
}

step_nvidia_sources()
{
    apt install -y ca-certificates gnupg wget

    # NVIDIA publishes Debian repos under debian12/debian13 naming.
    case "$VERSION_ID" in
        12) NVIDIA_DEB="debian12" ;;
        13) NVIDIA_DEB="debian13" ;;
        14) NVIDIA_DEB="debian13" ;;  # Workaround nvidia is slow
        *) die "Unsupported Debian VERSION_ID=$VERSION_ID for automatic NVIDIA repo setup." ;;
    esac

    CUDA_KEYRING_DEB="cuda-keyring_1.1-1_all.deb"
    CUDA_KEYRING_URL="https://developer.download.nvidia.com/compute/cuda/repos/${NVIDIA_DEB}/x86_64/${CUDA_KEYRING_DEB}"

    wget -q "$CUDA_KEYRING_URL" -O "/tmp/${CUDA_KEYRING_DEB}"
    dpkg -i "/tmp/${CUDA_KEYRING_DEB}"
    apt -f install -y
    apt update
}

step_base_packages()
{
    apt install -y linux-headers-amd64

    apt install -y \
        firmware-misc-nonfree \
        firmware-realtek \
        build-essential \
        cmake \
        pkg-config \
        ninja-build \
        meson \
        clang \
        clangd \
        lldb \
        gdb \
        openssl \
        curl \
        mesa-utils \
        llvm \
        vim \
        htop \
        btop \
        ethtool \
        dos2unix \
        7zip \
        bluez \
        fwupd \
        fwupd-amd64-signed \
        systemd-oomd \
        nftables \
        jq \
        ripgrep \
        dnsutils \
        traceroute \
        mtr-tiny \
        whois \
        nmap \
        tcpdump \
        iproute2 \
        rfkill \
        lsof \
        strace \
        iotop \
        pv \
        tree \
        ncdu \
        plocate \
        smartmontools \
        nvme-cli \
        lm-sensors \
        libsensors-dev \
        lshw \
        usbutils \
        pciutils \
        dmidecode \
        attr \
        quota \
        evtest \
        apt-file \
        apt-utils \
        xxd

    # Don't reset my Wacom tablet mid-play, thanks.
    systemctl disable --now fwupd-refresh.timer

    case "$(lscpu | awk -F: '/Vendor ID/{gsub(/^[ \t]+/, "", $2); print $2}')" in
        AuthenticAMD) apt install -y amd64-microcode || true ;;
        GenuineIntel) apt install -y intel-microcode || true ;;
        *) echo "Unknown CPU vendor; skipping CPU microcode package." ;;
    esac
}

step_gpg()
{
    apt install -y \
        gnupg \
        pinentry-curses

    if command -v update-alternatives >/dev/null; then
        update-alternatives --set pinentry /usr/bin/pinentry-curses
    fi

    run_as_user 'grep -q "### GPG TTY ###" "$HOME/.bashrc" 2>/dev/null || cat >>"$HOME/.bashrc" <<'"'"'EOF'"'"'
### GPG TTY ###
if [ -t 1 ]; then
    export GPG_TTY="$(tty)"
fi
### /GPG TTY ###
EOF'
}

step_keyring()
{
    apt install -y \
        gnome-keyring \
        libpam-gnome-keyring
}

step_sshd()
{
    apt install -y openssh-server

    install -d -m 0755 /etc/ssh/sshd_config.d
    cat >/etc/ssh/sshd_config.d/30-mai-lan-pw.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
AllowUsers mai@192.168.0.0/24 mai@fe80::/10

Match Address 192.168.0.0/24
    PasswordAuthentication yes
    KbdInteractiveAuthentication yes
EOF

    /usr/sbin/sshd -t || die "sshd config check failed."
    systemctl reload-or-restart ssh.service
}

step_r8125()
{
    apt install -y dkms mokutil
    apt install -y r8125-dkms

    /usr/sbin/dkms autoinstall -k "$(uname -r)" || die "DKMS install failed."
    /usr/sbin/dkms status || true

    cat >/etc/modprobe.d/blacklist-r8169.conf <<'EOF'
blacklist r8169
EOF
}

step_nvidia_driver()
{
    apt install -y dkms mokutil

    cat >/etc/modprobe.d/nvidia-overlay-layers.conf <<'EOF'
options nvidia-modeset enable_overlay_layers=N
EOF

    apt install -y nvidia-open

    /usr/sbin/dkms autoinstall -k "$(uname -r)" || die "DKMS install failed."
    /usr/sbin/dkms status || true

    cat >/etc/modprobe.d/blacklist-nouveau.conf <<'EOF'
blacklist nouveau
options nouveau modeset=0
EOF

    apt full-upgrade -y --auto-remove
}

step_i3()
{
    apt install -y \
        i3-wm \
        i3blocks \
        i3lock \
        suckless-tools \
        xorg \
        xserver-xorg \
        xterm \
        xinput \
        feh \
        dex \
        kitty \
        arc-theme \
        thunar \
        thunar-archive-plugin \
        xarchiver \
        lightdm \
        lightdm-gtk-greeter \
        lightdm-gtk-greeter-settings \
        mate-polkit \
        zenity \
        pipewire-audio \
        pavucontrol \
        xdg-desktop-portal \
        xdg-desktop-portal-gtk \
        dbus-user-session

    if command -v update-alternatives >/dev/null && command -v kitty >/dev/null; then
        update-alternatives --set x-terminal-emulator /usr/bin/kitty || true
    fi

    if [[ -x /usr/sbin/lightdm ]]; then
        echo /usr/sbin/lightdm >/etc/X11/default-display-manager
        systemctl enable lightdm.service || true
    fi

    install -d -m 0755 /etc/lightdm/lightdm-gtk-greeter.conf.d
    # greeter's AppArmor profile (2.0.9-3+) only allows /usr/share/desktop-base/** for images
    install -d -m 0755 /usr/share/desktop-base/mai-theme/login

    cat >/etc/lightdm/lightdm-gtk-greeter.conf.d/10-background.conf <<'EOF'
[greeter]
background=#000000
user-background=false
active-monitor=DP-4

[monitor: DP-4]
background=/usr/share/desktop-base/mai-theme/login/background.png
user-background=false
EOF

    run_as_user 'cat >"$HOME/.xsession" <<'"'"'EOF'"'"'
#!/bin/sh
[ -f "$HOME/.profile" ] && . "$HOME/.profile"
exec i3
EOF
chmod 0755 "$HOME/.xsession"

cat >"$HOME/.xsessionrc" <<'"'"'EOF'"'"'
export __GL_SYNC_DISPLAY_DEVICE=DP-4
export SUDO_ASKPASS="$HOME/.local/bin/zenity-askpass"
EOF
chmod 0644 "$HOME/.xsessionrc"

mkdir -p "$HOME/.local/bin"
cat >"$HOME/.local/bin/lmenu" <<'"'"'EOF'"'"'
#!/bin/sh
cmd=$(dmenu_path | dmenu "$@") || exit
[ -n "$cmd" ] || exit
exec setsid -f "${SHELL:-/bin/sh}" -c "$cmd" </dev/null >/dev/null 2>&1
EOF
chmod 0755 "$HOME/.local/bin/lmenu"

cat >"$HOME/.local/bin/zenity-askpass" <<'"'"'EOF'"'"'
#!/bin/sh
# SUDO_ASKPASS helper: sudo -A asks for the password in a dialog
exec zenity --password --title="${1:-sudo password}"
EOF
chmod 0755 "$HOME/.local/bin/zenity-askpass"

mkdir -p "$HOME/.config/kitty"
grep -q "^enable_audio_bell " "$HOME/.config/kitty/kitty.conf" 2>/dev/null \
  && sed -i "s/^enable_audio_bell .*/enable_audio_bell no/" "$HOME/.config/kitty/kitty.conf" \
  || printf "%s\n" "enable_audio_bell no" >>"$HOME/.config/kitty/kitty.conf"

if grep -q "xterm-color|\\*-256color)" "$HOME/.bashrc" 2>/dev/null; then
  sed -i "s/xterm-color|\\*-256color)/xterm-color|\\*-256color|xterm-kitty)/" "$HOME/.bashrc"
fi
'
}

step_noto_color_emoji()
{
    apt install -y ca-certificates curl fontconfig fonts-symbola

    local font_url="https://raw.githubusercontent.com/googlefonts/noto-emoji/main/fonts/Noto-COLRv1.ttf"
    local font_dir="$TARGET_HOME/.local/share/fonts"
    local target_group
    local tmp_dir

    target_group="$(id -gn "$TARGET_USER")"
    tmp_dir="$(mktemp -d /tmp/noto-color-emoji.XXXXXX)"

    curl -fL --retry 3 --retry-delay 1 \
        "$font_url" \
        -o "$tmp_dir/Noto-COLRv1.ttf"

    install -d -m 0755 -o "$TARGET_USER" -g "$target_group" \
        "$font_dir"
    install -m 0644 -o "$TARGET_USER" -g "$target_group" \
        "$tmp_dir/Noto-COLRv1.ttf" "$font_dir/Noto-COLRv1.ttf"

    sudo -u "$TARGET_USER" -H fc-cache -f "$font_dir"
    rm -rf "$tmp_dir"
}

step_disable_wol()
{
    install -d -m 0755 /etc/systemd/network

    cat >/etc/systemd/network/10-disable-wol.link <<'EOF'
[Match]
Type=ether

[Link]
WakeOnLan=off
EOF
}

step_disable_wayland()
{
    if [[ -f /etc/gdm3/daemon.conf ]]; then
        if grep -q '^#WaylandEnable=false' /etc/gdm3/daemon.conf; then
            sed -i 's/^#WaylandEnable=false/WaylandEnable=false/' /etc/gdm3/daemon.conf
        elif ! grep -q '^WaylandEnable=' /etc/gdm3/daemon.conf; then
            sed -i '/^\[daemon\]/a WaylandEnable=false' /etc/gdm3/daemon.conf
        fi
    fi
}

step_power_profile()
{
    apt install -y power-profiles-daemon

    if command -v powerprofilesctl >/dev/null; then
        powerprofilesctl set performance || true
        powerprofilesctl get || true
    fi
}

step_skip_grub()
{
    apt purge -y os-prober || true
    install -d -m 0755 /etc/default/grub.d
    cat >/etc/default/grub.d/01-skip-other-os.cfg <<'EOF'
GRUB_TIMEOUT_STYLE=hidden
GRUB_TIMEOUT=0
GRUB_DISABLE_OS_PROBER=true
EOF
}

step_preempt_full()
{
    install -d -m 0755 /etc/default/grub.d
    cat >/etc/default/grub.d/02-preempt-full.cfg <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:+${GRUB_CMDLINE_LINUX_DEFAULT} }preempt=full"
EOF
}

step_console_720hz()
{
    install -d -m 0755 /etc/default/grub.d
    cat >/etc/default/grub.d/03-console-720hz.cfg <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:+${GRUB_CMDLINE_LINUX_DEFAULT} }video=DP-3:1920x1080@720"
EOF
}

step_peripheral_read_rules()
{
    install -d -m 0755 /etc/udev/rules.d
    cat >/etc/udev/rules.d/70-osu-kms-input.rules <<'EOF'
# Wooting 60HE v2 keyboard
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="31e3", ATTRS{idProduct}=="1342", TAG+="uaccess"

# Wooting UwU keypad
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="31e3", ATTRS{idProduct}=="1512", TAG+="uaccess"

# Logitech X2 SUPERSTRIKE mouse
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="046d", ATTRS{idProduct}=="c54d", TAG+="uaccess"

# Wacom PTK-470
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="03f5", TAG+="uaccess"
SUBSYSTEM=="hidraw", KERNEL=="hidraw*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="03f5", TAG+="uaccess"

# Wacom CTL-472
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="037a", TAG+="uaccess"
SUBSYSTEM=="hidraw", KERNEL=="hidraw*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="037a", TAG+="uaccess"
EOF

    udevadm control --reload-rules
    udevadm trigger --action=add --subsystem-match=input
    udevadm trigger --action=add --subsystem-match=hidraw
    udevadm settle
}

step_sdl_tablet_mouse_rule()
{
    install -d -m 0755 /etc/udev/rules.d
    cat >/etc/udev/rules.d/71-sdl-tablet-mouse.rules <<'EOF'
# Expose only the PTK-470 pen event node as an absolute mouse to SDL evdev.
# The tablet pad also has ID_INPUT_TABLET=1, so explicitly exclude it.
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="03f5", ENV{ID_INPUT_TABLET}=="1", ENV{ID_INPUT_TABLET_PAD}!="1", ENV{ID_INPUT_MOUSE}="1", TAG+="uaccess"

# Ignore the kernel mousedev compatibility streams. They duplicate the pen
# event node and translate BTN_TOUCH into a mouse button.
SUBSYSTEM=="input", KERNEL=="mouse*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="03f5", ENV{ID_INPUT_MOUSE}="0", ENV{ID_INPUT_JOYSTICK}="1"

# Same treatment for the CTL-472. It has no pad, but the exclusion is kept so
# both tablets match on the same condition.
SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="037a", ENV{ID_INPUT_TABLET}=="1", ENV{ID_INPUT_TABLET_PAD}!="1", ENV{ID_INPUT_MOUSE}="1", TAG+="uaccess"

SUBSYSTEM=="input", KERNEL=="mouse*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="037a", ENV{ID_INPUT_MOUSE}="0", ENV{ID_INPUT_JOYSTICK}="1"
EOF

    udevadm control --reload-rules
    udevadm trigger --action=add --subsystem-match=input
    udevadm settle
}

step_tablet_area_rule()
{
    install -d -m 0755 /etc/udev/rules.d
    cat >/etc/udev/rules.d/72-tablet-area.rules <<'EOF'
# Advertise an 8208x4617-unit area at 200 units/mm on the Wacom PTK-470 pen.
ACTION=="add", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="03f5", ENV{ID_INPUT_TABLET}=="1", ENV{ID_INPUT_TABLET_PAD}!="1", ENV{EVDEV_ABS_00}="0:8208:200:0:0", ENV{EVDEV_ABS_01}="0:4617:200:0:0", RUN{builtin}+="keyboard"

# Advertise a 4104x2309-unit area at 100 units/mm on the Wacom CTL-472 pen.
# The HID-BPF clamp mirrors this tablet, so the window starts at the origin.
ACTION=="add", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="056a", ATTRS{idProduct}=="037a", ENV{ID_INPUT_TABLET}=="1", ENV{ID_INPUT_TABLET_PAD}!="1", ENV{EVDEV_ABS_00}="0:4104:100:0:0", ENV{EVDEV_ABS_01}="0:2309:100:0:0", RUN{builtin}+="keyboard"
EOF

    udevadm control --reload-rules
    udevadm trigger --action=add --subsystem-match=input
    udevadm settle
}

step_iodisk_os_rule()
{
    # Link /dev/iodisk-os to the disk holding /, for the disk_iostats block.
    # The serial is looked up here so it only ever lives in /etc/udev.
    local root_source disk serial

    root_source="$(findmnt -nvo SOURCE /)"
    disk="$(lsblk -lnso NAME,TYPE "$root_source" | awk '$2 == "disk" { print $1 }')"
    [[ -n "$disk" && "$disk" != *$'\n'* ]] || die "Expected one disk under $root_source, got: ${disk:-none}"

    serial="$(udevadm info --query=property --property=ID_SERIAL --value --name="/dev/$disk")"
    [[ -n "$serial" ]] || die "No ID_SERIAL for /dev/$disk"

    install -d -m 0755 /etc/udev/rules.d
    # Must sort after 60-persistent-storage.rules, which sets ID_SERIAL.
    cat >/etc/udev/rules.d/61-iodisk-os.rules <<EOF
SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ENV{ID_SERIAL}=="$serial", SYMLINK+="iodisk-os"
EOF

    udevadm control --reload-rules
    udevadm trigger --action=change --subsystem-match=block --sysname-match="$disk"
    udevadm settle

    [[ "$(readlink /dev/iodisk-os)" == "$disk" ]] || die "/dev/iodisk-os does not point to $disk"
    echo "/dev/iodisk-os -> $disk"
}

step_swapfile()
{
    local swapfile="/swapfile"
    local swap_size="4G"

    if grep -q "^$swapfile[[:space:]]" /proc/swaps; then
        echo "$swapfile is already active."
    else
        if [[ -e "$swapfile" ]]; then
            [[ -f "$swapfile" && ! -L "$swapfile" ]] ||
                die "$swapfile exists but is not a regular file."
            [[ "$(blkid -p -s TYPE -o value "$swapfile" 2>/dev/null)" == "swap" ]] ||
                die "$swapfile exists but is not initialized as swap."
            chmod 0600 "$swapfile"
        else
            fallocate -l "$swap_size" "$swapfile"
            chmod 0600 "$swapfile"
            mkswap "$swapfile"
        fi

        swapon "$swapfile"
    fi

    if ! grep -Eq "^[[:space:]]*$swapfile[[:space:]]" /etc/fstab; then
        printf "%s none swap sw 0 0\n" "$swapfile" >>/etc/fstab
    fi
}

step_mok_pub()
{
    if [[ -f /var/lib/dkms/mok.pub ]]; then
        echo "Found /var/lib/dkms/mok.pub, importing with mokutil..."
        mokutil --import /var/lib/dkms/mok.pub || {
            echo "mokutil import failed or is already imported."
        }
        echo "On next reboot: 'Enroll MOK'"
    else
        echo "No /var/lib/dkms/mok.pub found."
    fi
}

step_bash_functions()
{
    run_as_user 'grep -q "### BASH FUNCTIONS ###" "$HOME/.bashrc" 2>/dev/null || cat >>"$HOME/.bashrc" <<'"'"'EOF'"'"'
### BASH FUNCTIONS ###
if [ -f ~/.bash_functions ]; then
    . ~/.bash_functions
fi
### /BASH FUNCTIONS ###
EOF'
}

step_python()
{
    # Build deps for compiling CPython via pyenv
    apt install -y \
        curl ca-certificates \
        build-essential \
        libssl-dev zlib1g-dev libbz2-dev libreadline-dev libsqlite3-dev \
        libncurses-dev xz-utils tk-dev libxml2-dev libxmlsec1-dev \
        libffi-dev liblzma-dev libgdbm-dev libnss3-dev uuid-dev

    # Persist pyenv for the target user
    run_as_user 'grep -q "### PYENV ###" "$HOME/.bashrc" 2>/dev/null || cat >>"$HOME/.bashrc" <<'"'"'EOF'"'"'
### PYENV ###
export PYENV_ROOT="$HOME/.pyenv"
export PATH="$PYENV_ROOT/bin:$PATH"
if command -v pyenv >/dev/null 2>&1; then
  eval "$(pyenv init -)"
fi
### /PYENV ###
EOF'

    # Install the latest stable pyenv release, then install requested Pythons + Poetry
    local tmp="/tmp/step_python.${TARGET_USER}.$$"
    cat >"$tmp" <<'EOS'
set -euo pipefail

export PYENV_ROOT="$HOME/.pyenv"
export PATH="$PYENV_ROOT/bin:$HOME/.local/bin:$PATH"

latest_pyenv_tag="$(
  git ls-remote --tags https://github.com/pyenv/pyenv.git 'v*' \
    | awk '$2 !~ /\^\{\}$/ {
        sub("refs/tags/", "", $2)
        if ($2 ~ /^v[0-9]+\.[0-9]+\.[0-9]+$/) print $2
      }' \
    | sort -V \
    | tail -n1
)"

if [[ -z "$latest_pyenv_tag" ]]; then
  echo "Could not determine the latest stable pyenv release." >&2
  exit 1
fi

if [[ ! -d "$PYENV_ROOT" ]]; then
  curl -fsSL https://pyenv.run | env PYENV_GIT_TAG="$latest_pyenv_tag" bash
fi

if [[ ! -d "$PYENV_ROOT/.git" ]]; then
  echo "$PYENV_ROOT exists but is not a Git checkout." >&2
  exit 1
fi

if [[ -n "$(git -C "$PYENV_ROOT" status --porcelain --untracked-files=no)" ]]; then
  echo "$PYENV_ROOT has local changes; refusing to update it." >&2
  exit 1
fi

current_tag="$(git -C "$PYENV_ROOT" describe --tags --exact-match 2>/dev/null || true)"
if [[ "$current_tag" != "$latest_pyenv_tag" ]]; then
  echo "Updating pyenv from ${current_tag:-unknown revision} to $latest_pyenv_tag..."
  git -C "$PYENV_ROOT" fetch --depth=1 origin tag "$latest_pyenv_tag"
  git -C "$PYENV_ROOT" checkout --detach "$latest_pyenv_tag"
else
  echo "pyenv is already at $latest_pyenv_tag."
fi

# pyenv-update only supports branch checkouts, so update plugin repositories directly.
for plugin in "$PYENV_ROOT"/plugins/*; do
  [[ -d "$plugin/.git" ]] || continue
  if [[ -n "$(git -C "$plugin" status --porcelain --untracked-files=no)" ]]; then
    echo "$plugin has local changes; refusing to update it." >&2
    exit 1
  fi

  branch="$(git -C "$plugin" symbolic-ref --quiet --short HEAD || true)"
  if [[ "$branch" != master && "$branch" != main ]]; then
    echo "$plugin is not on a supported update branch." >&2
    exit 1
  fi

  echo "Updating $plugin..."
  git -C "$plugin" fetch --tags origin "$branch"
  git -C "$plugin" merge --ff-only "origin/$branch"
done

# Ensure pyenv is active in this shell
export PATH="$PYENV_ROOT/bin:$HOME/.local/bin:$PATH"
eval "$(pyenv init -)"

# Install requested Python versions (skip if already installed)
available_versions="$(pyenv install --list | sed 's/^[[:space:]]*//')"

for minor in 3.11 3.12 3.13 3.14; do
  latest="$(
    printf '%s\n' "$available_versions" \
      | grep -E "^${minor}\.[0-9]+$" \
      | sort -V \
      | tail -n1
  )"

  if [ -z "$latest" ]; then
    echo "No installable version found for Python $minor" >&2
    exit 1
  fi

  echo "Installing $latest"
  pyenv install -s "$latest"
done

# Set default (global) python
default_minor="3.14"
default="$(
  printf '%s\n' "$available_versions" \
    | grep -E "^${default_minor}\.[0-9]+$" \
    | sort -V \
    | tail -n1
)"
pyenv global "$default"
pyenv rehash

# Install or update Poetry using the default python
python -m pip install --upgrade pip setuptools wheel
if ! command -v poetry >/dev/null 2>&1; then
  curl -sSL https://install.python-poetry.org | python -
fi
poetry self update --no-interaction
pyenv rehash

# Sanity prints
python --version
poetry --version
EOS

    chmod 0755 "$tmp"
    run_as_user "bash '$tmp'"
    rm -f "$tmp"
}

step_rust()
{
    apt install -y \
        rust-all \
        rust-src
}

step_docker()
{
    local docker_codename="$CODENAME"
    case "$docker_codename" in
        forky|duke) docker_codename="trixie" ;;  # Workaround: docker codename is behind
    esac

    apt install -y ca-certificates curl gnupg
    install -m 0755 -d /etc/apt/keyrings

    local keyring="/etc/apt/keyrings/docker.gpg"
    local key_url="https://download.docker.com/linux/debian/gpg"

    curl -fsSL "$key_url" | gpg --dearmor -o "$keyring"
    chmod 0644 "$keyring"

    rm -f /etc/apt/sources.list.d/docker.list
    cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $docker_codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: $keyring
EOF

    apt update
    apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

    systemctl enable --now docker || true

    groupadd docker 2>/dev/null || true
    usermod -aG docker "$TARGET_USER" || true
}

step_vscodium()
{
    apt install -y ca-certificates curl gnupg
    install -m 0755 -d /etc/apt/keyrings

    local keyring="/etc/apt/keyrings/vscodium.gpg"
    local key_url="https://gitlab.com/paulcarroty/vscodium-deb-rpm-repo/raw/master/pub.gpg"

    curl -fsSL "$key_url" | gpg --dearmor -o "$keyring"
    chmod 0644 "$keyring"

    rm -f /etc/apt/sources.list.d/vscodium.list
    cat >/etc/apt/sources.list.d/vscodium.sources <<EOF
Types: deb
URIs: https://download.vscodium.com/debs
Suites: vscodium
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: $keyring
EOF

    apt update
    apt install -y codium
}

step_gh()
{
    apt install -y ca-certificates curl
    install -m 0755 -d /etc/apt/keyrings

    local keyring="/etc/apt/keyrings/github-cli.gpg"
    local key_url="https://cli.github.com/packages/githubcli-archive-keyring.gpg"

    # Key is already in binary form, no dearmor needed
    curl -fsSL "$key_url" -o "$keyring"
    chmod 0644 "$keyring"

    rm -f /etc/apt/sources.list.d/github-cli.list
    cat >/etc/apt/sources.list.d/github-cli.sources <<EOF
Types: deb
URIs: https://cli.github.com/packages
Suites: stable
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: $keyring
EOF

    # Debian's gh lags far behind upstream; always prefer upstream's
    cat >/etc/apt/preferences.d/github-cli <<EOF
Package: gh
Pin: origin cli.github.com
Pin-Priority: 1001
EOF

    apt update
    apt install -y gh
}

step_app_packages()
{
    apt install -y \
        fastfetch \
        alsa-utils \
        alsa-tools \
        ffmpeg \
        mpv \
        yt-dlp \
        gimp \
        notepadqq \
        chromium \
        maim \
        xclip
}

step_steam()
{
    dpkg --add-architecture i386 || true
    apt update

    apt install -y nvidia-driver-libs:i386 steam-installer steam-devices
}

step_flatpak()
{
    flatpak_run_wrapper()
    {
        flatpak install -y flathub "$1"

        cat >"$2" <<EOF
#!/bin/sh
exec flatpak run "$1" "\$@"
EOF
        chmod 0755 "$2"
    }

    apt install -y flatpak

    local bin_dir="/usr/local/bin"
    install -d -m 0755 "$bin_dir"

    flatpak remote-add --if-not-exists flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo

    flatpak_run_wrapper com.chatterino.chatterino "$bin_dir/chatterino"
    flatpak_run_wrapper com.discordapp.Discord "$bin_dir/discord"

    unset -f flatpak_run_wrapper
}

step_appimages()
{
    apt install -y ca-certificates curl jq

    local bin_dir="/usr/local/bin"
    local opt_dir="/opt"
    install -d -m 0755 "$bin_dir" "$opt_dir"

    # osu!
    local osu_url osu_digest
    IFS=$'\t' read -r osu_url osu_digest < <(
        curl -fsSL --max-time 30 https://api.github.com/repos/ppy/osu/releases \
        | jq -r '
            map(select(any(.assets[]; .name | test("AppImage$"))))
            | sort_by(.published_at)
            | last
            | .assets[]
            | select(.name | test("AppImage$"))
            | [.browser_download_url, (.digest // "")]
            | @tsv
        ' 2>/dev/null
    ) || true

    local osu_optdir="$opt_dir/osu"
    local osu_wrapper="$bin_dir/osu"
    local osu_stamp="$osu_optdir/.appimage-digest"
    local osu_skip=0

    # fallback is latest stable only, may downgrade an installed version
    if [[ -z "$osu_url" ]]; then
        if [[ -x "$osu_optdir/AppRun" ]]; then
            echo "osu: release lookup failed, keeping existing install" >&2
            osu_skip=1
        else
            osu_url="https://github.com/ppy/osu/releases/latest/download/osu.AppImage"
            osu_digest=""
        fi
    fi

    if (( osu_skip )); then
        :
    elif [[ -n "$osu_digest" && -x "$osu_optdir/AppRun" &&
        "$(cat "$osu_stamp" 2>/dev/null)" == "$osu_digest" ]]; then
        echo "osu: already at ${osu_url##*/download/} ($osu_digest), skipping download"
    else
        local osu_tmpdir
        osu_tmpdir="$(mktemp -d)"
        local osu_appimage="$osu_tmpdir/osu.AppImage"

        if ! curl -fL --retry 3 --retry-delay 1 "$osu_url" -o "$osu_appimage"; then
            echo "osu: download failed, leaving $osu_optdir unchanged" >&2
            rm -rf "$osu_tmpdir"
            return 1
        fi

        if [[ "$osu_digest" == sha256:* ]] &&
            ! echo "${osu_digest#sha256:}  $osu_appimage" | sha256sum -c --quiet -; then
            echo "osu: sha256 mismatch, leaving $osu_optdir unchanged" >&2
            rm -rf "$osu_tmpdir"
            return 1
        fi

        chmod +x "$osu_appimage"
        if ! ( cd "$osu_tmpdir" && ./osu.AppImage --appimage-extract >/dev/null ); then
            echo "osu: extract failed, leaving $osu_optdir unchanged" >&2
            rm -rf "$osu_tmpdir"
            return 1
        fi

        rm -rf "$osu_optdir"
        mv "$osu_tmpdir/squashfs-root" "$osu_optdir"
        chmod +x "$osu_optdir/AppRun"
        [[ -n "$osu_digest" ]] && printf '%s\n' "$osu_digest" >"$osu_stamp"

        rm -rf "$osu_tmpdir"
    fi

    cat >"$osu_wrapper" <<EOF
#!/usr/bin/env bash
exec "$osu_optdir/AppRun" "\$@"
EOF
    chmod 0755 "$osu_wrapper"

    if (( osu_skip )); then
        return 1
    fi
}

step_gamemode()
{
    apt install -y gamemode

    if getent group gamemode >/dev/null; then
        usermod -aG gamemode "$TARGET_USER"
    fi

    run_as_user 'mkdir -p "$HOME/.local/bin"

cat >"$HOME/.local/bin/osu" <<'"'"'EOF'"'"'
#!/usr/bin/env bash
osu_pid=$$

unset SDL_IM_MODULE
unset GTK_IM_MODULE
unset QT_IM_MODULE
unset CLUTTER_IM_MODULE
unset XMODIFIERS
unset SDL_VIDEODRIVER
unset SDL_AUDIODRIVER

export OSU_DISABLE_ERROR_REPORTING=1

# x11 under i3, kmsdrm on a VT
if [ -n "$DISPLAY" ]; then
    export SDL_VIDEO_DRIVER=x11
    export SDL_VIDEO_X11_NET_WM_BYPASS_COMPOSITOR=1

    export SDL_PEN_MOUSE_EVENTS=1
else
    export SDL_VIDEO_DRIVER=kmsdrm
    export SDL_VIDEO_DISPLAY_PRIORITY=DP-3
    export SDL_KMSDRM_ATOMIC=0

    export SDL_PEN_MOUSE_EVENTS=0
fi

export SDL_PEN_TOUCH_EVENTS=0

export SDL_AUDIO_DRIVER=alsa

# audio target: 0 board (default), 1 e30, 2 dmix board, 3 dmix e30
export MAI_ALSA_PCM=hw_board OSU_TEMP_TESTING_BASS_CONFIG_DEV_PERIOD=-8
case "${1-}" in
    0) shift ;;
    1) export MAI_ALSA_PCM=hw_e30;  shift ;;
    2) export MAI_ALSA_PCM=osu;     unset OSU_TEMP_TESTING_BASS_CONFIG_DEV_PERIOD; shift ;;
    3) export MAI_ALSA_PCM=osu-e30; unset OSU_TEMP_TESTING_BASS_CONFIG_DEV_PERIOD; shift ;;
esac

export __GL_SYNC_TO_VBLANK=0
export __GL_GSYNC_ALLOWED=0
export __GL_VRR_ALLOWED=0
export __GL_MaxFramesAllowed=1
export __GL_YIELD=NOTHING
export __GL_THREADED_OPTIMIZATIONS=0

#export SDL_VIDEO_DRIVER=offscreen
#export SDL_AUDIO_DRIVER=dummy

bass_cpu=$(( $(nproc) - 1 ))
if (( bass_cpu < 1 )); then
    echo "need at least 2 cpus to keep the last one for BASS, have $(nproc)" >&2
    exit 1
fi

# audio and usb controller IRQs off the last core, resets every boot
want="0-$(( bass_cpu - 1 ))"
files=()
for n in $(awk -F: "/snd_hda_intel|xhci_hcd/ {print \$1}" /proc/interrupts); do
    f=/proc/irq/$n/smp_affinity_list
    [[ $(<"$f") == "$want" ]] || files+=("$f")
done
if (( ${#files[@]} )); then
    if [ -t 0 ]; then sudo_cmd=(sudo); else sudo_cmd=(sudo -A); fi
    echo "$want" | "${sudo_cmd[@]}" tee "${files[@]}" >/dev/null
fi

# pipewire off while osu running
bash -ic "au off" >/dev/null 2>&1

# detached osu watcher
( (
    trap "" HUP
    while kill -0 "$osu_pid" 2>/dev/null; do
        # assume BASS is the only RR thread and move it to the last core
        ps -L -o tid=,cls= -p "$osu_pid" 2>/dev/null | while read -r tid cls; do
            [[ $cls == RR ]] && taskset -cp "$bass_cpu" "$tid" >/dev/null 2>&1
        done
        sleep 2
    done
    # pipewire on after osu exited
    bash -ic "au on" >/dev/null 2>&1
) & )

exec taskset -c "0-$(( bass_cpu - 1 ))" gamemoderun /usr/local/bin/osu "$@"
EOF

chmod 0755 "$HOME/.local/bin/osu"
'
}

step_realtime_priority()
{
    install -d -m 0755 /etc/security/limits.d
    cat >/etc/security/limits.d/90-realtime-priority.conf <<EOF
$TARGET_USER - rtprio 2
EOF
    chmod 0644 /etc/security/limits.d/90-realtime-priority.conf
}

step_finalize()
{
    systemctl daemon-reload || true

    udevadm control --reload || true
    udevadm trigger || true
    udevadm trigger --subsystem-match=net || true

    depmod -a || true

    update-initramfs -u -k all

    update-grub
}


main()
{
    local mode=preset

    case "${1-}" in
        list)   list_steps; return 0 ;;
        step)   shift; mode=step ;;
        preset) shift ;;
        *)      ;;  # Look it up as a preset later
    esac

    require_root
    exec > >(tee -a "$LOG") 2>&1

    detect_os
    detect_user

    if [[ $mode == step ]]; then
        run_step "${1-}"
        return 0
    fi

    local preset="${1:-default}"

    case "$preset" in
        default)
            step_apt_sources
            step_nvidia_sources

            step_base_packages
            step_gpg
            step_keyring
            step_sshd

            step_swapfile

            step_disable_wol

            step_disable_wayland
            step_power_profile
            step_i3
            step_noto_color_emoji

            step_skip_grub
            step_preempt_full

            step_iodisk_os_rule

            step_nvidia_driver
            step_mok_pub

            step_bash_functions

            step_python
            step_rust
            step_docker

            step_vscodium
            step_gh

            step_app_packages
            step_steam
            step_flatpak
            step_appimages

            step_gamemode
            step_realtime_priority

            step_finalize
            ;;
        all)
            step_apt_sources
            step_nvidia_sources

            step_base_packages
            step_gpg
            step_keyring
            step_sshd

            step_swapfile

            step_r8125
            step_disable_wol

            step_disable_wayland
            step_power_profile
            step_i3
            step_noto_color_emoji

            step_skip_grub
            step_preempt_full
            step_console_720hz

            step_peripheral_read_rules
            step_sdl_tablet_mouse_rule
            step_tablet_area_rule
            step_iodisk_os_rule

            step_nvidia_driver
            step_mok_pub

            step_bash_functions

            step_python
            step_rust
            step_docker

            step_vscodium
            step_gh

            step_app_packages
            step_steam
            step_flatpak
            step_appimages

            step_gamemode
            step_realtime_priority

            step_finalize
            ;;
        osu)
            step_appimages
            ;;
        kmsdrm)
            step_console_720hz

            step_peripheral_read_rules
            step_sdl_tablet_mouse_rule
            step_tablet_area_rule

            step_gamemode

            step_finalize
            ;;
        py)
            step_python
            ;;
        *)
            die "Unknown preset '$preset'. Use: default, all, osu, kmsdrm, py."
            ;;
    esac
}

main "$@"
