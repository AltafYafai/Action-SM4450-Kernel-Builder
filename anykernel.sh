### AnyKernel3 install

# boot shell variables
BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;
NO_BLOCK_DISPLAY=1;
NO_MAGISK_CHECK=1;

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh;

# variables
supported=false
supported_kvers='5.10 6.1 6.6'

kernel_version=$(cat /proc/version | awk -F '-' '{print $1}' | awk '{print $3}' | cut -f1-2 -d'.')

for ver in $supported_kvers; do
  if [ "$kernel_version" == "$ver" ]; then
    supported=true
    break
  fi
done

if ! $supported; then
  abort "- Unsupported kernel version: $kernel_version, abort."
fi

# 1. Boot install (preserves existing boot ramdisk if present)
split_boot
if [ -f "split_img/ramdisk.cpio" ]; then
  unpack_ramdisk
  write_boot
else
  flash_boot
fi

# 2. Flash vendor_dlkm and dtbo if bundled (no-op if write_boot already flashed them)
flash_generic vendor_dlkm;
flash_generic dtbo;

# 3. Patch vendor_boot in-place: update dtb and dlkm modules while preserving ROM fstab/ramdisk
if [ -f "$AKHOME/dtb" ] || [ -d "$AKHOME/vendor_ramdisk_modules" ]; then
  vboot_block=""
  for path in /dev/block/by-name /dev/block/bootdevice/by-name; do
    for name in vendor_boot vendor_boot$SLOT; do
      if [ -e "$path/$name" ]; then
        vboot_block="$path/$name"
        break 2
      fi
    done
  done

  if [ -z "$vboot_block" ]; then
    abort "- vendor_boot partition could not be found. Aborting..."
  fi

  ui_print " " "Patching vendor_boot ($vboot_block)..."
  VBOOT_WORK="$AKHOME/vendor_boot_work"
  rm -rf "$VBOOT_WORK"
  mkdir -p "$VBOOT_WORK"
  cd "$VBOOT_WORK"

  dd if="$vboot_block" of=vendor_boot.img bs=1048576 || abort "- Failed to dump vendor_boot. Aborting..."
  "$BIN/magiskboot" unpack vendor_boot.img || abort "- Failed to unpack vendor_boot. Aborting..."

  if [ -f "$AKHOME/dtb" ]; then
    cp -f "$AKHOME/dtb" dtb
  fi

  if [ -d "$AKHOME/vendor_ramdisk_modules" ] && [ -n "$(ls -A "$AKHOME/vendor_ramdisk_modules" 2>/dev/null)" ]; then
    target_cpio=""
    if [ -f "vendor_ramdisk/dlkm.cpio" ]; then
      target_cpio="vendor_ramdisk/dlkm.cpio"
    else
      for cpio_file in vendor_ramdisk/*.cpio ramdisk.cpio; do
        [ -f "$cpio_file" ] || continue
        if "$BIN/magiskboot" cpio "$cpio_file" "exists lib/modules" 2>/dev/null; then
          target_cpio="$cpio_file"
          break
        fi
      done
    fi

    if [ -n "$target_cpio" ]; then
      ui_print " " "Updating first-stage modules in $target_cpio..."
      "$BIN/magiskboot" cpio "$target_cpio" "rm -r lib/modules" 2>/dev/null || true
      "$BIN/magiskboot" cpio "$target_cpio" "mkdir 0755 lib/modules" || abort "- Failed to create lib/modules in $target_cpio"
      for modfile in "$AKHOME/vendor_ramdisk_modules"/*; do
        [ -f "$modfile" ] || continue
        modname=$(basename "$modfile")
        "$BIN/magiskboot" cpio "$target_cpio" "add 0644 lib/modules/$modname $modfile" || abort "- Failed to add $modname to $target_cpio"
      done
    else
      ui_print " " "Warning: No dlkm ramdisk fragment found in vendor_boot; skipping module injection."
    fi
  fi

  "$BIN/magiskboot" repack vendor_boot.img new-vendor_boot.img || abort "- Failed to repack vendor_boot. Aborting..."

  vboot_part_sz=$(blockdev --getsize64 "$vboot_block" 2>/dev/null || echo 0)
  vboot_new_sz=$(wc -c < new-vendor_boot.img)
  if [ "$vboot_part_sz" -gt 0 ] && [ "$vboot_new_sz" -gt "$vboot_part_sz" ]; then
    abort "- Repacked vendor_boot ($vboot_new_sz bytes) exceeds partition size ($vboot_part_sz bytes)."
  fi

  blockdev --setrw "$vboot_block" 2>/dev/null || true
  cat new-vendor_boot.img /dev/zero > "$vboot_block" 2>/dev/null || true
  cd "$AKHOME"
  rm -rf "$VBOOT_WORK"
fi
## end install
