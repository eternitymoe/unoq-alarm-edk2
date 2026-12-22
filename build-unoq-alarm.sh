#!/bin/bash
# Build headless Arch Linux ARM image for Arduino UNO Q

# Copyright (c) 2026 bakamoe
# Licensed under the MIT License; see LICENSE for details

set -Eeuo pipefail
umask 022
export PATH="$PATH:/usr/sbin:/sbin"

CURRENT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
WORK_DIR="$CURRENT_DIR/unoq-alarm-work"

BOOTFS_SIZE_MIB=512
ROOTFS_SIZE_MIB=4096
ZSTD_LEVEL=19

# Qualcomm EDK II / UEFI boot firmware for QRB2210/Agatti platform
BOOT_FIRMWARE_URL=https://softwarecenter.qualcomm.com/nexus/generic/product/chip/tech-package/QRB2210_bootbinaries.1.0/qrb2210_bootbinaries.1.0-test-device-public/00021/Agatti_bootbinaries_00021.zip
BOOT_FIRMWARE_SHA256=26a8681834363cb8bc9e8149db27388406daf22af15d3b43c9649e180afb47f2

# Arduino's firmware package, only xbl_feature_config.elf is used
ARDUINO_FIRMWARE_URL=https://downloads.arduino.cc/debian-im/unoq-bootloader-emmc-linux-251020.zip
ARDUINO_FIRMWARE_SHA256=c606e95d0107f8c58d0dd9494e00624d1db7c4361cca20513bc78ef02ca28dd1

# ALARM Generic aarch64 package
ALARM_IMAGE_URL=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
ALARM_KEY=68B3537F39A313B3E574D06777193F152BDBE6A6

# Additional locally-built packages to be installed
# 2026-12: tqftpserv must be provided locally
LOCAL_PACKAGES="$CURRENT_DIR/local-packages"

# qualcomm-linux/qcom-ptool; 2026-12-16
PTOOL_COMMIT=bad11bf2ffb357f356d39fedfb683b0e93e7c5a6
PTOOL_CONFIG="$CURRENT_DIR/ptool-config/unoq-board.yaml"

log() { printf "\n==> %s\n" "$*"; }
die() { printf "ERROR: %s\n" "$*" >&2; exit 1; }

# Debian aarch64 build host:
# sudo apt update && sudo apt upgrade && sudo apt install ca-certificates coreutils wget dosfstools e2fsprogs findutils git gnupg gpgv libarchive-tools locales-all mount mtools python3 python3-venv rsync tar uidmap util-linux zstd
require_cmd() {
    local cmd missing=()

    for cmd in "$@"; do
        command -v "$cmd" >/dev/null || missing+=("$cmd")
    done

    if (( ${#missing[@]} )); then
        printf "Missing required dependency: %s\n" "${missing[*]}" >&2
        exit 1
    fi
}

# re-enter once as PID 1 in current namespace
if [[ ${1:-} != --inside-build ]]; then
    (( $# == 0 )) || die "Unexpected argument"

    require_cmd unshare find
    [[ $(uname -m) == aarch64 ]] || die "Linux aarch64 host required"
    [[ -f $PTOOL_CONFIG ]] || die "ptool config missing: $PTOOL_CONFIG"
    if [[ -e $WORK_DIR || -L $WORK_DIR ]]; then
        [[ -d $WORK_DIR && ! -L $WORK_DIR ]] || die "not a real directory: $WORK_DIR"
        [[ -z $(find "$WORK_DIR" -mindepth 1 -print -quit) ]] ||
            die "workspace not empty: $WORK_DIR"
    fi
    ns=(--mount --pid --fork --mount-proc --kill-child)
    if (( EUID != 0 )); then
        require_cmd newuidmap newgidmap
        ns+=(--user --map-auto --map-root-user)
    fi
    exec unshare "${ns[@]}" -- bash "$CURRENT_DIR/${BASH_SOURCE[0]##*/}" --inside-build
fi

(( $# == 1 && $$ == 1 && EUID == 0 )) || die "Invalid namespace re-entry"

require_cmd wget sha256sum bsdtar tar zstd git python3 chroot mount umount mountpoint rsync truncate mkfs.ext4 mkfs.vfat mcopy fsck.ext4 fsck.vfat gpg gpgv gpgconf

# ensure tqftpserv is provided
[[ -n "$(find "$LOCAL_PACKAGES" -maxdepth 1 -type f -name 'tqftpserv-*-aarch64.pkg.tar.xz' -print -quit)" ]] || die "missing required local package: tqftpserv"

shopt -s nullglob
packages=()
for pkg in "$LOCAL_PACKAGES"/*.pkg.tar{,.gz,.bz2,.xz,.zst,.lrz,.lzo,.Z}; do
    [[ -f $pkg ]] && packages+=("$pkg")
done

# do not reuse non-empty build directory
mkdir -p "$WORK_DIR"
[[ ! -L $WORK_DIR && -z $(find "$WORK_DIR" -mindepth 1 -print -quit) ]] ||
    die "workspace not empty: $WORK_DIR"

mkdir "$WORK_DIR/.building" || die "Failed to acquire workspace lock"
BUILD="$WORK_DIR"
ROOT="$BUILD/rootfs"
GPG_HOME="$BUILD/downloads/gnupg"
mkdir -p "$ROOT" "$BUILD"/{downloads,firmware,images,release,build-info,boot-stage}

unmount_root() {
    local dir rc=0

    for dir in dev proc sys run boot; do
        mountpoint -q "$ROOT/$dir" || continue

        if [[ $dir == sys ]]; then
            umount -l "$ROOT/$dir" || rc=1
        else
            umount -R "$ROOT/$dir" || rc=1
        fi

        if mountpoint -q "$ROOT/$dir"; then rc=1; fi
    done

    if (( rc == 0 )) && mountpoint -q "$ROOT"; then
        umount "$ROOT" || rc=1
    fi

    return "$rc"
}

cleanup() {
    local rc=$?
    trap - EXIT ERR
    set +e
    if mountpoint -q "$ROOT/proc"; then
        chroot "$ROOT" gpgconf --homedir /etc/pacman.d/gnupg --kill all >/dev/null 2>&1
    fi
    if unmount_root; then
        # try to clean the staged tree
        rm -rf -- "$ROOT" || rc=1
    else
        printf "ERROR: failed to unmount staging tree\n" >&2
        rc=1
    fi
    if [[ -d $GPG_HOME ]]; then gpgconf --homedir "$GPG_HOME" --kill all >/dev/null 2>&1; fi
    rmdir "$BUILD/.building"
    if (( rc )); then printf "Build failed; partial workspace retained: %s\n" "$BUILD" >&2; fi
    exit "$rc"
}
trap cleanup EXIT
trap "exit 130" INT
trap "exit 143" TERM
trap 'printf "ERROR at line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR

log "Downloading firmware & ALARM image"

wget -P "$BUILD/downloads" "$BOOT_FIRMWARE_URL" "$ARDUINO_FIRMWARE_URL" "$ALARM_IMAGE_URL" "$ALARM_IMAGE_URL.sig"

boot_firmware="$BUILD/downloads/$(basename "$BOOT_FIRMWARE_URL")"
arduino_firmware="$BUILD/downloads/$(basename "$ARDUINO_FIRMWARE_URL")"
alarm_image="$BUILD/downloads/$(basename "$ALARM_IMAGE_URL")"

printf "%s  %s\n" "$BOOT_FIRMWARE_SHA256" "$boot_firmware" | sha256sum -c -
printf "%s  %s\n" "$ARDUINO_FIRMWARE_SHA256" "$arduino_firmware" | sha256sum -c -

mkdir -m 700 "$GPG_HOME"
gpg --homedir "$GPG_HOME" --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys "$ALARM_KEY"
gpg --homedir "$GPG_HOME" --batch --export "$ALARM_KEY" > "$GPG_HOME/alarm-keyring.gpg"
gpgv --keyring "$GPG_HOME/alarm-keyring.gpg" "$alarm_image.sig" "$alarm_image"

sha256sum "$boot_firmware" "$arduino_firmware" "$alarm_image" "${packages[@]}" > "$BUILD/build-info/sha256sums.txt"

bsdtar --no-same-owner -xf "$boot_firmware" -C "$BUILD/firmware"
bsdtar --no-same-owner -xf "$arduino_firmware" -C "$BUILD/firmware" unoq-bootloader-emmc-linux-251020/{xbl_feature_config.elf,LICENSE}

log "Preparing Qualcomm partition tool"
git clone https://github.com/qualcomm-linux/qcom-ptool.git "$BUILD/qcom-ptool"
git -C "$BUILD/qcom-ptool" checkout --detach "$PTOOL_COMMIT"

python3 -m venv "$BUILD/.venv"
"$BUILD/.venv/bin/pip" install "$BUILD/qcom-ptool"

log "Preparing ALARM rootfs"
bsdtar --numeric-owner --exclude "dev/*" --exclude "./dev/*" \
    --exclude "etc/pacman.d/gnupg" --exclude "var/cache/pacman/pkg" \
    -xvpf "$alarm_image" -C "$ROOT"

rm -rf -- "$ROOT/etc/pacman.d/gnupg" "$ROOT/var/cache/pacman/pkg"
mkdir -p "$ROOT"/{dev,proc,sys,run,boot,var/tmp/unoq-packages,var/cache/pacman/pkg}

for pkg in "${packages[@]}"; do
    cp -- "$pkg" "$ROOT/var/tmp/unoq-packages/"
    if [[ -f $pkg.sig ]]; then cp -- "$pkg.sig" "$ROOT/var/tmp/unoq-packages/"; fi
done

# use directory staging for rootless building
mount --bind "$ROOT" "$ROOT"
mount -t proc proc "$ROOT/proc"
mount -o rbind,ro=recursive /sys "$ROOT/sys"
mount -t tmpfs -o mode=0755 tmpfs "$ROOT/dev"

for dev in null zero full random urandom tty; do
    touch "$ROOT/dev/$dev"
    mount --bind "/dev/$dev" "$ROOT/dev/$dev"
done

ln -s /proc/self/fd "$ROOT/dev/fd"
ln -s fd/0 "$ROOT/dev/stdin"
ln -s fd/1 "$ROOT/dev/stdout"
ln -s fd/2 "$ROOT/dev/stderr"

mkdir -p "$ROOT/dev/pts" "$ROOT/dev/shm"
mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts "$ROOT/dev/pts"
ln -s pts/ptmx "$ROOT/dev/ptmx"
mount -t tmpfs -o mode=1777 tmpfs "$ROOT/dev/shm"
mount -t tmpfs -o mode=0755 tmpfs "$ROOT/run"
mount --bind "$ROOT/boot" "$ROOT/boot"

# use host resolv.conf during the build
mv "$ROOT/etc/resolv.conf" "$BUILD/resolv.conf.original"
cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf"

log "Setting up ALARM image"

unshare --fork --pid --kill-child --mount-proc="$ROOT/proc" -- chroot "$ROOT" /bin/bash -s <<"CHROOT"
set -Eeuo pipefail
export LC_ALL=C

pacman-key --init
pacman-key --populate archlinuxarm

# disable host-specific autodetection before kernel package hooks run
sed -i "/^HOOKS=/s/\<autodetect\>//g" /etc/mkinitcpio.conf

pacman -Syyu --noconfirm --needed \
    archlinuxarm-keyring \
    base base-devel \
    linux-aarch64 linux-aarch64-headers linux-api-headers \
    linux-firmware-qcom linux-firmware-atheros \
    glibc-locales \
    dosfstools \
    networkmanager wpa_supplicant wireless-regdb \
    bluez bluez-utils \
    usbutils dtc \
    git wget openssh sudo vim man-db man-pages \
    aur/qrtr-git aur/rmtfs-git

# no --needed as local version should be prioritized
shopt -s nullglob
local_packages=(/var/tmp/unoq-packages/*.pkg.tar{,.gz,.bz2,.xz,.zst,.lrz,.lzo,.Z})
if (( ${#local_packages[@]} )); then
    pacman -U --noconfirm "${local_packages[@]}"
fi

rm -rf /var/tmp/unoq-packages

echo "LANG=en_US.UTF-8" > /etc/locale.conf

usermod -aG wheel alarm
install -d -m 0750 /etc/sudoers.d
printf "%%wheel ALL=(ALL:ALL) ALL\n" > /etc/sudoers.d/90-wheel
chmod 0440 /etc/sudoers.d/90-wheel
visudo -c

passwd -dl root
passwd -e alarm

systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service

systemctl enable rmtfs.service tqftpserv.service
systemctl enable serial-getty@ttyMSM0.service
systemctl enable NetworkManager.service
systemctl enable systemd-resolved.service systemd-timesyncd.service
#systemctl enable bluetooth.service
systemctl enable sshd.service

# fixup for missing Wi-Fi & BT addresses
# 2026-12: Qualcomm EDK II firmware not injecting factory MAC addresses to dtb
install -d /usr/local/libexec /etc/pacman.d/hooks

cat > /usr/local/libexec/unoq-dtb-fixup <<"EOF"
#!/bin/bash
set -euo pipefail

dtb=/boot/dtbs/qcom/qrb2210-arduino-imola.dtb

mountpoint -q /boot

[[ -f $dtb.original ]] || cp "$dtb" "$dtb.original"

read -ra mac_addr < <(od -An -tx1 -j 0x4400 -N6 /dev/mmcblk0boot0)
read -ra bd_addr < <(od -An -tx1 -j 0x5400 -N6 /dev/mmcblk0boot0)

[[ ${#mac_addr[@]} == 6 && ${mac_addr[*]} != '00 00 00 00 00 00' ]]
(( (16#${mac_addr[0]} & 1) == 0 ))

tmp=$(mktemp "$dtb.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cp "$dtb" "$tmp"

fdtput -t bx "$tmp" "/soc@0/wifi@c800000" local-mac-address "${mac_addr[@]}"

if [[ ${#bd_addr[@]} == 6 && ${bd_addr[*]} != '00 00 00 00 00 00' && ${bd_addr[*]} != 'ff ff ff ff ff ff' ]]; then
    fdtput -t bx "$tmp" "/soc@0/geniqup@4ac0000/serial@4a8c000/bluetooth" local-bd-address \
        "${bd_addr[5]}" "${bd_addr[4]}" "${bd_addr[3]}" "${bd_addr[2]}" "${bd_addr[1]}" "${bd_addr[0]}"
fi

mv -f "$tmp" "$dtb"
EOF

chmod 755 /usr/local/libexec/unoq-dtb-fixup

# patch DTB after kernel upgrade
cat > /etc/pacman.d/hooks/95-unoq-dtb-fixup.hook <<"EOF"
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = linux-aarch64

[Action]
Description = Patching DTB with factory Wi-Fi and BT addresses
When = PostTransaction
Exec = /usr/local/libexec/unoq-dtb-fixup
EOF

# patch DTB on first boot && reboot
cat > /etc/systemd/system/unoq-alarm-first-boot.service <<"EOF"
[Unit]
Description=unoq-alarm first boot service
RequiresMountsFor=/boot
ConditionPathExists=/boot/.firstboot
Before=NetworkManager.service bluetooth.service
SuccessAction=reboot

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/unoq-dtb-fixup
ExecStartPost=/usr/bin/rm /boot/.firstboot

[Install]
WantedBy=multi-user.target
EOF

systemctl enable unoq-alarm-first-boot.service
touch /boot/.firstboot

# board-specific boot configurations
install -d /etc/mkinitcpio.conf.d /etc/systemd/system.conf.d

# add GPU firmwares to initramfs
cat > /etc/mkinitcpio.conf.d/unoq.conf <<"EOF"
FILES+=(
    /usr/lib/firmware/qcom/a702_sqe.fw
    /usr/lib/firmware/qcom/qcm2290/a702_zap.mbn
)
EOF

cat > /etc/systemd/system.conf.d/unoq-watchdog.conf <<"EOF"
[Manager]
RebootWatchdogSec=30s
EOF

# enable mkinitcpio's drop-ins
sed -i "/^ALL_config=/s/^/# /" /etc/mkinitcpio.d/*.preset
mkinitcpio -P

lsinitcpio /boot/initramfs-linux.img > /run/initramfs-contents
for fw in qcom/a702_sqe.fw qcom/qcm2290/a702_zap.mbn; do
    grep -Fx "usr/lib/firmware/$fw" /run/initramfs-contents
done

# disable sd-boot random seed
SYSTEMD_RELAX_ESP_CHECKS=1 bootctl --esp-path=/boot --no-variables --random-seed=no install
systemctl mask systemd-boot-random-seed.service
rm -f /boot/loader/random-seed

install -d /boot/loader/entries
rm -f /boot/loader/entries/*.conf

cat > /boot/loader/loader.conf <<"EOF"
default 01-unoq.conf
timeout menu-hidden
console-mode keep
auto-entries no
auto-firmware no
EOF

cat > /boot/loader/entries/01-unoq.conf <<"EOF"
title   Arch Linux ARM
sort-key 01
linux   /Image
initrd  /initramfs-linux.img
devicetree /dtbs/qcom/qrb2210-arduino-imola.dtb
options root=PARTLABEL=rootfs rw rootwait console=ttyMSM0,115200 clk_ignore_unused pd_ignore_unused
EOF

cat > /boot/loader/entries/02-unoq-debug.conf <<"EOF"
title   Arch Linux ARM (Debug)
sort-key 02
linux   /Image
initrd  /initramfs-linux.img
devicetree /dtbs/qcom/qrb2210-arduino-imola.dtb
options root=PARTLABEL=rootfs rw rootwait console=ttyMSM0,115200 clk_ignore_unused pd_ignore_unused earlycon keep_bootcon ignore_loglevel loglevel=8 panic=0
EOF

cat > /etc/fstab <<"EOF"
LABEL=ALARM_ROOT / ext4 defaults,x-systemd.growfs 0 1
LABEL=ALARM_BOOT /boot vfat defaults 0 2
EOF

mkdir /run/unoq-build-info
pacman -Q > /run/unoq-build-info/installed-packages.txt
pacman -Qqe > /run/unoq-build-info/explicit-packages.txt

# remove machine identity/keyring/cache
gpgconf --homedir /etc/pacman.d/gnupg --kill all

rm -rf /etc/pacman.d/gnupg /var/cache/pacman/pkg
install -d -m 0700 /etc/pacman.d/gnupg
install -d /var/cache/pacman/pkg

rm -f /etc/ssh/ssh_host_* /var/lib/systemd/random-seed /root/.bash_history

truncate -s 0 /etc/machine-id
if [[ -f /var/lib/dbus/machine-id && ! -L /var/lib/dbus/machine-id ]]; then
    rm -f /var/lib/dbus/machine-id
    ln -s /etc/machine-id /var/lib/dbus/machine-id
fi
CHROOT

# restore original resolv.conf
rm -f "$ROOT/etc/resolv.conf"
mv "$BUILD/resolv.conf.original" "$ROOT/etc/resolv.conf"

cp "$ROOT"/run/unoq-build-info/*-packages.txt "$BUILD/build-info/"

unmount_root || die "Unmount failed"

log "Creating filesystem images"
rsync -rLt "$ROOT/boot/" "$BUILD/boot-stage/"
rm -rf -- "${ROOT:?}/boot"
mkdir -m 0755 "$ROOT/boot"

truncate -s "${ROOTFS_SIZE_MIB}M" "$BUILD/images/rootfs.img"
mkfs.ext4 -F -L ALARM_ROOT -E root_owner=0:0 -d "$ROOT" "$BUILD/images/rootfs.img"

truncate -s "${BOOTFS_SIZE_MIB}M" "$BUILD/images/efi.img"
mkfs.vfat -v -F 32 -n ALARM_BOOT "$BUILD/images/efi.img"

shopt -s dotglob
mcopy -s -i "$BUILD/images/efi.img" "$BUILD/boot-stage/"* ::/
shopt -u dotglob

fsck_return=0
fsck.ext4 -fy "$BUILD/images/rootfs.img" || fsck_return=$?
(( fsck_return < 4 )) || die "rootfs image fsck failed ($fsck_return)"
fsck.vfat -n "$BUILD/images/efi.img"

log "Generating GPT and QDL payloads"
platforms="$BUILD/qcom-ptool/platforms"
"$BUILD/.venv/bin/qcom-ptool" build \
    -I "$platforms" -I "$platforms/flavors" \
    --build-id "ArchLinuxARM-UNOQ-$(date -u +%Y%m%d)" \
    -o "$BUILD/generated" -v "$PTOOL_CONFIG" | tee "$BUILD/build-info/partition-layout.txt"

flash="$BUILD/release/flash"
mv -T "$BUILD/generated/unoq-alarm/emmc" "$flash"
rm -f -- "$flash"/rawprogram*_BLANK_GPT.xml "$flash"/rawprogram*_WIPE_PARTITIONS.xml "$flash"/wipe_rawprogram*.xml

cp -a --update=none-fail "$BUILD/firmware/Agatti_bootbinaries/." "$flash/"
cp --update=none-fail "$BUILD/firmware/unoq-bootloader-emmc-linux-251020/xbl_feature_config.elf" "$flash/"
cp --update=none-fail "$BUILD/firmware/unoq-bootloader-emmc-linux-251020/LICENSE" "$flash/LICENSE.qcom.txt"

# empty FAT32 image for dtb_a/b partitions
mkfs.vfat -v -F 32 -S 512 -C "$flash/dtb.bin" 65536
fsck.vfat -n "$flash/dtb.bin"

mv "$BUILD/images/"{efi,rootfs}.img "$BUILD/release/"

rm -rf -- "$ROOT" "$BUILD/boot-stage"

log "Packaging ALARM QDL image"
archive="$BUILD/ArchLinuxARM-UNOQ-aarch64-edk2-qdl-$(date -u +%Y%m%d).tar.zst"
tar -cf - -C "$BUILD/release" flash efi.img rootfs.img | zstd -T0 "-$ZSTD_LEVEL" -o "$archive.temp"

zstd -t "$archive.temp"
tar --zstd -tf "$archive.temp" > "$BUILD/build-info/image-contents.txt"

mv "$archive.temp" "$archive"

(cd "$BUILD" && sha256sum "${archive##*/}" > "${archive##*/}.sha256")

log "Build complete"
printf "Archive: %s\nChecksum: %s.sha256\nMetadata: %s/build-info\n" "$archive" "$archive" "$BUILD"
