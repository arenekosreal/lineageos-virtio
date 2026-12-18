# shellcheck shell=dash

mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc
if [ "$(getprop ro.dalvik.vm.native.bridge)" = "libndk_translation.so" ]
then
    if [ "$(getprop ro.dalvik.vm.isa.arm64)" = "x86_64" ] && [ -d /system/lib64/arm64 ]
    then
        cp /system/etc/binfmt_misc/arm64_exe /proc/sys/fs/binfmt_misc/register
        cp /system/etc/binfmt_misc/arm64_dyn /proc/sys/fs/binfmt_misc/register
    fi

    if [ "$(getprop ro.dalvik.vm.isa.arm)" = "x86" ] && [ -d /system/lib/arm ]
    then
        cp /system/etc/binfmt_misc/arm_exe /proc/sys/fs/binfmt_misc/register
        cp /system/etc/binfmt_misc/arm_dyn /proc/sys/fs/binfmt_misc/register
    fi
fi
