#!/usr/bin/env bash
set -euo pipefail

# SM4450 (Xiaomi Redmi 12 5G / POCO M6 Pro 5G - sky / parrot) Kernel Builder
# Combines:
#   1. AltafYafai/android_kernel_xiaomi_sm4450
#   2. AltafYafai/android_kernel_xiaomi_sm4450-devicetrees
#   3. AltafYafai/android_kernel_xiaomi_sm4450-modules

BUILDER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="${WORKDIR:-$(pwd)/work}"
OUT_DIR="${OUT_DIR:-${WORKDIR}/out}"
DIST_DIR="${DIST_DIR:-$(pwd)/dist}"
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-${WORKDIR}/toolchain}"

KERNEL_REPO="${KERNEL_REPO:-https://github.com/AltafYafai/android_kernel_xiaomi_sm4450.git}"
DTS_REPO="${DTS_REPO:-https://github.com/AltafYafai/android_kernel_xiaomi_sm4450-devicetrees.git}"
MODULES_REPO="${MODULES_REPO:-https://github.com/AltafYafai/android_kernel_xiaomi_sm4450-modules.git}"
AK3_REPO="${AK3_REPO:-https://github.com/AltafYafai/AnyKernel3.git}"

KERNEL_BRANCH="${KERNEL_BRANCH:-lineage-24.0}"
DTS_BRANCH="${DTS_BRANCH:-lineage-24.0}"
MODULES_BRANCH="${MODULES_BRANCH:-lineage-24.0}"
AK3_BRANCH="${AK3_BRANCH:-sky}"

VARIANT="${VARIANT:-perf}"                 # perf | consolidate | nethunter
DEVICE_NAME="${DEVICE_NAME:-sky}"
BUILD_OOT_MODULES="${BUILD_OOT_MODULES:-true}"
LTO_MODE="${LTO_MODE:-full}"               # full | thin | none
STRIP_DEBUG="${STRIP_DEBUG:-true}"         # Disable DWARF/BTF/sanitizers for faster builds & lower RAM
CLANG_TAG="${CLANG_TAG:-clang-r536225}"

JOBS="${JOBS:-$(nproc)}"

log() {
  echo -e "\n\033[1;36m[SM4450-BUILDER]\033[0m $*"
}

mkdir -p "${WORKDIR}" "${OUT_DIR}" "${DIST_DIR}" "${TOOLCHAIN_DIR}"

# 1. Fetch AOSP Clang toolchain if not already present
if [ ! -x "${TOOLCHAIN_DIR}/bin/clang" ]; then
  log "Downloading AOSP Clang (${CLANG_TAG})..."
  CLANG_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/main/${CLANG_TAG}.tar.gz"
  curl -fsSL "${CLANG_URL}" -o "${WORKDIR}/clang.tar.gz"
  tar -xzf "${WORKDIR}/clang.tar.gz" -C "${TOOLCHAIN_DIR}"
  rm -f "${WORKDIR}/clang.tar.gz"
fi

export PATH="${TOOLCHAIN_DIR}/bin:${PATH}"
log "Using Clang: $(clang --version | head -n 1)"

# 2. Clone the 3 SM4450 repositories + AnyKernel3
if [ ! -d "${WORKDIR}/kernel/.git" ]; then
  log "Cloning kernel (${KERNEL_BRANCH})..."
  git clone --depth=1 --single-branch -b "${KERNEL_BRANCH}" "${KERNEL_REPO}" "${WORKDIR}/kernel"
fi

if [ ! -d "${WORKDIR}/kernel/arch/arm64/boot/dts/vendor/.git" ]; then
  log "Cloning devicetrees into kernel/arch/arm64/boot/dts/vendor (${DTS_BRANCH})..."
  rm -rf "${WORKDIR}/kernel/arch/arm64/boot/dts/vendor"
  git clone --depth=1 --single-branch -b "${DTS_BRANCH}" "${DTS_REPO}" "${WORKDIR}/kernel/arch/arm64/boot/dts/vendor"
fi

if [ ! -d "${WORKDIR}/modules/.git" ]; then
  log "Cloning out-of-tree modules (${MODULES_BRANCH})..."
  git clone --depth=1 --single-branch -b "${MODULES_BRANCH}" "${MODULES_REPO}" "${WORKDIR}/modules"
fi

if [ ! -d "${WORKDIR}/AnyKernel3/.git" ]; then
  log "Cloning AnyKernel3 (${AK3_BRANCH})..."
  git clone --depth=1 --single-branch -b "${AK3_BRANCH}" "${AK3_REPO}" "${WORKDIR}/AnyKernel3"
fi

# Link/copy out-of-tree module bindings & dt-bindings headers so `make dtbs` resolves them
log "Syncing module bindings & dt-bindings headers for dtbs..."
mkdir -p "${WORKDIR}/kernel/scripts/dtc/include-prefixes/bindings"
while IFS= read -r -d '' bdir; do
  cp -r --update=none "${bdir}"/. "${WORKDIR}/kernel/scripts/dtc/include-prefixes/bindings/" || true
done < <(find "${WORKDIR}/modules" -type d -name "bindings" -print0)

while IFS= read -r -d '' dtbdir; do
  cp -r --update=none "${dtbdir}"/. "${WORKDIR}/kernel/include/dt-bindings/" || true
done < <(find "${WORKDIR}/modules" -type d -name "dt-bindings" -print0)

cd "${WORKDIR}/kernel"

# Prevent scripts/setlocalversion from appending '+' or dirty git suffixes
touch .scmversion

# 3. Configure kernel (GKI base + vendor/parrot_<variant>.config)
BASE_DEFCONFIG="arch/arm64/configs/gki_defconfig"
VENDOR_FRAG="arch/arm64/configs/vendor/parrot_${VARIANT}.config"

if [ ! -f "${VENDOR_FRAG}" ]; then
  echo "Error: Vendor config fragment not found: ${VENDOR_FRAG}" >&2
  exit 1
fi

MAKE_ARGS=(
  "O=${OUT_DIR}"
  "ARCH=arm64"
  "LLVM=1"
  "LLVM_IAS=1"
  "CC=ccache clang"
  "CROSS_COMPILE=aarch64-linux-gnu-"
  "CROSS_COMPILE_COMPAT=arm-linux-gnueabi-"
)

if ! command -v ccache >/dev/null 2>&1; then
  MAKE_ARGS=(
    "O=${OUT_DIR}"
    "ARCH=arm64"
    "LLVM=1"
    "LLVM_IAS=1"
    "CC=clang"
    "CROSS_COMPILE=aarch64-linux-gnu-"
    "CROSS_COMPILE_COMPAT=arm-linux-gnueabi-"
  )
fi

log "Generating merged .config (${BASE_DEFCONFIG} + ${VENDOR_FRAG})..."
KCONFIG_CONFIG="${OUT_DIR}/.config" ARCH=arm64 \
  ./scripts/kconfig/merge_config.sh -m -O "${OUT_DIR}" "${BASE_DEFCONFIG}" "${VENDOR_FRAG}"

log "Configuring LTO mode (${LTO_MODE})..."
case "${LTO_MODE}" in
  full)
    ./scripts/config --file "${OUT_DIR}/.config" \
      --enable LTO_CLANG_FULL \
      --disable LTO_CLANG_THIN \
      --disable LTO_NONE
    ;;
  thin)
    ./scripts/config --file "${OUT_DIR}/.config" \
      --disable LTO_CLANG_FULL \
      --enable LTO_CLANG_THIN \
      --disable LTO_NONE
    ;;
  none)
    ./scripts/config --file "${OUT_DIR}/.config" \
      --disable LTO_CLANG_FULL \
      --disable LTO_CLANG_THIN \
      --enable LTO_NONE
    ;;
  *)
    echo "Error: Invalid LTO_MODE '${LTO_MODE}' (use full, thin, or none)" >&2
    exit 1
    ;;
esac

if [ "${STRIP_DEBUG}" = "true" ]; then
  log "Disabling DWARF debug info & sanitizers for faster ${LTO_MODE} LTO build..."
  ./scripts/config --file "${OUT_DIR}/.config" \
    --disable DEBUG_INFO \
    --disable DEBUG_INFO_DWARF5 \
    --disable DEBUG_INFO_DWARF4 \
    --disable DEBUG_INFO_BTF \
    --enable DEBUG_INFO_NONE \
    --disable KASAN \
    --disable KCSAN \
    --disable UBSAN
fi

make "${MAKE_ARGS[@]}" olddefconfig

# Set custom kernel localversion
./scripts/config --file "${OUT_DIR}/.config" --set-str LOCALVERSION "-MiaKhalifa"
make "${MAKE_ARGS[@]}" olddefconfig

# 4. Build Kernel Image, DTBs, and In-Tree Modules
log "Building Image, modules, and dtbs (-j${JOBS})..."
DTB_FLAGS=("CONFIG_XIAOMI_DEVICE_DTBS=y")
if [ "${DEVICE_NAME}" = "sky" ]; then
  DTB_FLAGS+=("CONFIG_SKY_DTB=y")
elif [ "${DEVICE_NAME}" = "breeze" ]; then
  DTB_FLAGS+=("CONFIG_BREEZE_DTB=y")
elif [ "${DEVICE_NAME}" = "mist" ]; then
  DTB_FLAGS+=("CONFIG_MIST_DTB=y")
fi
make -j"${JOBS}" "${MAKE_ARGS[@]}" "${DTB_FLAGS[@]}" Image modules dtbs

# 5. Install In-Tree Modules
MOD_STAGE="${WORKDIR}/modules_out"
rm -rf "${MOD_STAGE}"
mkdir -p "${MOD_STAGE}"
make -j"${JOBS}" "${MAKE_ARGS[@]}" INSTALL_MOD_PATH="${MOD_STAGE}" modules_install

# 6. Build Out-of-Tree Xiaomi Modules (if enabled)
if [ "${BUILD_OOT_MODULES}" = "true" ] && [ -d "${WORKDIR}/modules/xiaomi" ]; then
  log "Building out-of-tree Xiaomi modules..."
  if make -j"${JOBS}" "${MAKE_ARGS[@]}" \
    KERNEL_SRC="${WORKDIR}/kernel" \
    M="${WORKDIR}/modules/xiaomi" \
    EXTRA_CFLAGS="-I${WORKDIR}/modules/xiaomi/include" \
    modules; then
    make -j"${JOBS}" "${MAKE_ARGS[@]}" \
      KERNEL_SRC="${WORKDIR}/kernel" \
      M="${WORKDIR}/modules/xiaomi" \
      INSTALL_MOD_PATH="${MOD_STAGE}" \
      modules_install || true
  else
    log "Warning: Some OOT xiaomi modules failed; continuing with Image + DTBs."
  fi
fi

# 7. Package Artifacts + AnyKernel3 Zip
IMAGE_PATH="${OUT_DIR}/arch/arm64/boot/Image"
if [ ! -f "${IMAGE_PATH}" ]; then
  echo "Error: Kernel Image not found at ${IMAGE_PATH}" >&2
  exit 1
fi

cp "${IMAGE_PATH}" "${DIST_DIR}/Image"

# Collect device-specific DTBs & DTBOs (e.g. *sky*.dtb / *sky*.dtbo)
mkdir -p "${DIST_DIR}/dtbs"
find "${OUT_DIR}/arch/arm64/boot/dts/vendor" -type f \( -name "*${DEVICE_NAME}*.dtb" -o -name "*${DEVICE_NAME}*.dtbo" \) -exec cp {} "${DIST_DIR}/dtbs/" \; || true
if [ -z "$(ls -A "${DIST_DIR}/dtbs" 2>/dev/null)" ]; then
  find "${OUT_DIR}/arch/arm64/boot/dts/vendor" -type f \( -name "*parrot*.dtb" -o -name "*parrot*.dtbo" \) -exec cp {} "${DIST_DIR}/dtbs/" \; || true
fi

# Create combined dtb
if ls "${DIST_DIR}/dtbs/"*.dtb >/dev/null 2>&1; then
  cat "${DIST_DIR}/dtbs/"*.dtb > "${DIST_DIR}/dtb"
fi

# Package modules tarball
tar -C "${MOD_STAGE}" -czf "${DIST_DIR}/modules.tar.gz" .

# 8. Build separate fastboot images: dtbo.img, vendor_dlkm.img, vendor_boot.img
TOOLS_DIR="${WORKDIR}/mkboot_tools"
mkdir -p "${TOOLS_DIR}"

if [ ! -f "${TOOLS_DIR}/mkbootimg/mkbootimg.py" ]; then
  log "Cloning AOSP mkbootimg..."
  rm -rf "${TOOLS_DIR}/mkbootimg"
  git clone --depth=1 --single-branch "https://android.googlesource.com/platform/system/tools/mkbootimg" "${TOOLS_DIR}/mkbootimg"
fi

if [ ! -f "${TOOLS_DIR}/mkdtboimg.py" ]; then
  log "Fetching AOSP mkdtboimg.py..."
  curl -fsSL "https://android.googlesource.com/platform/system/libufdt/+/refs/heads/main/utils/src/mkdtboimg.py?format=TEXT" \
    | base64 -d > "${TOOLS_DIR}/mkdtboimg.py"
  chmod +x "${TOOLS_DIR}/mkdtboimg.py"
fi

# 8a. dtbo.img
DTBO_FILES=()
while IFS= read -r -d '' f; do
  DTBO_FILES+=("$f")
done < <(find "${DIST_DIR}/dtbs" -maxdepth 1 -type f -name "*.dtbo" -print0 | sort -z)

if [ "${#DTBO_FILES[@]}" -gt 0 ]; then
  log "Building dtbo.img (${#DTBO_FILES[@]} overlays)..."
  python3 "${TOOLS_DIR}/mkdtboimg.py" create "${DIST_DIR}/dtbo.img" --page_size=4096 "${DTBO_FILES[@]}"
else
  log "Warning: No .dtbo files found; skipping dtbo.img"
fi

# 8b. vendor_dlkm.img (ext4 filesystem image with /lib/modules)
DLKM_STAGE="${WORKDIR}/vendor_dlkm_stage"
rm -rf "${DLKM_STAGE}"
mkdir -p "${DLKM_STAGE}/lib/modules"

MOD_SRC_DIR="$(find "${MOD_STAGE}/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
if [ -n "${MOD_SRC_DIR}" ]; then
  log "Building vendor_dlkm.img..."
  cp -a "${MOD_SRC_DIR}"/* "${DLKM_STAGE}/lib/modules/" 2>/dev/null || true
  # Generate modules.load from all .ko files if missing
  if [ ! -f "${DLKM_STAGE}/lib/modules/modules.load" ]; then
    (cd "${DLKM_STAGE}/lib/modules" && find . -name "*.ko" | sed 's|^\./||' | sort > modules.load)
  fi
  DLKM_SIZE_MB=$(du -sm "${DLKM_STAGE}" | awk '{print $1 + 32}')
  truncate -s "${DLKM_SIZE_MB}M" "${DIST_DIR}/vendor_dlkm.img"
  mkfs.ext4 -q -F -L vendor_dlkm -b 4096 -d "${DLKM_STAGE}" "${DIST_DIR}/vendor_dlkm.img"
else
  log "Warning: No staged modules found; skipping vendor_dlkm.img"
fi

# 8c. vendor_boot.img (header v4, page size 4096, dtb + first-stage vendor ramdisk)
if [ -f "${DIST_DIR}/dtb" ]; then
  log "Building vendor_boot.img (header v4)..."
  VRAM_STAGE="${WORKDIR}/vendor_ramdisk_stage"
  rm -rf "${VRAM_STAGE}"
  mkdir -p "${VRAM_STAGE}/lib/modules"

  # Copy first-stage ramdisk modules listed in modules.list.msm.parrot if available
  if [ -n "${MOD_SRC_DIR}" ] && [ -f "${WORKDIR}/kernel/modules.list.msm.parrot" ]; then
    while IFS= read -r mod; do
      mod="${mod##*/}"
      [ -z "${mod}" ] && continue
      found_ko="$(find "${MOD_SRC_DIR}" -name "${mod}" -print -quit || true)"
      if [ -n "${found_ko}" ]; then
        cp "${found_ko}" "${VRAM_STAGE}/lib/modules/"
        echo "${mod}" >> "${VRAM_STAGE}/lib/modules/modules.load"
      fi
    done < "${WORKDIR}/kernel/modules.list.msm.parrot"
    for meta in modules.dep modules.alias modules.softdep; do
      [ -f "${MOD_SRC_DIR}/${meta}" ] && cp "${MOD_SRC_DIR}/${meta}" "${VRAM_STAGE}/lib/modules/"
    done
  fi

  (cd "${VRAM_STAGE}" && find . | cpio -o -H newc --quiet | lz4 -l -12 --favor-decSpeed > "${WORKDIR}/vendor_ramdisk.cpio.lz4")

  VENDOR_CMDLINE="console=ttyMSM0,115200n8 earlycon bootconfig"
  if [ "${VARIANT}" = "perf" ]; then
    VENDOR_CMDLINE="nosoftlockup console=ttynull qcom_geni_serial.con_enabled=0 bootconfig"
  fi

  python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
    --header_version 4 \
    --pagesize 4096 \
    --base 0x80000000 \
    --dtb "${DIST_DIR}/dtb" \
    --vendor_cmdline "${VENDOR_CMDLINE}" \
    --ramdisk_type platform \
    --ramdisk_name dlkm \
    --vendor_ramdisk_fragment "${WORKDIR}/vendor_ramdisk.cpio.lz4" \
    --vendor_boot "${DIST_DIR}/vendor_boot.img"
else
  log "Warning: dist/dtb not found; skipping vendor_boot.img"
fi

# 8d. boot.img (GKI boot image, header v4)
log "Building boot.img (header v4)..."
OS_PATCH_LEVEL="$(date -u +%Y-%m)"
python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
  --header_version 4 \
  --kernel "${IMAGE_PATH}" \
  --os_version 15.0.0 \
  --os_patch_level "${OS_PATCH_LEVEL}" \
  --output "${DIST_DIR}/boot.img"

# 9. Build AnyKernel3 flashable zip (Image + dtb + dtbo.img + vendor_dlkm.img + vendor_ramdisk modules)
log "Packaging AnyKernel3 flashable zip..."
AK3_WORK="${WORKDIR}/ak3_pkg"
rm -rf "${AK3_WORK}"
cp -r "${WORKDIR}/AnyKernel3" "${AK3_WORK}"
rm -rf "${AK3_WORK}/.git"
cp "${BUILDER_DIR}/anykernel.sh" "${AK3_WORK}/anykernel.sh"
cp "${IMAGE_PATH}" "${AK3_WORK}/Image"
[ -f "${DIST_DIR}/dtb" ] && cp "${DIST_DIR}/dtb" "${AK3_WORK}/dtb"
[ -f "${DIST_DIR}/dtbo.img" ] && cp "${DIST_DIR}/dtbo.img" "${AK3_WORK}/dtbo.img"
[ -f "${DIST_DIR}/vendor_dlkm.img" ] && cp "${DIST_DIR}/vendor_dlkm.img" "${AK3_WORK}/vendor_dlkm.img"
if [ -d "${WORKDIR}/vendor_ramdisk_stage/lib/modules" ] && [ -n "$(ls -A "${WORKDIR}/vendor_ramdisk_stage/lib/modules" 2>/dev/null)" ]; then
  mkdir -p "${AK3_WORK}/vendor_ramdisk_modules"
  cp -a "${WORKDIR}/vendor_ramdisk_stage/lib/modules/"* "${AK3_WORK}/vendor_ramdisk_modules/"
fi

TIMESTAMP="$(date -u +%Y%m%d-%H%M)"
KVER="$(make -s "${MAKE_ARGS[@]}" kernelrelease || echo '6.6.162-MiaKhalifa')"
ZIP_NAME="MiaKhalifa-${DEVICE_NAME}-${VARIANT}-${KVER}-${TIMESTAMP}.zip"

(cd "${AK3_WORK}" && zip -r9 "${DIST_DIR}/${ZIP_NAME}" . -x '*.git*')

log "Build complete!"
ls -lh "${DIST_DIR}"
