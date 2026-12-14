#!/bin/bash
export LD_LIBRARY_PATH=/tmp/qemu/usr/lib/x86_64-linux-gnu
export QEMU_AUDIO_DRV=none
exec /tmp/qemu/usr/bin/qemu-system-x86_64 \
  -accel tcg,thread=multi -machine pc -smp 2 -m 1024 \
  -bios /tmp/qemu/usr/share/seabios/bios.bin \
  -L /tmp/qemu/usr/share/qemu \
  -drive file=/tmp/owrt/owrt.img,format=raw,if=virtio,cache=unsafe \
  -netdev user,id=n0,net=1.1.1.0/24,hostfwd=tcp:127.0.0.1:8080-:80,hostfwd=tcp:127.0.0.1:2222-:22,guestfwd=tcp:1.1.1.100:443-cmd:/tmp/owrt/relay.sh \
  -device virtio-net-pci,netdev=n0 \
  -display none -vga none -monitor none \
  -serial pty
