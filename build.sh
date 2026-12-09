#!/usr/bin/env bash
set -euo pipefail

# SM4450 (Xiaomi Redmi 12 5G / POCO M6 Pro 5G - sky / parrot) Kernel Builder
# Combines:
#   1. AltafYafai/android_kernel_xiaomi_sm4450
#   2. AltafYafai/android_kernel_xiaomi_sm4450-devicetrees
#   3. AltafYafai/android_kernel_xiaomi_sm4450-modules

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
  git clone --depth=1 -b "${KERNEL_BRANCH}" "${KERNEL_REPO}" "${WORKDIR}/kernel"
fi

if [ ! -d "${WORKDIR}/kernel/arch/arm64/boot/dts/vendor/.git" ]; then
  log "Cloning devicetrees into kernel/arch/arm64/boot/dts/vendor (${DTS_BRANCH})..."
  rm -rf "${WORKDIR}/kernel/arch/arm64/boot/dts/vendor"
  git clone --depth=1 -b "${DTS_BRANCH}" "${DTS_REPO}" "${WORKDIR}/kernel/arch/arm64/boot/dts/vendor"
fi

if [ ! -d "${WORKDIR}/modules/.git" ]; then
  log "Cloning out-of-tree modules (${MODULES_BRANCH})..."
  git clone --depth=1 -b "${MODULES_BRANCH}" "${MODULES_REPO}" "${WORKDIR}/modules"
fi

if [ ! -d "${WORKDIR}/AnyKernel3/.git" ]; then
  log "Cloning AnyKernel3 (${AK3_BRANCH})..."
  git clone --depth=1 -b "${AK3_BRANCH}" "${AK3_REPO}" "${WORKDIR}/AnyKernel3"
fi

cd "${WORKDIR}/kernel"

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
make "${MAKE_ARGS[@]}" olddefconfig

# 4. Build Kernel Image, DTBs, and In-Tree Modules
log "Building Image, modules, and dtbs (-j${JOBS})..."
make -j"${JOBS}" "${MAKE_ARGS[@]}" Image modules dtbs

# 5. Install In-Tree Modules
MOD_STAGE="${WORKDIR}/modules_out"
rm -rf "${MOD_STAGE}"
mkdir -p "${MOD_STAGE}"
make -j"${JOBS}" "${MAKE_ARGS[@]}" INSTALL_MOD_PATH="${MOD_STAGE}" modules_install

# 6. Build Out-of-Tree Xiaomi Modules (if enabled)
if [ "${BUILD_OOT_MODULES}" = "true" ] && [ -d "${WORKDIR}/modules/xiaomi" ]; then
  log "Building out-of-tree Xiaomi modules..."
  make -j"${JOBS}" "${MAKE_ARGS[@]}" \
    KERNEL_SRC="${WORKDIR}/kernel" \
    M="${WORKDIR}/modules/xiaomi" \
    modules || log "Warning: Some OOT xiaomi modules failed; continuing with Image + DTBs."
  make -j"${JOBS}" "${MAKE_ARGS[@]}" \
    KERNEL_SRC="${WORKDIR}/kernel" \
    M="${WORKDIR}/modules/xiaomi" \
    INSTALL_MOD_PATH="${MOD_STAGE}" \
    modules_install || true
fi

# 7. Package Artifacts + AnyKernel3 Zip
IMAGE_PATH="${OUT_DIR}/arch/arm64/boot/Image"
if [ ! -f "${IMAGE_PATH}" ]; then
  echo "Error: Kernel Image not found at ${IMAGE_PATH}" >&2
  exit 1
fi

cp "${IMAGE_PATH}" "${DIST_DIR}/Image"

# Collect parrot DTBs & DTBOs
mkdir -p "${DIST_DIR}/dtbs"
find "${OUT_DIR}/arch/arm64/boot/dts/vendor" -type f \( -name "*parrot*.dtb" -o -name "*parrot*.dtbo" \) -exec cp {} "${DIST_DIR}/dtbs/" \; || true

# Create combined dtb if parrot DTBs exist
if ls "${DIST_DIR}/dtbs/"*parrot*.dtb >/dev/null 2>&1; then
  cat "${DIST_DIR}/dtbs/"*parrot*.dtb > "${DIST_DIR}/dtb"
fi

# Package modules tarball
tar -C "${MOD_STAGE}" -czf "${DIST_DIR}/modules.tar.gz" .

# Build AnyKernel3 flashable zip
AK3_WORK="${WORKDIR}/ak3_pkg"
rm -rf "${AK3_WORK}"
cp -r "${WORKDIR}/AnyKernel3" "${AK3_WORK}"
rm -rf "${AK3_WORK}/.git"
cp "${IMAGE_PATH}" "${AK3_WORK}/Image"
[ -f "${DIST_DIR}/dtb" ] && cp "${DIST_DIR}/dtb" "${AK3_WORK}/dtb"

TIMESTAMP="$(date -u +%Y%m%d-%H%M)"
KVER="$(make -s "${MAKE_ARGS[@]}" kernelrelease || echo '6.6')"
ZIP_NAME="SM4450-${DEVICE_NAME}-${VARIANT}-${KVER}-${TIMESTAMP}.zip"

(cd "${AK3_WORK}" && zip -r9 "${DIST_DIR}/${ZIP_NAME}" . -x '*.git*')

log "Build complete!"
ls -lh "${DIST_DIR}"
