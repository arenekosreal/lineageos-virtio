#!/usr/bin/bash

# shellcheck disable=SC2064
# shellcheck disable=SC2312

# This script contains functions for building and running lineageos in qemu.
# Choose one of those methods to use:
# 1. Source this file, then use those functions. Not available for non-bash environment.
#   e.g;
#       source ./script.sh
#       function-name arguments...
# 2. Create symbolic link of this file in the function's name, then run the link.
#   e.g:
#       ln -sf script.sh function-name.sh
#       ./function-name.sh arguments...
# 3. Call this file with function name in the arguments.
#   e.g.: ./script.sh function-name arguments...

readonly __LINEAGEOS_VIRTIO_BUILDER_IMG_FROM=archlinux:multilib-devel
readonly __LINEAGEOS_VIRTIO_BUILDER_IMG=archlinux:lineageos-devel
readonly __LINEAGEOS_VIRTIO_SCRIPT="$0"
__LINEAGEOS_VIRTIO_SCRIPT_ABS="$(readlink -e "${__LINEAGEOS_VIRTIO_SCRIPT}")"
readonly __LINEAGEOS_VIRTIO_SCRIPT_ABS
readonly __LINEAGEOS_VIRTIO_MEMORY_SIZE=8G
readonly __LINEAGEOS_VIRTIO_SMP=4
__LINEAGEOS_VIRTIO_DIR="$(dirname "$0")"
readonly __LINEAGEOS_VIRTIO_DIR
readonly -a __LINEAGEOS_VIRTIO_VIRTIO_PKGS=(glslang meson python-mako python-packaging python-yaml qemu-img)

# __lineageos_virtio_clone_aur $pkgbase
function __lineageos_virtio_clone_aur() {
    mkdir -p ./aur
    if [[ -d "./aur/${1}/.git" ]]
    then
        git -C "./aur/${1}" pull
    else
        git clone "https://aur.archlinux.org/${1}.git" "./aur/${1}"
    fi
}

# __lineageos_virtio_setup_container $container
function __lineageos_virtio_setup_container() {
    if [[ -n "${MIRROR}" ]]
    then
        echo "Adding ${MIRROR} as the mirror to the builder container..."
        buildah run "${1}" -- sh -c "echo Server = ${MIRROR}/\\\$repo/os/\\\$arch > /etc/pacman.d/mirrorlist"
    fi
    buildah run "${1}" -- pacman-key --init
    buildah run "${1}" -- pacman-key --populate archlinux
    buildah run "${1}" -- pacman -Syu --noconfirm
    buildah run "${1}" -- useradd --home-dir /build --uid "${UID}" --create-home --shell /usr/bin/nologin --user-group builder
    buildah run "${1}" -- sh -c "echo 'builder ALL = NOPASSWD: /usr/bin/pacman' > /etc/sudoers.d/99-builder"
}

# __lineageos_virtio_build_pkgbuild $input_dir $depends... $makedepends...
function __lineageos_virtio_build_pkgbuild() {
    local container
    container=$(buildah from --network=pasta:-T,auto,-t,auto,-U,auto,-u,auto --volume "${1}:/startdir" "${__LINEAGEOS_VIRTIO_BUILDER_IMG_FROM}")
    __lineageos_virtio_setup_container "${container}"
    shift
    if [[ $# -gt 0 ]]
    then
        echo "Installing $* into container..."
        buildah copy "${container}" "${@}" /
        buildah run "${container}" -- find / -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -exec pacman -U --noconfirm {} +
    fi
    buildah run --user builder --workingdir /startdir --env BUILDDIR=/build --env PKGDEST=/build --env SRCDEST=/build "${container}" -- \
        makepkg --sync --skippgpcheck --noconfirm
    buildah run "${container}" -- find /build -type f -name '*.pkg.tar.*' -exec cp -t /startdir {} +
    buildah rm "${container}"
}

# __lineageos_virtio_build_aur $pkgbase $depends... $makedepends...
function __lineageos_virtio_build_aur() {
    local pkgbase="${1}"
    __lineageos_virtio_clone_aur "${pkgbase}"
    shift
    __lineageos_virtio_build_pkgbuild "./aur/${pkgbase}" "${@}"
}

# __lineageos_virtio_build_builder_image $depends...
function __lineageos_virtio_build_builder_image() {
    local container
    container="$(buildah from --network=pasta:-T,auto,-t,auto,-U,auto,-u,auto "${__LINEAGEOS_VIRTIO_BUILDER_IMG_FROM}")"
    __lineageos_virtio_setup_container "${container}"
    buildah copy "${container}" "${@}" /
    buildah run "${container}" -- find / -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -exec pacman -U --noconfirm {} +
    buildah run "${container}" -- pacman -S "${__LINEAGEOS_VIRTIO_VIRTIO_PKGS[@]}" --noconfirm
    buildah run "${container}" -- pacman -S ccache --asdeps --noconfirm
    buildah run "${container}" -- rm -rf /var/cache/pacman/pkg /etc/pacman.d/gnupg
    buildah run "${container}" -- find / -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -delete
    buildah config --user builder --workingdir /build "${container}"
    buildah commit --rm "${container}" "${__LINEAGEOS_VIRTIO_BUILDER_IMG}"
}

# __lineageos_virtio_unshare_run $commands...
function __lineageos_virtio_unshare_run() {
    if command -v podman > /dev/null
    then
        podman unshare -- "${@}" &
        trap "kill $!" ERR
    elif command -v unshare > /dev/null
    then
        unshare -r --map-auto -- "${@}" &
        trap "kill $!" ERR
    else
        echo "Unable to find suitable command to launch given commands in unshare mode."
        echo "Ensure you have systemd-run, podman or unshare installed."
        return 1
    fi
}

# __lineageos_virtio_find_first_empty_nbd
function __lineageos_virtio_find_first_empty_nbd() {
    local i=0
    while [[ -b "/dev/nbd${i}" ]] && [[ -f "/sys/class/block/nbd${i}/pid" ]]
    do
        i=$((i + 1))
    done
    if ! [[ -b "/dev/nbd${i}" ]]
    then
        return 1
    fi
    echo "/dev/nbd${i}"
}

# Debundle libc and other libs so the system one is used.
# To let mtools convert to correct codepage
# Dependencies:
#   coreutils findutils
# Arguments:
#   --src: The path to the source directory.
#           Defaults to `./src`.
function debundle-prebuilts() {
    local src=./src
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --src)
                src="${2}"
                shift 2
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    local target replacement
    while read -r target
    do
        replacement="/lib64/$(basename "${target}")"
        if [[ -e "${replacement}" ]]
        then
            echo "Replacing ${target} with ${replacement}..."
            ln -sf "${replacement}" "${target}"
        fi
    done < <(find "${src}/prebuilts/bootmgr/lib64" -mindepth 1 -maxdepth 1 -type f)
}

# Pull Git LFS objects required by building virtio target
# Dependencies:
#   findutils git git-lfs
# Arguments:
#   --src: The path to the source directory.
#           Defaults to `./src`.
function pull-lfs() {
    local src=./src
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --src)
                src="${2}"
                shift 2
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    find "${src}/external/chromium-webview/prebuilt" -mindepth 1 -type f -name '.lfsconfig' \
        -execdir git lfs install --local \; \
        -execdir git lfs pull \;
}

# Create container image for building lineageos
# Dependencies:
#   findutils git buildah
function make-builder() {
    local -a depends=()
    __lineageos_virtio_build_aur lib32-ncurses5-compat-libs
    __lineageos_virtio_build_aur ncurses5-compat-libs
    readarray -t -O "${#depends[@]}" depends < <(find "./aur/lib32-ncurses5-compat-libs" "./aur/ncurses5-compat-libs" \
        -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -not -name "*-debug-*.pkg.tar.*")
    __lineageos_virtio_build_aur aosp-devel "${depends[@]}"
    readarray -t -O "${#depends[@]}" depends < <(find "./aur/aosp-devel" \
        -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -not -name "*-debug-*.pkg.tar.*")
    __lineageos_virtio_build_aur xml2
    readarray -t -O "${#depends[@]}" depends < <(find "./aur/xml2" \
        -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -not -name "*-debug-*.pkg.tar.*")
    __lineageos_virtio_build_aur lineageos-devel "${depends[@]}"
    readarray -t -O "${#depends[@]}" depends < <(find "./aur/lineageos-devel" \
        -mindepth 1 -maxdepth 1 -type f -name "*.pkg.tar.*" -not -name "*-debug-*.pkg.tar.*")
    __lineageos_virtio_build_builder_image "${depends[@]}"
}

# Run the container image to build lineageos
# Dependencies:
#   coreutils podman
# Arguments:
#   --no-ab: Disable A/B partition scheme.
#   --no-ccache: Disable using ccache to speed up future building.
#   --src: The path to the source directory.
#           Defaults to `./src`.
# Arguments after -- are passed to build script directly.
function run-os-builder() {
    local src=./src target
    export USE_CCACHE=true
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --no-ab)
                export AB_OTA_UPDATER=false
                shift
                ;;
            --no-ccache)
                unset USE_CCACHE
                shift
                ;;
            --src)
                src="${2}"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    podman run --rm --interactive --tty --userns=keep-id \
        --network=pasta:-T,auto,-t,auto,-U,auto,-u,auto \
        --volume "${src}:/build" \
        --volume "${__LINEAGEOS_VIRTIO_SCRIPT_ABS}:/build-lineageos.sh" \
        --env AB_OTA_UPDATER \
        --env USE_CCACHE \
        "${__LINEAGEOS_VIRTIO_BUILDER_IMG}" /build-lineageos.sh "$@"
}

# Build lineageos
# This function should be run in the builder image.
# Dependencies:
#   <tools in the runner image>
# Arguments:
#   --target: The target to build.
#               Defaults to `virtio_x86_64`.
#   --build-type: The build type of target.
#               Defaults to `user`.
#   --sub-target: The sub target to build.
# Arguments after -- are passed to build command directly.
function build-lineageos() {
    local target=virtio_x86_64 build_type=user sub_target
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --target)
                target="${2}"
                shift 2
                ;;
            --build-type)
                build_type="${2}"
                shift 2
                ;;
            --sub-target)
                sub_target="${2}"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    (
        source build/envsetup.sh
        croot
        breakfast "${target}" "${build_type}"
        [[ -n "${sub_target}" ]] && breakfast "${sub_target}" "${build_type}"
        m espimage-install "$@"
        [[ "${target}" == virtio_x86_64* ]] && m isoimage-install "$@"
    )
}

# Create and format partitions for passing preinstall_checker
# The built-in scripts seems broken on LineageOS 24.0
# *NOTE:* This function needs root permission!
# Recommended disk size: 5G for non-A/B, 13G for A/B.
# Dependencies:
#   util-linux qemu-img gptfdisk dosfstools kmod
# Arguments:
#   --disk: The path to the disk image.
#           Defaults to `system.qcow2`.
#   --format: The format of the disk image.
#           Defaults to `qcow2`.
#   --no-ab: Disable A/B partition scheme.
function format-system() {
    local disk=system.qcow2 format=qcow2 ab=true
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --disk)
                disk="${2}"
                shift 2
                ;;
            --format)
                format="${2}"
                shift 2
                ;;
            --no-ab)
                ab=false
                shift
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    local target
    case "${format}" in
        raw)
            target="$(losetup -f)"
            losetup -P "${target}" "${disk}"
            trap "losetup -d ${target}" ERR EXIT
            ;;
        qcow2)
            modprobe nbd
            target="$(set -e ; __lineageos_virtio_find_first_empty_nbd)"
            qemu-nbd --connect "${target}" "${disk}"
            trap "qemu-nbd --disconnect ${target}" ERR EXIT
            ;;
        *)
            echo "Unknown format, only raw and qcow2 are supported."
            return 1
            ;;
    esac
    # device/virt/virt-common/configs/scripts/create_partition_table.sh
    # device/virt/virt-common/configs/init/init.recovery.virt.rc
    if "${ab}"
    then
        sgdisk --zap-all \
            --new=1:0:+128M     --typecode=1:ef00   --change-name=1:EFI \
            --new=2:0:+12G                          --change-name=2:super \
            --new=3:0:+1M                           --change-name=3:misc \
            --new=4:0:+16M                          --change-name=4:persist \
            --new=5:0:+32M                          --change-name=5:metadata \
            --new=6:0:+128M                         --change-name=6:firmware \
            --new=7:0:+100M                         --change-name=7:vendor_boot_a \
            --new=8:0:+100M                         --change-name=8:vendor_boot_b \
            --new=9:0:+80M                          --change-name=9:boot_a \
            --new=10:0:+80M                         --change-name=10:boot_b \
            --new=11:0:+4M      --typecode=11:ef02  --change-name=11:BIOS \
            "${target}"
        mkfs.vfat -F32 "${target}p4" -n PERSIST # grub needs search.fs_label PERSIST
        mkfs.vfat -F32 "${target}p6"
    else
        sgdisk --zap-all \
            --new=1:0:+256M     --typecode=1:ef00   --change-name=1:EFI \
            --new=2:0:+4G                           --change-name=2:super \
            --new=3:0:+1M                           --change-name=3:misc \
            --new=4:0:+32M                          --change-name=4:metadata \
            --new=5:0:+50M                          --change-name=5:cache \
            --new=6:0:+64M                          --change-name=6:boot \
            --new=7:0:+64M                          --change-name=7:recovery \
            --new=8:0:+128M                         --change-name=8:firmware \
            --new=9:0:+16M                          --change-name=9:persist \
            --new=10:0:+4M      --typecode=10:ef02  --change-name=10:BIOS \
            --new=11:0:+100M                        --change-name=11:vendor_boot \
            "${target}"
        mkfs.vfat "${target}p8"
    fi
    mkfs.vfat -F32 "${target}p1"
}

# Launch the QEMU to run built lineageos.
# Dependencies:
#   coreutils passt virtiofsd
#   qemu-system-x64(x86_64 only) edk2-ovmf(x86_64 only)
#   qemu-system-aarch64(aarch64 only) edk2-aarch64(aarch64 only)
#   podman OR util-linux
# Arguments:
#   --media: The path to the installation media.
#   --system-format: The format of system disk file, raw or qcow2.
#           Defaults to `qcow2`.
#   --system: The path to the system disk file.
#           Defaults to `system.qcow2`.
#   --data-format: The format of data disk file, raw or qcow2.
#           Defaults to `qcow2`.
#   --data: The path to the data disk file.
#           Defaults to `data.qcow2`.
#   --arch: The architecture to emulate.
#           Defaults to host architecture returned by `uname -m`.
#   --uefi-code: The path to the UEFI firmware.
#           Defaults to `/usr/share/edk2/aa64/QEMU_EFI.fd` for aarch64 architecture, `/usr/share/edk2/x64/OVMF_CODE.4m.fd` for x86_64 architecture.
#   --uefi-vars-template: The path to the template of UEFI vars.
#           Defaults to `/usr/share/edk2/aa64/QEMU_VARS.fd` for aarch64 architecture, `/usr/share/edk2/x64/OVMF_VARS.4m.fd` for x86_64 architecture.
#   --uefi-vars: The path to the UEFI vars.
#           Defaults to `nvram.fd`.
#   --share: The path to the directory to be shared through virtiofs to vm.
#   --virtiofsd: The path to the executable file of virtiofsd.
#           Defaults to `/usr/lib/virtiofsd`.
#   --smp: The number of CPU cores of the vm.
#           Defaults to `4`.
#   --memory-size: The size of RAM of the vm.
#           Defaults to `8G`.
function launch-lineageos() {
    local media system_format=qcow2 system=system.qcow2 data_format=qcow2 data=data.qcow2
    local arch uefi_code uefi_vars_template uefi_vars=nvram.fd share virtiofsd=/usr/lib/virtiofsd
    local memory_size="${__LINEAGEOS_VIRTIO_MEMORY_SIZE}" smp="${__LINEAGEOS_VIRTIO_SMP}"
    local vhost_user_fs_suffix
    arch="$(uname -m)"
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --media)
                media="${2}"
                shift 2
                ;;
            --system-format)
                system_format="${2}"
                shift 2
                ;;
            --system)
                system="${2}"
                shift 2
                ;;
            --data-format)
                data_format="${2}"
                shift 2
                ;;
            --data)
                data="${2}"
                shift 2
                ;;
            --arch)
                arch="${2}"
                shift 2
                ;;
            --uefi-code)
                uefi_code="${2}"
                shift 2
                ;;
            --uefi-vars-template)
                uefi_vars_template="${2}"
                shift 2
                ;;
            --uefi-vars)
                uefi_vars="${2}"
                shift 2
                ;;
            --share)
                share="${2}"
                shift 2
                ;;
            --virtiofsd)
                virtiofsd="${2}"
                shift 2
                ;;
            --smp)
                smp="${2}"
                shift 2
                ;;
            --memory-size)
                memory_size="${2}"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    case "${arch}" in
        aarch64)
            [[ -z "${uefi_code}" ]] && uefi_code=/usr/share/edk2/aa64/QEMU_EFI.fd
            [[ -z "${uefi_vars_template}" ]] && uefi_vars_template=/usr/share/edk2/aa64/QEMU_VARS.fd
            vhost_user_fs_suffix=-device
            ;;
        x86_64)
            [[ -z "${uefi_code}" ]] && uefi_code=/usr/share/edk2/x64/OVMF_CODE.4m.fd
            [[ -z "${uefi_vars_template}" ]] && uefi_vars_template=/usr/share/edk2/x64/OVMF_VARS.4m.fd
            vhost_user_fs_suffix=-pci
            ;;
        *)
            echo "Unknown architecture ${arch}, only aarch64 and x86_64 are supported."
            return 1
    esac
    qemu_args=( -machine "q35"
                -cpu "host"
                -smp "${smp}"
                -m "size=${memory_size}"
                -accel "kvm"

                -object "memory-backend-memfd,id=memfd0,share=on,size=${memory_size}"
                -numa "node,memdev=memfd0"
                -device "virtio-gpu-gl"
                -display "sdl,gl=on,show-cursor=on"
                -vga "none"
                -device "qemu-xhci"
                -device "virtio-keyboard"
                -device "virtio-tablet"
                -device "virtio-rng"

                -netdev "passt,id=net0,vhost-user=on,tcp-ports=5554,tcp-ports=5555"
                -device "virtio-net,netdev=net0"

                -audiodev "pipewire,id=audio0"
                -device "virtio-sound,audiodev=audio0"

                -chardev "stdio,mux=on,signal=off,id=char0"
                -object "monitor-hmp,id=hmp0,chardev=char0,readline=on"
                -device "virtio-serial"
                -device "virtconsole,chardev=char0,name=org.lineageos.virtio.shell"     # hvc0 used for interacting with the Android shell environment.
                -device "virtconsole,chardev=char0,name=org.lineageos.virtio.logcat"    # hvc1 used for printing Android logcat messages.
                -serial "chardev:char0"                                                 # ttyS0/ttyAMA0 used for interacting with the GRUB text menu and for printing kernel messages.

                -drive "if=pflash,format=raw,file=${uefi_code},readonly=on"
                -drive "if=pflash,format=raw,file=${uefi_vars}"
                -drive "if=virtio,format=${system_format},file=${system},index=0"
                -drive "if=virtio,format=${data_format},file=${data},index=1")
    if [[ -e "${media}" ]]
    then
        case "${media}" in
            *.img)
                qemu_args+=(-drive "if=none,format=raw,file=${media},readonly=on,node-name=file0"
                            -device "usb-storage,drive=file0")
                ;;
            *.iso)
                qemu_args+=(-drive "if=ide,format=raw,file=${media},media=cdrom")
                ;;
            *)
                echo "Unknown installation media format."
                return 1
        esac
        if [[ ! -e "${uefi_vars}" ]]
        then
            cp "${uefi_vars_template}" "${uefi_vars}"
        fi
    fi
    if [[ -d "${share}" ]]
    then
        local virtiofsd_socket="${XDG_RUNTIME_DIR:-/run/user/${UID}}/lineageos-virtiofsd.socket"
        __lineageos_virtio_unshare_run \
            "${virtiofsd}" --socket-path="${virtiofsd_socket}" \
                            --shared-dir="${share}" \
                            --sandbox=chroot \
                            --posix-acl=auto \
                            --xattr \
                            --security-label=auto
        qemu_args+=(-chardev "socket,id=char1,path=${virtiofsd_socket}"
                    -device "vhost-user-fs${vhost_user_fs_suffix},chardev=char1,tag=share")
    fi
    "qemu-system-${arch}" "${qemu_args[@]}" "${@}"
}

# Extract libndk_translation from AVD system image and generate a KernelSU Module.
# Dependencies:
#   python python-ext4 7zip android-tools curl coreutils grep
# Arguments:
#   --arch: The architecture of system.
#       Defaults to host architecture returned by `uname -m`.
#   --api: The api level of Android.
#       Defaults to 37.0.
#   --rev: The rev of system image.
#       Defaults to 08.
# The rev itself is meaningless, it is meaningful when combining with the api level.
# The api level is mapped from LineageOS version.
# Your rev must download image that contains `google_apis` tag.
# e.g.: the rev mapped to sdk component `system-images;android-<api-level>;google_apis;x86_64`.
# Check https://dl.google.com/android/repository/sys-img/google_apis/sys-img2-3.xml to get the rev.
function extract-libndk_translation() {
    local rev=08 arch api=37.0
    arch="$(uname -m)"
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --arch)
                arch="${2}"
                shift 2
                ;;
            --api)
                api="${2}"
                shift 2
                ;;
            --rev)
                rev="${2}"
                shift 2
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    local android_arch
    case "${arch}" in
        x86_64)
            android_arch=x86_64
            ;;
        aarch64)
            echo "No libndk_translation for aarch64."
            return 2
            ;;
        *)
            echo "Unknown architecture ${arch}."
            return 1
    esac
    local -r workdir=workdir-libndk_translation
    mkdir -p "${workdir}"
    local remote_name="${android_arch}-${api}_r${rev}.zip"
    if ! [[ -e "${workdir}/${remote_name}" ]]
    then
        local url="https://dl.google.com/android/repository/sys-img/google_apis/${remote_name}"
        echo "Downloading from ${url}..."
        curl -L -O -C - --output-dir "${workdir}" "${url}"
    fi
    7z e -o"${workdir}" -y "${workdir}/${remote_name}" "${android_arch}/system.img"
    7z e -o"${workdir}" -y "${workdir}/system.img" 1.super.img
    lpunpack --partition=system --partition=vendor "${workdir}/1.super.img" "${workdir}/super"
    rm -rf "${workdir}/system"
    7z x -o"${workdir}" -y -r -x"!*alarm*" "${workdir}/super/system.img" '*ndk_translation*' '*arm*' '*berberis*'
    7z x -o"${workdir}/super" -y -r "${workdir}/super/system.img" "system/build.prop" "system/**/build.prop"
    7z x -o"${workdir}/super/vendor" -y -r "${workdir}/super/vendor.img" "build.prop" "**/build.prop"
    cat > "${workdir}/module.prop" << EOF
id=libndk_translation
name=libndk_translation Native Bridge
version=${api}.r${rev}
versionCode=${api//./}${rev}
author=LineageOS virtio_x86_64 user
description=libndk_translation native bridge for virtio x86_64 device
EOF
    shopt -s globstar
    grep -E '(arm|translation|bridge|berberis)' -h "${workdir}/super/"**"/build.prop" | grep -v -E "(^#|alarm)" > "${workdir}/system.prop"
    local _generated_prop
    _generated_prop=$(grep ro.system.product.cpu.abilist "${workdir}/system.prop" | sed 's/system.//')
    echo "${_generated_prop}" >> "${workdir}/system.prop"

    cp "${__LINEAGEOS_VIRTIO_DIR}/modules/libndk_translation"/*.sh "${workdir}"
    cat > "${workdir}/customize.sh" << EOF
# shellcheck shell=ash

if test "\${ARCH}" != "x64"
then
    abort "This module only supports architecture x86_64."
fi

if test "\${API}" != "${api%%.0*}"
then
    abort "This module only supports API level ${api}."
fi

if test -f "/data/adb/modules/zygisk-assistant/module.prop" && ! test -f "/data/adb/modules/zygisk-assistant/disable"
then
    ui_print "Zygisk Assistant is known to break nativebridge execution."
    ui_print "See also: https://github.com/Ikalus1988/MisakaNet/blob/main/lessons/contrib/zygiskassistant-breaks-houdini-arm-translation-on-mumu.md"
fi

ui_print "Do not forget to disable umounting modules for apps need this translation framework."

# Generated by:
# python ${__LINEAGEOS_VIRTIO_DIR}/dump-perms.py" --directory "${workdir}/system" --image "${workdir}/super/system.img" --ignore-depth 2 \\
        --format-str 'set_perm "\${{MODPATH}}/{path}" "{uid}" "{gid}" "{mode}" "{selinux}"' >> "${workdir}/customize.sh"

EOF
    # shellcheck disable=SC2016
    python "${__LINEAGEOS_VIRTIO_DIR}/dump-perms.py" --directory "${workdir}/system" --image "${workdir}/super/system.img" --ignore-depth 2 \
        --format-str 'set_perm "${{MODPATH}}/{path}" "{uid}" "{gid}" "{mode}" "{selinux}"' >> "${workdir}/customize.sh"
    (
        cd "${workdir}"
        rm -f "../libndk_translation-${api}.r${rev}.zip"
        7z a -tzip -mx=0 -y "../libndk_translation-${api}.r${rev}.zip" system module.prop system.prop customize.sh service.sh
    )
}

# Run the container image to build kernel modules.
# Dependencies:
#   coreutils podman
# Arguments:
#   --arch: The architecture of built module.
#       Defaults to host architecture returned by `uname -m`.
#   --src: The path to the source directory.
#       Defaults to `./src`.
#   --module-src: The path to the module's source directory.
# Arguments after -- are passed to build script directly.
function run-lkm-builder() {
    local src=./src module_src arch
    arch="$(uname -m)"
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --arch)
                arch="${2}"
                shift 2
                ;;
            --src)
                src="${2}"
                shift 2
                ;;
            --module-src)
                module_src="${2}"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    if [[ ! -d "${module_src}" ]] || [[ ! -f "${module_src}/Makefile" ]]
    then
        echo "Invalid module source path ${module_src}."
        return 1
    fi
    podman run --rm --interactive --tty --userns=keep-id \
        --network=pasta:-T,auto,-t,auto,-U,auto,-u,auto \
        --volume "${src}:/build" \
        --volume "${module_src}:/module" \
        --volume "${__LINEAGEOS_VIRTIO_SCRIPT_ABS}:/build-lkm.sh" \
        --env CROSS_COMPILE \
        --env ARCH \
        "${__LINEAGEOS_VIRTIO_BUILDER_IMG}" /build-lkm.sh "$@"
}

# Build kernel module
# This function should be run in the builder image.
# Dependencies:
#   <tools in the runner image>
# Arguments:
#   --target: The target to build.
#               Defaults to `virtio_x86_64`.
#   --build-type: The build type of target.
#               Defaults to `user`.
#   --sub-target: The sub target to build.
#   --module-src: The path to the module's source directory.
# Arguments after -- are passed to build command directly.
function build-lkm() {
    local target=virtio_x86_64 build_type=user sub_target
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --target)
                target="${2}"
                shift 2
                ;;
            --build-type)
                build_type="${2}"
                shift 2
                ;;
            --sub-target)
                sub_target="${2}"
                shift 2
                ;;
            --module-src)
                module_src="${2}"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    local clang_arch rust_arch kernel_build_tools_arch builder_arch
    builder_arch="$(uname -m)"
    case "${builder_arch}" in
        x86_64)
            clang_arch=x86
            rust_arch=x86
            kernel_build_tools_arch=x86
            ;;
        *)
            clang_arch="${builder_arch}"
            rust_arch="${builder_arch}"
            kernel_build_tools_arch="${builder_arch}"
            ;;
    esac
    (
        source build/envsetup.sh
        croot
        breakfast "${target}" "${build_type}"
        [[ -n "${sub_target}" ]] && breakfast "${sub_target}" "${build_type}"
        export PATH="/build/prebuilts/clang/host/linux-${clang_arch}/${LLVM_AOSP_PREBUILTS_VERSION}/bin:/build/prebuilts/rust-toolchain/linux-${rust_arch}/${RUST_AOSP_PREBUILTS_VERSION}/bin:/build/prebuilts/kernel-build-tools/linux-${kernel_build_tools_arch}/bin:${PATH}"
        export LLVM=1
        export LLVM_IAS=1
        make -C kernel/virt/virtio O=${OUT}/obj/KERNEL_OBJ M="/module" modules "$@"
    )
}

# Pack HybridMount's vfs module and generate a KernelSU module.
# Dependencies:
#   coreutils 7zip
# Arguments:
#   --arch: The architecture of built module.
#       Defaults to host architecture returned by `uname -m`.
#   --module: The path to the built module.
#       Defaults to `./hybridmount/module/vfs/src/hybridmount.ko`.
function pack-hybridmount-lkm() {
    local arch module=./hybridmount/module/vfs/src/hybridmount.ko
    arch="$(uname -m)"
    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            --arch)
                arch="${2}"
                shift 2
                ;;
            --module)
                module="${2}"
                shift 2
                ;;
            *)
                echo "Unknown argument ${1}."
                return 1
        esac
    done
    if [[ "${module}" != **/*.ko ]] || ! [[ -f "${module}" ]]
    then
        echo "Invalid module file ${module}."
        return 1
    fi
    local workdir=workdir-hybridmount-vfs
    mkdir -p "${workdir}"
    local kver modver
    kver="$(modinfo -F vermagic "${module}" | cut -d " " -f 1)"
    modver="$(modinfo -F version "${module}")"
    cp "${module}" "${workdir}/hybridmount-${arch}-${kver}.ko"
    cat > "${workdir}/module.prop" << EOF
id=hybridmount-vfs
name=VFS kernel module for HybridMount.
version=${kver}+${modver}
versionCode=$(date -u "+%s")
author=LineageOS virtio_x86_64 user
description=VFS kernel module for HybridMount on virtio x86_64 device
EOF
    cp "${__LINEAGEOS_VIRTIO_DIR}/modules/hybridmount-vfs/"*.sh "${workdir}"
    (
        cd "${workdir}"
        rm -f "../hybridmount-vfs-${kver}+${modver}.zip"
        7z a -tzip -mx=0 -y "../hybridmount-vfs-${kver}+${modver}.zip" "hybridmount-${arch}-${kver}.ko" module.prop post-fs-data.sh
    )
}

set -e -o pipefail
if [[ "${__LINEAGEOS_VIRTIO_SCRIPT}" == "${BASH_SOURCE[0]}" ]]
then
    possible_cmds=("$(basename "${__LINEAGEOS_VIRTIO_SCRIPT}" .sh)" "${1}")
    for cmd in "${possible_cmds[@]}"
    do
        if [[ "${cmd}" =~ ^[a-z] ]] && [[ "$(type -t "${cmd}" || true )" == function ]]
        then
            echo "Invoking ${cmd} ${*}..."
            "${cmd}" "${@}"
            exit
        fi
        shift
    done
    echo "Unable to find correct command."
    exit 1
fi
