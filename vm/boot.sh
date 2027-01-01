#!/bin/sh
set -eu
cd /input
dos2unix init lab/lab.sh
chmod +x init
find . | cpio --quiet -o -H newc > /tmp/input.cpio
cat /boot/base.cpio /tmp/input.cpio > /tmp/initrd
rm /tmp/input.cpio
exec qemu-system-x86_64 -accel kvm -cpu host -smp 2 -m 3072 \
    -kernel /boot/vmlinuz-lts -initrd /tmp/initrd \
    -append 'console=ttyS0 quiet panic=1' -no-reboot -display none \
    -nodefaults -nic none -serial stdio -serial unix:/run/lab.sock,server=on,wait=off
