#!/system/bin/ash

# shellcheck shell=ash

MODPATH="${0%/*}"

osrelease="$(cat /proc/sys/kernel/osrelease)"
arch="$(uname -m)"

if [ -f "${MODPATH}/hybridmount-${arch}-${osrelease}.ko" ]
then
    /data/adb/ksud insmod "${MODPATH}/hybridmount-${arch}-${osrelease}.ko"
fi
