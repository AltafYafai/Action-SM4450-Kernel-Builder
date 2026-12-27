#!/usr/bin/env bash
set -euo pipefail

# SM4450 (Xiaomi Redmi 12 5G / POCO M6 Pro 5G - sky / parrot) Kernel Builder
# Target: AOSPA calcite-6.6 ONLY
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

VARIANT="${VARIANT:-perf}"                       # perf | consolidate | nethunter
DEVICE_NAME="${DEVICE_NAME:-sky}"
BUILD_OOT_MODULES="${BUILD_OOT_MODULES:-true}"
STRICT_DLKM_MODULES="${STRICT_DLKM_MODULES:-true}"
LTO_MODE="${LTO_MODE:-full}"                     # full | thin | none
STRIP_DEBUG="${STRIP_DEBUG:-true}"               # Drop DWARF5/BTF/KASAN_HW_TAGS/UBSAN (SM4450 lacks MTE; keeps CFI/MODVERSIONS)
ENABLE_KOWSU="${ENABLE_KOWSU:-true}"             # Integrate KowSU (KOWX712/KernelSU) as default root
KOWSU_BRANCH="${KOWSU_BRANCH:-master}"
LOCALVERSION_STR="${LOCALVERSION_STR:--Sky-Perf+}"
CLANG_TAG="${CLANG_TAG:-clang-r596125}"
CLANG_REF="${CLANG_REF:-refs/tags/android-17.0.0_r2}"

# Exact AOSPA calcite-6.6 kernel cmdline (from device_xiaomi_sky_aospa/BoardConfig.mk)
AOSPA_VENDOR_CMDLINE="firmware_class.path=/vendor/firmware fw_devlink.sync_state=timeout rcutree.enable_rcu_lazy=1 bootconfig"

JOBS="${JOBS:-$(nproc)}"

log() {
  echo -e "\n\033[1;36m[SM4450-AOSPA]\033[0m $*"
}

die() {
  echo -e "\n\033[1;31m[ERROR]\033[0m $*" >&2
  exit 1
}

mkdir -p "${WORKDIR}" "${OUT_DIR}" "${DIST_DIR}" "${TOOLCHAIN_DIR}"

# 1. Fetch AOSP Clang toolchain if not already present
if [ ! -x "${TOOLCHAIN_DIR}/bin/clang" ]; then
  log "Downloading AOSP Clang (${CLANG_TAG} from ${CLANG_REF})..."
  CLANG_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/${CLANG_REF}/${CLANG_TAG}.tar.gz"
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

# Workaround for LLVM 22 + Full LTO + kCFI dropping __kcfi_typeid_idmap_cpu_replace_ttbr1
# (mmu_context.h only references it via __pa_symbol inline asm in a static inline function)
if [ "${LTO_MODE}" = "full" ] && ! grep -q "__kcfi_ref_idmap_cpu_replace_ttbr1" arch/arm64/mm/mmu.c; then
  log "Applying Full LTO + kCFI workaround for idmap_cpu_replace_ttbr1 in arch/arm64/mm/mmu.c..."
  cat >> arch/arm64/mm/mmu.c <<'CEOF'

#if defined(CONFIG_CFI_CLANG) && defined(CONFIG_LTO_CLANG_FULL)
extern void idmap_cpu_replace_ttbr1(phys_addr_t);
extern void (*const __kcfi_ref_idmap_cpu_replace_ttbr1)(phys_addr_t);
void (*const __used __kcfi_ref_idmap_cpu_replace_ttbr1)(phys_addr_t) = idmap_cpu_replace_ttbr1;
#endif
CEOF
fi

# 2b. Optional KowSU (KOWX712/KernelSU) integration
if [ "${ENABLE_KOWSU}" = "true" ]; then
  log "Integrating KowSU (KOWX712/KernelSU @ ${KOWSU_BRANCH})..."
  rm -rf "${WORKDIR}/kernel/KernelSU"
  git clone --depth=1 --single-branch -b "${KOWSU_BRANCH}" \
    "https://github.com/KOWX712/KernelSU.git" "${WORKDIR}/kernel/KernelSU"
  bash "${WORKDIR}/kernel/KernelSU/kernel/setup.sh" "${KOWSU_BRANCH}"
fi

# 3. Configure kernel (GKI base + vendor/parrot_<variant>.config — matches AOSPA Suvkernel-3.0)
BASE_DEFCONFIG="arch/arm64/configs/gki_defconfig"
VENDOR_FRAG="arch/arm64/configs/vendor/parrot_${VARIANT}.config"

[ -f "${VENDOR_FRAG}" ] || die "Vendor config fragment not found: ${VENDOR_FRAG}"

# LOCALVERSION= (set & empty) stops Linux 6.6 scripts/setlocalversion from appending '+'
MAKE_ARGS=(
  "O=${OUT_DIR}"
  "ARCH=arm64"
  "LLVM=1"
  "LLVM_IAS=1"
  "LOCALVERSION="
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
    "LOCALVERSION="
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
    die "Invalid LTO_MODE '${LTO_MODE}' (use full, thin, or none)"
    ;;
esac

if [ "${STRIP_DEBUG}" = "true" ]; then
  log "Disabling DWARF debug info, BTF, and KASAN/KCSAN/UBSAN sanitizers (keeping CFI_CLANG & MODVERSIONS)..."
  ./scripts/config --file "${OUT_DIR}/.config" \
    --disable DEBUG_INFO \
    --disable DEBUG_INFO_DWARF5 \
    --disable DEBUG_INFO_DWARF4 \
    --disable DEBUG_INFO_BTF \
    --disable DEBUG_INFO_BTF_MODULES \
    --enable DEBUG_INFO_NONE \
    --disable KASAN \
    --disable KASAN_HW_TAGS \
    --disable KCSAN \
    --disable UBSAN \
    --disable UBSAN_TRAP
fi

# Preserve AOSPA calcite-6.6 scheduler/network/ABI defaults explicitly
./scripts/config --file "${OUT_DIR}/.config" \
  --enable SCHED_WLT \
  --enable SCHED_CASS \
  --module QCOM_DYNAMIC_RAMOOPS \
  --module QCOM_PMIC_ECID \
  --enable WQ_POWER_EFFICIENT_DEFAULT \
  --disable DEFAULT_CUBIC \
  --enable DEFAULT_BBR \
  --set-str DEFAULT_TCP_CONG "bbr" \
  --enable NET_SCH_DEFAULT \
  --enable DEFAULT_FQ_CODEL \
  --enable MODULE_ALLOW_BTF_MISMATCH \
  --set-str LOCALVERSION "${LOCALVERSION_STR}" \
  --disable LOCALVERSION_AUTO

if [ "${ENABLE_KOWSU}" = "true" ]; then
  log "Enabling KowSU Kconfig option..."
  ./scripts/config --file "${OUT_DIR}/.config" \
    --enable KSU
fi

make "${MAKE_ARGS[@]}" olddefconfig

KVER="$(make -s "${MAKE_ARGS[@]}" kernelrelease)"
log "Kernel release: ${KVER}"
case "${LOCALVERSION_STR}" in
  *+) ;;
  *)
    case "${KVER}" in
      *+) die "Kernel release '${KVER}' unexpectedly ends with '+'" ;;
    esac
    ;;
esac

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
make -j"${JOBS}" "${MAKE_ARGS[@]}" INSTALL_MOD_STRIP=1 INSTALL_MOD_PATH="${MOD_STAGE}" modules_install

# 6. Build Out-of-Tree QCOM / NXP / Xiaomi Modules in exact dependency order
EXTRA_SYMS=""
build_oot_module() {
  local rel_dir="$1"
  local required="${2:-false}"
  shift 2
  local mod_dir="${WORKDIR}/modules/${rel_dir}"
  local m_arg="${mod_dir}"
  # Kbuilds using $(srctree)/$(src) require M to be relative to ${WORKDIR}/kernel
  case "${rel_dir}" in
    qcom/opensource/dataipa/*|qcom/opensource/datarmnet/*|qcom/opensource/datarmnet-ext/*)
      m_arg="../modules/${rel_dir}"
      ;;
  esac
  if [ ! -d "${mod_dir}" ]; then
    if [ "${required}" = "true" ]; then
      die "Required OOT module directory missing: ${mod_dir}"
    fi
    return 0
  fi

  log "Building OOT module: ${rel_dir} (M=${m_arg})..."
  local sym_args=()
  if [ -n "${EXTRA_SYMS}" ]; then
    sym_args=("KBUILD_EXTRA_SYMBOLS=${EXTRA_SYMS}")
  fi

  if make -j"${JOBS}" "${MAKE_ARGS[@]}" \
    KERNEL_SRC="${WORKDIR}/kernel" \
    M="${m_arg}" \
    "${sym_args[@]}" \
    "$@" \
    modules; then
    make -j"${JOBS}" "${MAKE_ARGS[@]}" \
      KERNEL_SRC="${WORKDIR}/kernel" \
      M="${m_arg}" \
      "${sym_args[@]}" \
      "$@" \
      INSTALL_MOD_STRIP=1 \
      INSTALL_MOD_PATH="${MOD_STAGE}" \
      modules_install
    if [ -f "${mod_dir}/Module.symvers" ]; then
      EXTRA_SYMS="${EXTRA_SYMS:+${EXTRA_SYMS} }${mod_dir}/Module.symvers"
    fi
  else
    if [ "${required}" = "true" ]; then
      die "Required OOT module '${rel_dir}' failed to build."
    fi
    log "Warning: Optional OOT module '${rel_dir}' failed; continuing."
  fi
}

if [ "${BUILD_OOT_MODULES}" = "true" ] && [ -d "${WORKDIR}/modules" ]; then
  MOD_ROOT="${WORKDIR}/modules"
  # Some QCOM OOT trace headers (e.g. securemsm-kernel) use ../../../../sm4450-modules/... relative to kernel/include/trace
  ln -sfn "${MOD_ROOT}" "$(dirname "${WORKDIR}")/sm4450-modules"

  # 6a. Core memory / display-sync / security / IPC foundations
  build_oot_module "qcom/opensource/mm-drivers/hw_fence" false \
    "MSM_HW_FENCE_ROOT=${MOD_ROOT}/qcom/opensource/mm-drivers/"
  build_oot_module "qcom/opensource/mm-drivers/msm_ext_display" false \
    "MSM_EXT_DISPLAY_ROOT=${MOD_ROOT}/qcom/opensource/mm-drivers" \
    "EXTRA_CFLAGS=-I${MOD_ROOT}/qcom/opensource/mm-drivers/msm_ext_display/include"
  build_oot_module "qcom/opensource/mm-drivers/sync_fence" false \
    "SYNC_FENCE_ROOT=${MOD_ROOT}/qcom/opensource/mm-drivers/"
  build_oot_module "qcom/opensource/securemsm-kernel" true \
    "SSG_MODULE_ROOT=${MOD_ROOT}/qcom/opensource/securemsm-kernel" \
    "CONFIG_DISABLE_TEST_MODULES=y"

  # 6b. Data / IPA / RmNet (rmnet_mem -> dataipa -> rmnet_core/ctl -> rmnet_ext)
  build_oot_module "qcom/opensource/datarmnet-ext/mem" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_MEM=m"
  build_oot_module "qcom/opensource/data-kernel/drivers/smem-mailbox" false \
    "SMEM_MAILBOX_ROOT=${MOD_ROOT}/qcom/opensource/data-kernel/drivers/smem-mailbox"
  build_oot_module "qcom/opensource/dataipa/drivers/platform/msm" "${STRICT_DLKM_MODULES}" \
    "KP_MODULE_ROOT=${MOD_ROOT}/qcom/opensource/dataipa/drivers/platform/msm" \
    "KBUILD_DTC_INCLUDE=${MOD_ROOT}/qcom/opensource/dataipa/drivers/platform/msm"
  build_oot_module "qcom/opensource/datarmnet/core" "${STRICT_DLKM_MODULES}" \
    "RMNET_CORE_ROOT=${MOD_ROOT}/qcom/opensource/datarmnet/core" \
    "MODNAME=rmnet_core"

  RMNET_CORE_INC="RMNET_CORE_INC_DIR=${MOD_ROOT}/qcom/opensource/datarmnet/core"
  build_oot_module "qcom/opensource/datarmnet-ext/aps" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_APS=m" "${RMNET_CORE_INC}"
  build_oot_module "qcom/opensource/datarmnet-ext/offload" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_OFFLOAD=m" "${RMNET_CORE_INC}"
  build_oot_module "qcom/opensource/datarmnet-ext/perf" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_PERF=m" "${RMNET_CORE_INC}"
  build_oot_module "qcom/opensource/datarmnet-ext/perf_tether" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_PERF_TETHER=m" "${RMNET_CORE_INC}"
  build_oot_module "qcom/opensource/datarmnet-ext/sch" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_SCH=m"
  build_oot_module "qcom/opensource/datarmnet-ext/shs" "${STRICT_DLKM_MODULES}" \
    "RMNET_SHS_ROOT=${MOD_ROOT}/qcom/opensource/datarmnet-ext/shs" \
    "MODNAME=rmnet_shs" "${RMNET_CORE_INC}"
  build_oot_module "qcom/opensource/datarmnet-ext/wlan" "${STRICT_DLKM_MODULES}" \
    "CONFIG_RMNET_WLAN=m" "${RMNET_CORE_INC}"

  # 6c. Xiaomi platform/touch/panel modules (must precede display-drivers)
  build_oot_module "xiaomi" true \
    "EXTRA_CFLAGS=-I${MOD_ROOT}/xiaomi/include"

  # 6d. Multimedia / Display / GPU / Video / Camera
  build_oot_module "qcom/opensource/mmrm-driver" false \
    "MMRM_ROOT=${MOD_ROOT}/qcom/opensource/mmrm-driver"
  build_oot_module "qcom/opensource/synx-kernel" false \
    "SYNX_ROOT=${MOD_ROOT}/qcom/opensource/synx-kernel"
  build_oot_module "qcom/opensource/spu-kernel" false
  build_oot_module "qcom/opensource/display-drivers" true \
    "DISPLAY_ROOT=${MOD_ROOT}/qcom/opensource/display-drivers" \
    "CONFIG_DRM_MSM=m"
  [ -n "$(find "${MOD_STAGE}" -name "msm_drm.ko" -print -quit)" ] || die "msm_drm.ko was not built/installed by display-drivers!"

  build_oot_module "qcom/opensource/graphics-kernel" false \
    "KGSL_PATH=${MOD_ROOT}/qcom/opensource/graphics-kernel"
  build_oot_module "qcom/opensource/video-driver" false \
    "VIDEO_ROOT=${MOD_ROOT}/qcom/opensource/video-driver"
  build_oot_module "qcom/opensource/camera-kernel" false \
    "CAMERA_KERNEL_ROOT=${MOD_ROOT}/qcom/opensource/camera-kernel" \
    "KERNEL_ROOT=${WORKDIR}/kernel"

  # 6e. WLAN platform (must precede bt-kernel and qcacld-3.0)
  build_oot_module "qcom/opensource/wlan/platform" "${STRICT_DLKM_MODULES}" \
    "WLAN_PLATFORM_ROOT=${MOD_ROOT}/qcom/opensource/wlan/platform" \
    "CONFIG_CNSS_OUT_OF_TREE=y" \
    "CONFIG_CNSS2=m" \
    "CONFIG_CNSS2_QMI=y" \
    "CONFIG_CNSS_QMI_SVC=m" \
    "CONFIG_CNSS_PLAT_IPC_QMI_SVC=m" \
    "CONFIG_CNSS_GENL=m" \
    "CONFIG_WCNSS_MEM_PRE_ALLOC=m" \
    "CONFIG_CNSS_UTILS=m" \
    "CONFIG_ICNSS2=m" \
    "CONFIG_ICNSS2_QMI=y"

  # 6f. Audio (MODNAME=audio_dlkm required so Kbuild sets KERNEL_BUILD=0 and loads waipioauto.conf!)
  build_oot_module "qcom/opensource/audio-kernel" "${STRICT_DLKM_MODULES}" \
    "AUDIO_ROOT=${MOD_ROOT}/qcom/opensource/audio-kernel" \
    "MODNAME=audio_dlkm" \
    "BOARD_PLATFORM=parrot" \
    "CONFIG_SND_SOC_WAIPIO=m"

  # 6g. BT / FM (depends on audio-kernel + wlan/platform)
  build_oot_module "qcom/opensource/bt-kernel" "${STRICT_DLKM_MODULES}" \
    "BT_ROOT=${MOD_ROOT}/qcom/opensource/bt-kernel"

  # 6h. WLAN driver (qcacld-3.0 adrastea — depends on dataipa + wlan/platform)
  build_oot_module "qcom/opensource/wlan/qcacld-3.0" "${STRICT_DLKM_MODULES}" \
    "WLAN_ROOT=${MOD_ROOT}/qcom/opensource/wlan/qcacld-3.0" \
    "WLAN_PROFILE=adrastea" \
    "DYNAMIC_SINGLE_CHIP=adrastea" \
    "MODNAME=qca_cld3_adrastea" \
    "DEVNAME=adrastea" \
    "CONFIG_QCA_WIFI_ISOC=0" \
    "CONFIG_QCA_WIFI_2_0=1" \
    "CONFIG_QCA_CLD_WLAN=m"

  # 6i. DSP & NFC
  build_oot_module "qcom/opensource/dsp-kernel" false \
    "DSP_ROOT=${MOD_ROOT}/qcom/opensource/dsp-kernel"
  build_oot_module "nxp/opensource/driver" false \
    "NFC_ROOT=${MOD_ROOT}/nxp/opensource/driver"
fi

# 7. Package Artifacts
rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}/dtbs"

IMAGE_PATH="${OUT_DIR}/arch/arm64/boot/Image"
[ -f "${IMAGE_PATH}" ] || die "Kernel Image not found at ${IMAGE_PATH}"
cp "${IMAGE_PATH}" "${DIST_DIR}/Image"

# Collect device-specific base DTBs/board DTBOs and techpack DTBOs
DTB_BASE_DIR="${WORKDIR}/dtbs_base"
DTB_TECHPACK_DIR="${WORKDIR}/dtbs_techpack"
DTB_MERGED_DIR="${WORKDIR}/dtbs_merged"
rm -rf "${DTB_BASE_DIR}" "${DTB_TECHPACK_DIR}" "${DTB_MERGED_DIR}"
mkdir -p "${DTB_BASE_DIR}" "${DTB_TECHPACK_DIR}" "${DTB_MERGED_DIR}"

find "${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom" -maxdepth 1 -type f \
  \( -name "*${DEVICE_NAME}*.dtb" -o -name "*${DEVICE_NAME}*-overlay.dtbo" \) \
  -exec cp {} "${DTB_BASE_DIR}/" \; || true
find "${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom" -mindepth 2 -type f -name "*.dtbo" \
  -exec cp {} "${DTB_TECHPACK_DIR}/" \; || true

# Fallbacks if no device-specific base DTBs exist
if [ -z "$(ls -A "${DTB_BASE_DIR}" 2>/dev/null)" ]; then
  find "${OUT_DIR}/arch/arm64/boot/dts/vendor" -type f \
    \( -name "*${DEVICE_NAME}*.dtb" -o -name "*${DEVICE_NAME}*-overlay.dtbo" \) \
    -exec cp {} "${DTB_BASE_DIR}/" \; || true
fi
if [ -z "$(ls -A "${DTB_BASE_DIR}" 2>/dev/null)" ]; then
  find "${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom" -maxdepth 1 -type f \
    \( -name "*parrot*.dtb" -o -name "*parrot*.dtbo" \) \
    -exec cp {} "${DTB_BASE_DIR}/" \; || true
fi

# 8. Build AOSP tools & partition images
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

if [ ! -x "${TOOLS_DIR}/dtc/fdtoverlaymerge" ]; then
  log "Building fdtoverlaymerge from LineageOS/android_external_dtc..."
  rm -rf "${TOOLS_DIR}/dtc"
  git clone --depth=1 --single-branch "https://github.com/LineageOS/android_external_dtc.git" "${TOOLS_DIR}/dtc"
  make -C "${TOOLS_DIR}/dtc" -j"${JOBS}" NO_PYTHON=1 EXTRA_CFLAGS="-Wno-error" fdtoverlaymerge fdtoverlay fdtget fdtput
fi

if [ ! -f "${TOOLS_DIR}/merge_dtbs.py" ]; then
  log "Fetching LineageOS merge_dtbs.py..."
  curl -fsSL "https://raw.githubusercontent.com/LineageOS/android_vendor_lineage/lineage-22.2/build/tools/merge_dtbs.py" \
    -o "${TOOLS_DIR}/merge_dtbs.py"
  chmod +x "${TOOLS_DIR}/merge_dtbs.py"
fi

# Patch optional ufdt_apply_overlay check to skip if ufdt_apply_overlay isn't installed
sed -i "s/cmd = \['ufdt_apply_overlay', base.filename, dtbo.filename, '\/dev\/null'\]/if not shutil.which('ufdt_apply_overlay'): return; cmd = ['ufdt_apply_overlay', base.filename, dtbo.filename, '\/dev\/null']/" "${TOOLS_DIR}/merge_dtbs.py"

# Merge base DTBs/board DTBOs with matching techpack overlays (matches Android/AOSPA dtbo.img layout)
if [ -n "$(ls -A "${DTB_BASE_DIR}" 2>/dev/null)" ] && [ -n "$(ls -A "${DTB_TECHPACK_DIR}" 2>/dev/null)" ]; then
  log "Merging base DTBs/DTBOs with techpack overlays via merge_dtbs.py..."
  PATH="${TOOLS_DIR}/dtc:${PATH}" python3 "${TOOLS_DIR}/merge_dtbs.py" \
    --base "${DTB_BASE_DIR}" \
    --techpack "${DTB_TECHPACK_DIR}" \
    --out "${DTB_MERGED_DIR}"
  cp -a "${DTB_MERGED_DIR}/"* "${DIST_DIR}/dtbs/"
else
  log "Warning: Missing base or techpack DTBs/DTBOs; copying unmerged files."
  cp -a "${DTB_BASE_DIR}/"* "${DIST_DIR}/dtbs/" 2>/dev/null || true
fi

if ls "${DIST_DIR}/dtbs/"*.dtb >/dev/null 2>&1; then
  cat "${DIST_DIR}/dtbs/"*.dtb > "${DIST_DIR}/dtb"
fi

tar -C "${MOD_STAGE}" -czf "${DIST_DIR}/modules.tar.gz" .

# 8a. dtbo.img (only merged board overlays)
DTBO_FILES=()
while IFS= read -r -d '' f; do
  DTBO_FILES+=("$f")
done < <(find "${DIST_DIR}/dtbs" -maxdepth 1 -type f -name "*.dtbo" -print0 | sort -z)

if [ "${#DTBO_FILES[@]}" -gt 0 ]; then
  log "Building dtbo.img (${#DTBO_FILES[@]} merged overlays):"
  printf '  - %s\n' "${DTBO_FILES[@]##*/}"
  python3 "${TOOLS_DIR}/mkdtboimg.py" create "${DIST_DIR}/dtbo.img" --page_size=4096 "${DTBO_FILES[@]}"
else
  log "Warning: No .dtbo files found; skipping dtbo.img"
fi

# Helper: generate flat modules.dep, modules.alias, modules.softdep for a directory of *.ko files
generate_flat_mod_deps() {
  local target_dir="$1"
  local mod_prefix="${2:-}"
  local tmp_depmod="${WORKDIR}/depmod_tmp"
  rm -rf "${tmp_depmod}"
  mkdir -p "${tmp_depmod}/lib/modules/${KVER}"
  cp -a "${target_dir}/"*.ko "${tmp_depmod}/lib/modules/${KVER}/" 2>/dev/null || return 0
  : > "${tmp_depmod}/lib/modules/${KVER}/modules.order"
  if PATH="/sbin:/usr/sbin:${PATH}" command -v depmod >/dev/null 2>&1; then
    PATH="/sbin:/usr/sbin:${PATH}" depmod -b "${tmp_depmod}" "${KVER}"
    for meta in modules.dep modules.alias modules.softdep; do
      if [ -f "${tmp_depmod}/lib/modules/${KVER}/${meta}" ]; then
        cp "${tmp_depmod}/lib/modules/${KVER}/${meta}" "${target_dir}/"
      fi
    done
    if [ -n "${mod_prefix}" ] && [ -f "${target_dir}/modules.dep" ]; then
      python3 - "${target_dir}/modules.dep" "${mod_prefix}" <<'PYEOF'
import os, sys
dep_path, prefix = sys.argv[1:3]
if not prefix.endswith("/"):
    prefix += "/"
lines = []
with open(dep_path) as f:
    for line in f:
        line = line.strip()
        if ":" not in line:
            continue
        mod, rest = line.split(":", 1)
        mod_b = prefix + os.path.basename(mod.strip())
        deps_b = [prefix + os.path.basename(x) for x in rest.split() if x.strip()]
        if deps_b:
            lines.append(f"{mod_b}: {' '.join(deps_b)}\n")
        else:
            lines.append(f"{mod_b}:\n")
with open(dep_path, "w") as f:
    f.writelines(lines)
PYEOF
    fi
  fi
  rm -rf "${tmp_depmod}"
}

# Helper: build a tight, verified ext4 partition image with Android 0:0 ownership & SELinux xattrs
build_ext4_image() {
  local stage_dir="$1"
  local label="$2"
  local out_img="$3"
  local selinux_ctx="$4"
  local raw_mb
  raw_mb=$(du -sk "${stage_dir}" | awk '{print int($1 / 1024) + 16}')
  [ "${raw_mb}" -lt 16 ] && raw_mb=16
  rm -f "${out_img}"
  truncate -s "${raw_mb}M" "${out_img}"
  mkfs.ext4 -q -F -L "${label}" -b 4096 -d "${stage_dir}" "${out_img}"

  # Set root:root ownership & null-terminated security.selinux xattr on every inode
  python3 - "${out_img}" "${stage_dir}" "${selinux_ctx}" <<'PYEOF'
import os, subprocess, sys
img, stage, ctx = sys.argv[1:4]
cmds = [
    "set_inode_field / uid 0",
    "set_inode_field / gid 0",
    f"ea_set / security.selinux {ctx}\\000",
    "set_inode_field /lost+found uid 0",
    "set_inode_field /lost+found gid 0",
    f"ea_set /lost+found security.selinux {ctx}\\000",
]
for root, dirs, files in os.walk(stage):
    for name in sorted(dirs + files):
        rel = "/" + os.path.relpath(os.path.join(root, name), stage)
        cmds.append(f'set_inode_field "{rel}" uid 0')
        cmds.append(f'set_inode_field "{rel}" gid 0')
        cmds.append(f'ea_set "{rel}" security.selinux {ctx}\\000')
cmd_file = img + ".debugfs"
with open(cmd_file, "w") as f:
    f.write("\n".join(cmds) + "\n")
subprocess.check_call(["debugfs", "-w", "-f", cmd_file, img], stdout=subprocess.DEVNULL)
os.remove(cmd_file)
PYEOF

  if command -v resize2fs >/dev/null 2>&1; then
    e2fsck -fy "${out_img}" >/dev/null 2>&1 || true
    resize2fs -M "${out_img}" >/dev/null 2>&1 || true
  fi
  e2fsck -fn "${out_img}" >/dev/null || die "ext4 verification failed for ${out_img}"

  # Verify SELinux label and root ownership landed properly
  local got_ctx got_uid
  got_ctx="$(debugfs -R "ea_get /lib/modules/modules.load security.selinux" "${out_img}" 2>/dev/null || true)"
  echo "${got_ctx}" | grep -q "${selinux_ctx}" || die "SELinux label '${selinux_ctx}' missing in ${out_img} (got: ${got_ctx})"
  got_uid="$(debugfs -R "stat /lib/modules/modules.load" "${out_img}" 2>/dev/null | grep -E 'User:\s+0\s+Group:\s+0' || true)"
  [ -n "${got_uid}" ] || die "Expected uid/gid 0:0 on /lib/modules/modules.load in ${out_img}"
  log "Verified ${label}.img: ext4 OK, uid/gid=0:0, security.selinux=${selinux_ctx}"
}

# Helper: copy ordered module list (with .ko suffix) and verify completeness
stage_modules_load() {
  local list_file="$1"
  local out_file="$2"
  local mod_dir="$3"
  local label="$4"
  local strict="${5:-true}"

  python3 - "${list_file}" "${out_file}" "${mod_dir}" "${label}" "${strict}" <<'PYEOF'
import os, sys
list_file, out_file, mod_dir, label, strict = sys.argv[1:6]
present = {f for f in os.listdir(mod_dir) if f.endswith(".ko")}
entries, missing = [], []
with open(list_file) as f:
    for line in f:
        name = line.strip()
        if not name or name.startswith("#"):
            continue
        ko = name if name.endswith(".ko") else name + ".ko"
        if ko in present:
            entries.append(ko)
        else:
            missing.append(ko)
with open(out_file, "w") as out:
    for e in entries:
        out.write(e + "\n")
print(f"[CHECK] {label}: {len(entries)}/{len(entries) + len(missing)} modules present")
if missing:
    print(f"[MISSING] {label} ({len(missing)}): {', '.join(missing)}", file=sys.stderr)
    if strict == "true":
        sys.exit(1)
PYEOF
}

MOD_SRC_DIR="$(find "${MOD_STAGE}/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
[ -n "${MOD_SRC_DIR}" ] || die "No staged modules directory found in ${MOD_STAGE}/lib/modules"

# Flatten all built .ko files once + compute global modules.dep
ALL_MODS="${WORKDIR}/all_mods_flat"
rm -rf "${ALL_MODS}"
mkdir -p "${ALL_MODS}"
find "${MOD_SRC_DIR}" -type f -name "*.ko" -exec cp -f {} "${ALL_MODS}/" \;
generate_flat_mod_deps "${ALL_MODS}"
log "Total built .ko modules: $(find "${ALL_MODS}" -maxdepth 1 -name '*.ko' | wc -l)"

# 8b. system_dlkm.img (ext4 — exact 77 AOSPA GKI modules)
log "Building system_dlkm.img (ext4)..."
SDLKM_STAGE="${WORKDIR}/system_dlkm_stage"
rm -rf "${SDLKM_STAGE}"
mkdir -p "${SDLKM_STAGE}/lib/modules"
while IFS= read -r ko; do
  [ -z "${ko}" ] && continue
  [[ "${ko}" == \#* ]] && continue
  ko="${ko%.ko}.ko"
  if [ -f "${ALL_MODS}/${ko}" ]; then
    cp -f "${ALL_MODS}/${ko}" "${SDLKM_STAGE}/lib/modules/"
  fi
done < "${BUILDER_DIR}/config/system_dlkm_modules.load"
stage_modules_load \
  "${BUILDER_DIR}/config/system_dlkm_modules.load" \
  "${SDLKM_STAGE}/lib/modules/modules.load" \
  "${SDLKM_STAGE}/lib/modules" \
  "system_dlkm/modules.load" \
  "true"
generate_flat_mod_deps "${SDLKM_STAGE}/lib/modules" "/system_dlkm/lib/modules/"
build_ext4_image "${SDLKM_STAGE}" "system_dlkm" "${DIST_DIR}/system_dlkm.img" "u:object_r:system_dlkm_file:s0"

# 8c. vendor_dlkm.img (ext4 — all non-system_dlkm modules + ordered 238-entry AOSPA modules.load)
log "Building vendor_dlkm.img (ext4)..."
DLKM_STAGE="${WORKDIR}/vendor_dlkm_stage"
rm -rf "${DLKM_STAGE}"
mkdir -p "${DLKM_STAGE}/lib/modules"
EXCLUDE_SYS="${WORKDIR}/exclude_system_dlkm.txt"
sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' -e 's/\.ko$//' -e 's/$/.ko/' \
  "${BUILDER_DIR}/config/system_dlkm_modules.load" > "${EXCLUDE_SYS}"

(
  cd "${ALL_MODS}"
  for f in *.ko; do
    if ! grep -Fxq "${f}" "${EXCLUDE_SYS}"; then
      cp -f "${f}" "${DLKM_STAGE}/lib/modules/"
    fi
  done
)
stage_modules_load \
  "${BUILDER_DIR}/config/vendor_dlkm_modules.load" \
  "${DLKM_STAGE}/lib/modules/modules.load" \
  "${DLKM_STAGE}/lib/modules" \
  "vendor_dlkm/modules.load" \
  "${STRICT_DLKM_MODULES}"
cp -f "${BUILDER_DIR}/config/modules.blocklist" "${DLKM_STAGE}/lib/modules/modules.blocklist"
cp -f "${BUILDER_DIR}/config/system_dlkm.modules.blocklist" "${DLKM_STAGE}/lib/modules/system_dlkm.modules.blocklist"
generate_flat_mod_deps "${DLKM_STAGE}/lib/modules" "/vendor_dlkm/lib/modules/"
build_ext4_image "${DLKM_STAGE}" "vendor_dlkm" "${DIST_DIR}/vendor_dlkm.img" "u:object_r:vendor_file:s0"

# 8d. vendor_boot.img (header v4, page size 4096, AOSPA cmdline + modules.load WITH .ko suffix)
VRAM_STAGE="${WORKDIR}/vendor_ramdisk_stage"
rm -rf "${VRAM_STAGE}"
mkdir -p "${VRAM_STAGE}/lib/modules"

SEED_MODS="${WORKDIR}/vram_seed_modules.txt"
: > "${SEED_MODS}"
for list_file in \
  "${BUILDER_DIR}/config/vendor_boot_modules.load" \
  "${BUILDER_DIR}/config/vendor_boot_modules.load.recovery"; do
  sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' -e 's/\.ko$//' -e 's/$/.ko/' "${list_file}" >> "${SEED_MODS}"
done

for extra_mod in \
  hardware_info.ko \
  hdcp_qseecom_dlkm.ko \
  ktd3136_bl.ko \
  ocp2131_bias.ko \
  xiaomi_panel_notifier.ko \
  xiaomi_touch_notifier.ko \
  xiaomi_headset_touch_notifier.ko \
  xiaomi_usb_touch_notifier.ko \
  fts_8720.ko \
  nvt_36672c.ko \
  xiaomi_touch.ko \
  msm_drm.ko; do
  echo "${extra_mod}" >> "${SEED_MODS}"
done

# Expand transitive deps from ALL_MODS (includes zram.ko + zsmalloc.ko!)
python3 - "${SEED_MODS}" "${ALL_MODS}" "${VRAM_STAGE}/lib/modules" <<'PYEOF'
import os, shutil, sys
seed_file, all_dir, vram_dir = sys.argv[1:4]
dep_file = os.path.join(all_dir, "modules.dep")
deps = {}
if os.path.exists(dep_file):
    with open(dep_file) as f:
        for line in f:
            line = line.strip()
            if ":" not in line:
                continue
            mod, rest = line.split(":", 1)
            deps[os.path.basename(mod.strip())] = [os.path.basename(x) for x in rest.split() if x.strip()]

copied = set()
def copy_with_deps(m):
    if m in copied:
        return
    copied.add(m)
    for d in deps.get(m, []):
        copy_with_deps(d)
    src = os.path.join(all_dir, m)
    if os.path.exists(src):
        shutil.copy2(src, os.path.join(vram_dir, m))

with open(seed_file) as f:
    for line in f:
        m = line.strip()
        if m:
            copy_with_deps(m)

print(f"[CHECK] vendor_ramdisk staged {len([x for x in os.listdir(vram_dir) if x.endswith('.ko')])} .ko files")
PYEOF

stage_modules_load \
  "${BUILDER_DIR}/config/vendor_boot_modules.load" \
  "${VRAM_STAGE}/lib/modules/modules.load" \
  "${VRAM_STAGE}/lib/modules" \
  "vendor_ramdisk/modules.load" \
  "true"
stage_modules_load \
  "${BUILDER_DIR}/config/vendor_boot_modules.load.recovery" \
  "${VRAM_STAGE}/lib/modules/modules.load.recovery" \
  "${VRAM_STAGE}/lib/modules" \
  "vendor_ramdisk/modules.load.recovery" \
  "true"
cp -f "${BUILDER_DIR}/config/modules.blocklist" "${VRAM_STAGE}/lib/modules/modules.blocklist"
generate_flat_mod_deps "${VRAM_STAGE}/lib/modules" "/lib/modules/"

if [ -f "${DIST_DIR}/dtb" ]; then
  log "Building vendor_boot.img (header v4)..."
  (cd "${VRAM_STAGE}" && find . | cpio -o -H newc -R 0:0 --quiet | lz4 -l -12 --favor-decSpeed > "${WORKDIR}/vendor_ramdisk.cpio.lz4")

  cat > "${WORKDIR}/vendor_bootconfig.txt" <<'EOF'
androidboot.hardware=qcom
androidboot.load_modules_parallel=true
androidboot.memcg=1
androidboot.serialconsole=0
androidboot.usbcontroller=a600000.dwc3
EOF

  if [ -n "${STOCK_VENDOR_BOOT_URL:-}" ] && [ -z "${STOCK_VENDOR_BOOT_IMG:-}" ]; then
    STOCK_VENDOR_BOOT_IMG="${WORKDIR}/stock_vendor_boot.img"
    curl -fsSL "${STOCK_VENDOR_BOOT_URL}" -o "${STOCK_VENDOR_BOOT_IMG}"
  fi

  if [ -n "${STOCK_VENDOR_BOOT_IMG:-}" ] && [ -f "${STOCK_VENDOR_BOOT_IMG}" ]; then
    log "Repacking stock vendor_boot.img with updated modules via AOSP mkbootimg..."
    SVBOOT_UNPACK="${WORKDIR}/stock_vboot_unpack"
    SVBOOT_ROOT="${WORKDIR}/stock_vboot_root"
    rm -rf "${SVBOOT_UNPACK}" "${SVBOOT_ROOT}"
    mkdir -p "${SVBOOT_UNPACK}" "${SVBOOT_ROOT}"
    python3 "${TOOLS_DIR}/mkbootimg/unpack_bootimg.py" --boot_img "${STOCK_VENDOR_BOOT_IMG}" --out "${SVBOOT_UNPACK}"

    if [ -f "${SVBOOT_UNPACK}/vendor_ramdisk00" ]; then
      lz4 -df "${SVBOOT_UNPACK}/vendor_ramdisk00" "${WORKDIR}/stock_vram.cpio"
      (cd "${SVBOOT_ROOT}" && cpio -idmu --quiet < "${WORKDIR}/stock_vram.cpio")
      rm -rf "${SVBOOT_ROOT}/lib/modules"
      mkdir -p "${SVBOOT_ROOT}/lib/modules"
      cp -a "${VRAM_STAGE}/lib/modules/"* "${SVBOOT_ROOT}/lib/modules/"
      (cd "${SVBOOT_ROOT}" && find . | cpio -o -H newc -R 0:0 --quiet | lz4 -l -12 --favor-decSpeed > "${WORKDIR}/repacked_vram.cpio.lz4")

      python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
        --header_version 4 \
        --pagesize 4096 \
        --base 0x00000000 \
        --kernel_offset 0x00008000 \
        --ramdisk_offset 0x01000000 \
        --tags_offset 0x00000100 \
        --dtb_offset 0x01f00000 \
        --dtb "${SVBOOT_UNPACK}/dtb" \
        --vendor_cmdline "${AOSPA_VENDOR_CMDLINE}" \
        --vendor_bootconfig "${SVBOOT_UNPACK}/bootconfig" \
        --ramdisk_type platform \
        --ramdisk_name "" \
        --vendor_ramdisk_fragment "${WORKDIR}/repacked_vram.cpio.lz4" \
        --vendor_boot "${DIST_DIR}/vendor_boot.img"
    fi
  else
    python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
      --header_version 4 \
      --pagesize 4096 \
      --base 0x00000000 \
      --kernel_offset 0x00008000 \
      --ramdisk_offset 0x01000000 \
      --tags_offset 0x00000100 \
      --dtb_offset 0x01f00000 \
      --dtb "${DIST_DIR}/dtb" \
      --vendor_cmdline "${AOSPA_VENDOR_CMDLINE}" \
      --vendor_bootconfig "${WORKDIR}/vendor_bootconfig.txt" \
      --ramdisk_type platform \
      --ramdisk_name "" \
      --vendor_ramdisk_fragment "${WORKDIR}/vendor_ramdisk.cpio.lz4" \
      --vendor_boot "${DIST_DIR}/vendor_boot.img"
  fi
else
  log "Warning: dist/dtb not found; skipping vendor_boot.img"
fi

# 8e. boot.img (GKI boot image, header v4)
log "Building boot.img (header v4)..."
OS_PATCH_LEVEL="$(date -u +%Y-%m)"
if [ -n "${STOCK_BOOT_URL:-}" ] && [ -z "${STOCK_BOOT_IMG:-}" ]; then
  STOCK_BOOT_IMG="${WORKDIR}/stock_boot.img"
  curl -fsSL "${STOCK_BOOT_URL}" -o "${STOCK_BOOT_IMG}"
fi

if [ -n "${STOCK_BOOT_IMG:-}" ] && [ -f "${STOCK_BOOT_IMG}" ]; then
  log "Repacking stock boot.img with new kernel Image via AOSP mkbootimg..."
  SBOOT_UNPACK="${WORKDIR}/stock_boot_unpack"
  rm -rf "${SBOOT_UNPACK}"
  mkdir -p "${SBOOT_UNPACK}"
  python3 "${TOOLS_DIR}/mkbootimg/unpack_bootimg.py" --boot_img "${STOCK_BOOT_IMG}" --out "${SBOOT_UNPACK}"
  RAMDISK_ARG=()
  [ -f "${SBOOT_UNPACK}/ramdisk" ] && RAMDISK_ARG=(--ramdisk "${SBOOT_UNPACK}/ramdisk")
  python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
    --header_version 4 \
    --kernel "${IMAGE_PATH}" \
    "${RAMDISK_ARG[@]}" \
    --os_version "${OS_VERSION:-17.0.0}" \
    --os_patch_level "${OS_PATCH_LEVEL}" \
    --output "${DIST_DIR}/boot.img"
else
  python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
    --header_version 4 \
    --kernel "${IMAGE_PATH}" \
    --os_version "${OS_VERSION:-17.0.0}" \
    --os_patch_level "${OS_PATCH_LEVEL}" \
    --output "${DIST_DIR}/boot.img"
fi

# 9. Build AnyKernel3 flashable zip (Image + dtbo.img + system_dlkm.img + vendor_dlkm.img + vendor_ramdisk_modules)
log "Packaging AnyKernel3 flashable zip..."
AK3_WORK="${WORKDIR}/ak3_pkg"
rm -rf "${AK3_WORK}"
cp -r "${WORKDIR}/AnyKernel3" "${AK3_WORK}"
rm -rf "${AK3_WORK}/.git"
cp "${BUILDER_DIR}/anykernel.sh" "${AK3_WORK}/anykernel.sh"
cp "${BUILDER_DIR}/banner" "${AK3_WORK}/banner"
cp "${IMAGE_PATH}" "${AK3_WORK}/Image"
if [ -f "${DIST_DIR}/dtbo.img" ]; then
  cp "${DIST_DIR}/dtbo.img" "${AK3_WORK}/dtbo.img"
fi
cp "${DIST_DIR}/system_dlkm.img" "${AK3_WORK}/system_dlkm.img"
cp "${DIST_DIR}/vendor_dlkm.img" "${AK3_WORK}/vendor_dlkm.img"
mkdir -p "${AK3_WORK}/vendor_ramdisk_modules"
cp -a "${VRAM_STAGE}/lib/modules/"* "${AK3_WORK}/vendor_ramdisk_modules/"

TIMESTAMP="$(date -u +%Y%m%d-%H%M)"
ZIP_NAME="Sky-Perf+-AOSPA-${DEVICE_NAME}-${VARIANT}-${KVER}-${TIMESTAMP}.zip"

(cd "${AK3_WORK}" && zip -r9 "${DIST_DIR}/${ZIP_NAME}" . -x '*.git*')

log "Build complete! (${KVER})"
ls -lh "${DIST_DIR}"
