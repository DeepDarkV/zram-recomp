#!/system/bin/sh
# KernelSU / Magisk module installer check for zram_recomp
KERNEL_RELEASE="6.12.69-android16-6-g43b5ab7e247d-abogki561813157-4k"
CZRAM_SHA256="c6f53e5b7dccdc20972d50ec6f54bbedfd865ac1709e96ead899c09ed29ede79"
QPACE_DRV_SHA256="aeffbf1e358043d11c741fd496b6ce4ef4a7712c09260dfa54f8bacce3287c2c"
QPACE_ZRAM_SHA256="29f3e83b3ae1145cafebe3b0e6aece2977d2ba2f68a2921389439cedbe5567a9"

ui_print "**********************************************"
ui_print " zram_recomp: qpace-lz4 + zstd recompression"
ui_print "**********************************************"
ui_print "- Device: $(getprop ro.product.model) ($(getprop ro.board.platform) / $(getprop ro.soc.model))"
CUR_KERNEL="$(uname -r)"
ui_print "- Running kernel: $CUR_KERNEL"
if [ "$CUR_KERNEL" != "$KERNEL_RELEASE" ]; then
  ui_print "! Kernel mismatch: built for $KERNEL_RELEASE"
  abort "! Refusing to install; remove any partial module files."
fi
for pair in "czram.ko:$CZRAM_SHA256" "qpace_drv.ko:$QPACE_DRV_SHA256" "qpace_zram.ko:$QPACE_ZRAM_SHA256"; do
  f="${pair%%:*}"; want="${pair#*:}"
  if [ ! -f "$MODPATH/$f" ]; then
    abort "! $f missing from package"
  fi
  got="$(sha256sum "$MODPATH/$f" 2>/dev/null | cut -d' ' -f1)"
  if [ "$got" != "$want" ]; then
    ui_print "! $f checksum mismatch: $got"
    abort "! Corrupted package, aborting."
  fi
done
ui_print "- Module + driver checksums OK"
ui_print "- Reboot to replace vendor zram with czram (qpace-lz4 + zstd)."
if [ "$(getprop ro.board.platform) $(getprop ro.soc.model)" != "canoe SM8850" ]; then
  ui_print "! Warning: scripts only act on canoe / SM8850; other devices will be skipped at boot."
fi
ui_print ""
