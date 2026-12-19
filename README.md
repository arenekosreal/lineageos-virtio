# How to build and run LineageOS in a QEMU Emulator

This project is based on https://wiki.lineageos.org/libvirt-qemu plus some quirks/workarounds found during playing.

Most of the quirks are implemented in the [lineageos-virtio.sh](./lineageos-virtio.sh), please check its comment for usage.

This is for LineageOS 24.0, may be compatible to future LineageOS versions, but not guaranteed.

This note assumes that you know basic knowledge about your distribution, e.g. how to install new programs.

## Get the source

### Install repo command

It should be packaged by your Distribution, using the package manager to install it.
e.g., `pacman -S repo` for archlinux. Or you can install it manually by following [here](https://gerrit.googlesource.com/git-repo#install).

### Initialize the repo

If you are using a mirror site, you'd better follow their comment to replace url below.

```
mkdir -p src
cd src
repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --git-lfs --no-clone-bundle
```

### Fetch the code

This needs about 400GB for LineageOS 24.0, it may be even larger in the future. Anyway, preparing 0.5TB seems to be enough for now.
If you use `--partial-clone` during initializing, this may needs less space.

```
repo sync
```

### De-bundle glibc

Due to LineageOS 24.0 use a [prebuilt glibc](https://github.com/LineageOS/android_prebuilts_bootmgr/tree/lineage-24.0/lib64), that is not compatible to our container.
You'll meet that the mtools complain about `Error converting to codepage 850 Invalid argument` during generating boot image.

The script in the repo provides a dirty but effective way to replace it with the glibc in the build environment, the conversion is completed successfully.

```
./lineageos-virtio.sh debundle-prebuilts
```

### Pull LFS contents

These contents include the [prebuilt chromium webview](https://github.com/LineageOS/android_external_chromium-webview_prebuilt_x86_64) in LineageOS 24.0. 
For arm64 architecture, it is [here](https://github.com/LineageOS/android_external_chromium-webview_prebuilt_arm64). They are needed during building the ROM.

The script in the repo provides a simple function to pull them all.

```
./lineageos-virtio.sh pull-lfs
```

## Make the builder

The build environment is an archlinux container based on `archlinux:multilib-devel` image. 
You need to install [buildah](https://github.com/podman-container-tools/buildah) to build it.

The script in the repo creates a container image from `archlinux:multilib-devel` and installs [aur/lineageos-devel](https://aur.archlinux.org/packages/lineageos-devel) plus some extra dependencies for virtio target specially.

```
./lineageos-virtio.sh make-builder
```

## Build the ROM

Building needs about 64GB RAM, if your computer is not power enough, you can try using swap to workaround it. 
Building LineageOS 24.0 with 16GB RAM and 64GB swap is tested.

The script in the repo runs the container image built in the previous step. It needs [podman](https://podman.io/) to run.
Use `--no-ab` flag to build a A-only variant, that needs less space.

```
./lineageos-virtio.sh run-os-builder
```

## Create disk

After a looooong time waiting, you should build LineageOS 24.0 successfully. It's time to prepare disks for vm.
LineageOS needs two disks: one is for system, the other is for user data. Just create them using `qemu-img` command.

For the system disk, allocating too much space is meaningless but a waste of space. The larger space does not seem to pass its preinstall_checker according to its [source](https://github.com/LineageOS/android_device_virt_virt-common/blob/lineage-24.0/services/preinstall_check/preinstall_check.cpp#L33).

If you did not use `--no-ab` flag above, you are using A/B partitions, allocate 13GB for system disk. For the A-only partitions, 5GB is enough.

For the user data, allocating it based on your plan. For the A-only partitions, 4GB is required to storage decompressed apex data, and you do not have extra space for your real data.
The size is larger if you use A/B partitions.

You may want to use qcow2's compression feature and disable cow for better performance on host filesystem like btrfs.

```
qemu-img create -f qcow2 -o nocow=on,compression_type=zstd system.qcow2 13G
qemu-img create -f qcow2 -o nocow=on,compression_type=zstd data.qcow2 128G
```

## Format disk

Their script seems broken, if you insert an empty system disk in the vm, the installer just refuses to launch.
The preinstall_checker fails to check partitions, partitioning manually is required here.

The script in the repo provides a function to format system disk to pass the preinstall_checker.
You must ensure correct partitions layout, e.g, use `--no-ab` if you are using A-only partitions.

```
./lineageos-virtio.sh format-system
```

## Install LineageOS

The built LineageOS has an installation media, which should be located at `src/out/target/product/<target>/`. 
It contains a Recovery for you to install the system.

For the x86_64 build, there are img and iso formats, but iso is not available for arm64 architecture.
Here is a simple table to compare them:

|Format|Supported Architectures|Can avoid using adb sideload|
|------|-----------------------|----------------------------|
|iso   |x86_64                 |Y                           |
|img   |x86_64, aarch64        |N                           |

You need to install [passt](https://passt.top/) for user mode networking if you use the script in the repo. 
Pass `--media` argument to the script to points to the installation media:

```
./lineageos-virtio.sh launch-lineageos --media /path/to/lineage-24.0-<date>-UNOFFICIAL-<target>.img
```

There are some other flags maybe useful for you, as their default values may be not suitable for your distribution.
You can adjust them yourself if needed. See the comment of the function for more info.

A QEMU instance should be started, and you are going to enter the GRUB, select `Install LineageOS 24.0` to enter the Recovery.

In the Recovery, select `Factory reset` -> `Format data/facory reset` -> `Format data` to format the data disk.

Then based on your partitions scheme, following steps:

### A-only partitions

Return to the main menu of Recovery, select `Apply update`, if using the ADB sideload method, sideload the `lineage-24.0-<date>-UNOFFICIAL-<target>.zip` or `lineage-<target>-ota.zip`.
Or just load the zip from the iso or virtiofs share.
You can connect through ADB only when the Recovery is waiting for the sideload package.

Then it is time to flash GApps if you need, just poweroff else.

### A/B partitions

Return to the main menu of Recovery, select `Apply update`, if using the ADB sideload method, sideload the `lineage-24.0-<date>-UNOFFICIAL-<target>.zip` or `lineage-<target>-ota.zip`.
Or just load the zip from the iso or virtiofs share.
You can connect through ADB only when the Recovery is waiting for the sideload package.

When the Recovery prompts you to reboot, select `Yes`, at the GRUB menu, select `Boot from disk`, this should let you boot into slot `b`'s Recovery. Flash the same update.
When the Recovery prompts you to reboot, select `Yes`, at the GRUB menu, select `Boot from disk`, this should let you boot into slot `a`'s Recovery. Flash GApps if needed.

If the Recovery failed to load due to `init_user0_failed` error, you can just try again or re-formatting data partition.
Then you should trigger a reboot automatically, at the GRUB menu, select `Boot from disk`, you can enter the slot `a`'s Recovery successfully.

After finished operating in slot `a`'s Recovery, you can just reboot, at the GRUB menu, select `Boot from disk`, too. 
In the GRUB menu's `Settings` entry, you can check current active slot and switch between slots.
Switch to slot `b` if the active slot is not `b`. Enter slot `b`'s Recovery, Flash GApps if needed.

Then you can poweroff and go to next section.

## Launch LineageOS

Just remove the `--media` argument..

```
./lineageos-virtio.sh launch-lineageos
```

## Root

This installation does not have the Boot Loader locked, just use the `boot.img` next to the installation media for patching, and flash it in the fastboot mode.
Select `Advanced` -> `Enter fastboot` in the Recovery to enter it. Using `fastboot -s tcp:127.0.0.1:5554 ...` to flash the patched image or reboot.
The active slot is `b` if you installed by following steps before.

For A-only partitions, the kernel seems to be 6.12, while the A/B partitions variant's kernel is 6.18 for LineageOS 24.0. 
Please note that the kernel used by virtio_x86_64 target is **NOT** a GKI kernel, that means most of the third-party kernel modules needs to be compiled manually.
Though you can use vanilla KernelSU's prebuilt module, just ensure KMI version matches the kernel's version.

### Hide /system modifications

It is recommended that you should use a vfs-based metamodule so the modifications to `/system` are harder to detect.
However, that means you may need to compile related kernel module yourself.

This repository contains patches to help you building [HybridMount](https://github.com/Hybrid-Mount/meta-hybrid_mount) v6.2.6's kernel module.
Just apply them on top of HybridMount's repository at v6.2.6, and build the vfs module using methods mentioned above.
Then you can package the built kernel module using the helper function:

```
./lineageos-virtio.sh pack-hybridmount-lkm
```

### Other leaks

If you use root detector app, you may find some points are detected.

#### Selinux

The `u:r:adbroot:s0` is LineageOS itself's shortcome, and is the part of [DirtySepolicy](https://github.com/LSPosed/DirtySepolicy). 

The `system_server` can execmem is introduced in `system/sepolicy/private/system_server.te`:

```
ifelse(target_requires_insecure_execmem_for_swiftshader, `true',
  `allow system_server self:process execmem;',
  on_physical_device(`neverallow system_server self:process execmem;'))
```

It can be a flag of vm.

#### LSPosed/Vector

See https://github.com/JingMatrix/Vector/issues/918

### Building out-of-tree kernel modules

There is a function in the script for that:

```
./lineageos-virtio.sh run-lkm-builder --module-src ./path/to/module/src
```

It builds kernel module against the kernel for your target, but it does not support bazel, it just runs `make modules` after environment variables are set.
You'll get built kernel module at its source directory.

## Native Bridge

If you are using x86_64 architecture and you need to install apk has aarch64 architecture only, you need to install a native bridge.

The LineageOS itself does not provide any native bridge in the system image, cause both libndk_translation and libhoudini are not redistributable.
You must extract it yourself from an existing system image and integrate it.

There is a function to automate this, but it extracts libndk_translation only:

```
./lineageos-virtio.sh extract-libndk_translation
```

Then you can get a KernelSU module to flash it in the manager. This module modifies `/system` partition, 
so you need a [metamodule](https://kernelsu.org/guide/metamodule.html) to apply it in KernelSU.
