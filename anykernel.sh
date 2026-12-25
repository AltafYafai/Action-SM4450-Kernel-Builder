### AnyKernel3 install (AOSPA calcite-6.6 / sky)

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
supported_kvers='6.6'

kernel_version=$(cat /proc/version | awk -F '-' '{print $1}' | awk '{print $3}' | cut -f1-2 -d'.')

for ver in $supported_kvers; do
  if [ "$kernel_version" == "$ver" ]; then
    supported=true
    break
  fi
done

if ! $supported; then
  abort "- Unsupported kernel version: $kernel_version (AOSPA 6.6 required), abort."
fi

# Helper: flash dynamic ext4 DLKM partition in-place when it fits (avoids double lptools replace in super),
# otherwise fall back to AK3's flash_generic (which handles AVB patching & resizing).
flash_dlkm_safe() {
  local part="$1"
  local img="$AKHOME/${part}.img"
  [ -f "$img" ] || return 0
  [ -f "${AKHOME}/${part}_flashed" ] && return 0

  local blk=""
  local p name
  for p in /dev/block/mapper /dev/block/by-name /dev/block/bootdevice/by-name; do
    for name in "$part" "${part}${SLOT}"; do
      if [ -e "$p/$name" ]; then
        blk="$p/$name"
        break 2
      fi
    done
  done

  if [ -z "$blk" ]; then
    ui_print " " "Warning: $part partition not found; skipping."
    return 0
  fi

  local flags=""
  if [ "$p" == "/dev/block/mapper" ] && [ ! "$NO_VBMETA_PARTITION_PATCH" ]; then
    flags=$(httools_static disable-flags 2>/dev/null || echo "")
  fi

  local imgsz partsz
  imgsz=$(wc -c < "$img")
  partsz=$(blockdev --getsize64 "$blk" 2>/dev/null || echo 0)

  if [ "$flags" != "enabled" ] && [ "$partsz" -gt 0 ] && [ "$imgsz" -le "$partsz" ]; then
    ui_print " " "Flashing $part ($imgsz / $partsz bytes)..."
    httools_static umount "$part" 2>/dev/null || true
    umount "$blk" 2>/dev/null || umount "/$part" 2>/dev/null || true
    local isro
    isro=$(blockdev --getro "$blk" 2>/dev/null || echo 0)
    blockdev --setrw "$blk" 2>/dev/null || true
    dd if="$img" of="$blk" bs=1048576 || abort "- Failed to write $part image!"
    sync
    [ "$isro" != "0" ] && blockdev --setro "$blk" 2>/dev/null || true
    touch "${AKHOME}/${part}_flashed"
  else
    ui_print " " "Using flash_generic for $part (flags=$flags, $imgsz vs $partsz bytes)..."
    flash_generic "$part"
  fi
}

# 1. Flash system_dlkm & vendor_dlkm BEFORE write_boot so both stay matched with the new kernel Image
flash_dlkm_safe system_dlkm;
flash_dlkm_safe vendor_dlkm;

# 1b. Flash dtbo.img if bundled (keeps DT polarity/bindings matched with kernel drivers)
if [ -f "$AKHOME/dtbo.img" ]; then
  dtbo_block=""
  for path in /dev/block/by-name /dev/block/bootdevice/by-name; do
    for name in dtbo "dtbo$SLOT"; do
      if [ -e "$path/$name" ]; then
        dtbo_block="$path/$name"
        break 2
      fi
    done
  done
  if [ -n "$dtbo_block" ]; then
    dtbo_img_sz=$(wc -c < "$AKHOME/dtbo.img")
    dtbo_part_sz=$(blockdev --getsize64 "$dtbo_block" 2>/dev/null || echo 0)
    if [ "$dtbo_part_sz" -gt 0 ] && [ "$dtbo_img_sz" -gt "$dtbo_part_sz" ]; then
      abort "- dtbo.img ($dtbo_img_sz bytes) exceeds partition size ($dtbo_part_sz bytes)."
    fi
    ui_print " " "Flashing dtbo ($dtbo_img_sz bytes) to $dtbo_block..."
    blockdev --setrw "$dtbo_block" 2>/dev/null || true
    dd if="$AKHOME/dtbo.img" of="$dtbo_block" bs=1048576 || abort "- Failed to write dtbo.img!"
    sync
  else
    ui_print " " "Warning: dtbo partition not found; skipping."
  fi
fi

# 2. Boot install (preserves existing boot ramdisk if present; flash_generic calls are no-ops once *_flashed exist)
split_boot
if [ -f "split_img/ramdisk.cpio" ]; then
  unpack_ramdisk
  write_boot
else
  flash_boot
fi

# 3. Patch vendor_boot in-place: update dlkm modules while preserving AOSPA dtb, cmdline, bootconfig, and fstab
if [ -d "$AKHOME/vendor_ramdisk_modules" ] && [ -n "$(ls -A "$AKHOME/vendor_ramdisk_modules" 2>/dev/null)" ]; then
  vboot_block=""
  for path in /dev/block/by-name /dev/block/bootdevice/by-name; do
    for name in vendor_boot "vendor_boot$SLOT"; do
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
    abort "- No dlkm/modules ramdisk fragment found in vendor_boot. Aborting..."
  fi

  "$BIN/magiskboot" repack vendor_boot.img new-vendor_boot.img || abort "- Failed to repack vendor_boot. Aborting..."

  vboot_part_sz=$(blockdev --getsize64 "$vboot_block" 2>/dev/null || echo 0)
  vboot_new_sz=$(wc -c < new-vendor_boot.img)
  if [ "$vboot_part_sz" -gt 0 ] && [ "$vboot_new_sz" -gt "$vboot_part_sz" ]; then
    abort "- Repacked vendor_boot ($vboot_new_sz bytes) exceeds partition size ($vboot_part_sz bytes)."
  fi

  blockdev --setrw "$vboot_block" 2>/dev/null || true
  cat new-vendor_boot.img /dev/zero > "$vboot_block" 2>/dev/null || true
  sync
  cd "$AKHOME"
  rm -rf "$VBOOT_WORK"
fi
## end install
