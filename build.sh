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
LTO_MODE="${LTO_MODE:-none}"               # full | thin | none
STRIP_DEBUG="${STRIP_DEBUG:-false}"        # Disable DWARF/BTF/sanitizers for faster builds & lower RAM
MATCH_STOCK_CONFIG="${MATCH_STOCK_CONFIG:-true}" # Match stock LineageOS 24.0 IKCONFIG defaults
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

if [ "${MATCH_STOCK_CONFIG}" = "true" ]; then
  log "Matching stock LineageOS 24.0 kernel config options..."
  ./scripts/config --file "${OUT_DIR}/.config" \
    --disable SCHED_WLT \
    --disable SCHED_CASS \
    --disable QCOM_DYNAMIC_RAMOOPS \
    --disable QCOM_PMIC_ECID \
    --disable WQ_POWER_EFFICIENT_DEFAULT \
    --disable DEFAULT_BBR \
    --enable DEFAULT_CUBIC \
    --set-str DEFAULT_TCP_CONG "cubic" \
    --disable NET_SCH_DEFAULT \
    --disable DEFAULT_FQ_CODEL \
    --enable MODULE_ALLOW_BTF_MISMATCH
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
make -j"${JOBS}" "${MAKE_ARGS[@]}" INSTALL_MOD_STRIP=1 INSTALL_MOD_PATH="${MOD_STAGE}" modules_install

# 6. Build Out-of-Tree QCOM / NXP / Xiaomi Modules (if enabled)
KVER="$(make -s "${MAKE_ARGS[@]}" kernelrelease || echo '6.6.162-MiaKhalifa')"

EXTRA_SYMS=""
build_oot_module() {
  local rel_dir="$1"
  local required="${2:-false}"
  shift 2
  local mod_dir="${WORKDIR}/modules/${rel_dir}"
  if [ ! -d "${mod_dir}" ]; then
    return 0
  fi

  log "Building OOT module: ${rel_dir}..."
  local sym_args=()
  if [ -n "${EXTRA_SYMS}" ]; then
    sym_args=("KBUILD_EXTRA_SYMBOLS=${EXTRA_SYMS}")
  fi

  if make -j"${JOBS}" "${MAKE_ARGS[@]}" \
    KERNEL_SRC="${WORKDIR}/kernel" \
    M="${mod_dir}" \
    "${sym_args[@]}" \
    "$@" \
    modules; then
    make -j"${JOBS}" "${MAKE_ARGS[@]}" \
      KERNEL_SRC="${WORKDIR}/kernel" \
      M="${mod_dir}" \
      INSTALL_MOD_STRIP=1 \
      INSTALL_MOD_PATH="${MOD_STAGE}" \
      modules_install || true
    if [ -f "${mod_dir}/Module.symvers" ]; then
      EXTRA_SYMS="${EXTRA_SYMS:+${EXTRA_SYMS} }${mod_dir}/Module.symvers"
    fi
  else
    if [ "${required}" = "true" ]; then
      echo "Error: Required OOT module '${rel_dir}' failed to build." >&2
      exit 1
    fi
    log "Warning: OOT module '${rel_dir}' failed; continuing."
  fi
}

if [ "${BUILD_OOT_MODULES}" = "true" ] && [ -d "${WORKDIR}/modules" ]; then
  # Some QCOM OOT trace headers (e.g. securemsm-kernel) use ../../../../sm4450-modules/... relative to kernel/include/trace
  ln -sfn "${WORKDIR}/modules" "$(dirname "${WORKDIR}")/sm4450-modules"

  build_oot_module "qcom/opensource/mm-drivers/hw_fence" false \
    "MSM_HW_FENCE_ROOT=${WORKDIR}/modules/qcom/opensource/mm-drivers/"
  build_oot_module "qcom/opensource/mm-drivers/msm_ext_display" false \
    "MSM_EXT_DISPLAY_ROOT=${WORKDIR}/modules/qcom/opensource/mm-drivers" \
    "EXTRA_CFLAGS=-I${WORKDIR}/modules/qcom/opensource/mm-drivers/msm_ext_display/include"
  build_oot_module "qcom/opensource/mm-drivers/sync_fence" false \
    "SYNC_FENCE_ROOT=${WORKDIR}/modules/qcom/opensource/mm-drivers/"
  build_oot_module "qcom/opensource/securemsm-kernel" true \
    "SSG_MODULE_ROOT=${WORKDIR}/modules/qcom/opensource/securemsm-kernel" \
    "CONFIG_DISABLE_TEST_MODULES=y"
  build_oot_module "xiaomi" true \
    "EXTRA_CFLAGS=-I${WORKDIR}/modules/xiaomi/include"
  build_oot_module "qcom/opensource/mmrm-driver" false \
    "MMRM_ROOT=${WORKDIR}/modules/qcom/opensource/mmrm-driver"
  build_oot_module "qcom/opensource/synx-kernel" false
  build_oot_module "qcom/opensource/spu-kernel" false
  build_oot_module "qcom/opensource/display-drivers" true \
    "DISPLAY_ROOT=${WORKDIR}/modules/qcom/opensource/display-drivers" \
    "CONFIG_DRM_MSM=m"
  if [ -z "$(find "${MOD_STAGE}" -name "msm_drm.ko" -print -quit)" ]; then
    echo "Error: msm_drm.ko was not built/installed by display-drivers!" >&2
    exit 1
  fi
  build_oot_module "qcom/opensource/graphics-kernel" false \
    "KGSL_PATH=${WORKDIR}/modules/qcom/opensource/graphics-kernel"
  build_oot_module "qcom/opensource/video-driver" false \
    "VIDEO_ROOT=${WORKDIR}/modules/qcom/opensource/video-driver"
  build_oot_module "qcom/opensource/camera-kernel" false \
    "CAMERA_KERNEL_ROOT=${WORKDIR}/modules/qcom/opensource/camera-kernel" \
    "KERNEL_ROOT=${WORKDIR}/kernel"
  build_oot_module "qcom/opensource/audio-kernel" false \
    "AUDIO_ROOT=${WORKDIR}/modules/qcom/opensource/audio-kernel"
  build_oot_module "qcom/opensource/bt-kernel" false \
    "EXTRA_CFLAGS=-I${WORKDIR}/modules/qcom/opensource/bt-kernel/pwr"
  build_oot_module "qcom/opensource/dsp-kernel" false \
    "DSP_ROOT=${WORKDIR}/modules/qcom/opensource/dsp-kernel"
  build_oot_module "qcom/opensource/dataipa" false \
    "M=../modules/qcom/opensource/dataipa"
  build_oot_module "nxp/opensource/driver" false \
    "NFC_ROOT=${WORKDIR}/modules/nxp/opensource/driver"
fi

# 7. Package Artifacts + AnyKernel3 Zip
IMAGE_PATH="${OUT_DIR}/arch/arm64/boot/Image"
if [ ! -f "${IMAGE_PATH}" ]; then
  echo "Error: Kernel Image not found at ${IMAGE_PATH}" >&2
  exit 1
fi

cp "${IMAGE_PATH}" "${DIST_DIR}/Image"

# Collect device-specific top-level DTBs & DTBOs (e.g. ravelin-sky-*.dtb / ravelin-sky-*.dtbo)
mkdir -p "${DIST_DIR}/dtbs"
find "${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom" -maxdepth 1 -type f \( -name "*${DEVICE_NAME}*.dtb" -o -name "*${DEVICE_NAME}*.dtbo" \) -exec cp {} "${DIST_DIR}/dtbs/" \; || true
if [ -z "$(ls -A "${DIST_DIR}/dtbs" 2>/dev/null)" ]; then
  find "${OUT_DIR}/arch/arm64/boot/dts/vendor" -type f \( -name "*${DEVICE_NAME}*.dtb" -o -name "*${DEVICE_NAME}*.dtbo" \) -exec cp {} "${DIST_DIR}/dtbs/" \; || true
fi
if [ -z "$(ls -A "${DIST_DIR}/dtbs" 2>/dev/null)" ]; then
  find "${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom" -maxdepth 1 -type f \( -name "*parrot*.dtb" -o -name "*parrot*.dtbo" \) -exec cp {} "${DIST_DIR}/dtbs/" \; || true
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

# Helper: generate flat modules.dep, modules.alias, modules.softdep for a directory of *.ko files
# Optional 2nd arg: path prefix for modules.dep entries (e.g. "/lib/modules/" or "/vendor_dlkm/lib/modules/")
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

# 8b. vendor_dlkm.img (EROFS filesystem image with flat /lib/modules/*.ko)
DLKM_STAGE="${WORKDIR}/vendor_dlkm_stage"
rm -rf "${DLKM_STAGE}"
mkdir -p "${DLKM_STAGE}/lib/modules"

MOD_SRC_DIR="$(find "${MOD_STAGE}/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
if [ -n "${MOD_SRC_DIR}" ]; then
  log "Building vendor_dlkm.img..."
  find "${MOD_SRC_DIR}" -type f -name "*.ko" -exec cp -f {} "${DLKM_STAGE}/lib/modules/" \;
  generate_flat_mod_deps "${DLKM_STAGE}/lib/modules" "/vendor_dlkm/lib/modules/"
  [ -f "${BUILDER_DIR}/config/modules.blocklist" ] && cp -f "${BUILDER_DIR}/config/modules.blocklist" "${DLKM_STAGE}/lib/modules/"

  # Build modules.load excluding first-stage vendor_boot & system_dlkm modules
  EXCLUDE_MODS="${WORKDIR}/exclude_dlkm_modules.txt"
  : > "${EXCLUDE_MODS}"
  for list_file in "${BUILDER_DIR}/config/vendor_boot_modules.load" "${WORKDIR}/kernel/modules.list.msm.parrot" "${WORKDIR}/kernel/android/gki_system_dlkm_modules"; do
    if [ -f "${list_file}" ]; then
      sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' -e 's|.*/||' -e 's/$/.ko/' -e 's/\.ko\.ko$/.ko/' "${list_file}" >> "${EXCLUDE_MODS}"
    fi
  done
  (
    cd "${DLKM_STAGE}/lib/modules"
    if [ -s "${EXCLUDE_MODS}" ]; then
      find . -maxdepth 1 -type f -name "*.ko" -printf "%f\n" | sort | grep -Fxv -f "${EXCLUDE_MODS}" > modules.load || true
    else
      find . -maxdepth 1 -type f -name "*.ko" -printf "%f\n" | sort > modules.load
    fi
  )

  if command -v mkfs.erofs >/dev/null 2>&1; then
    log "Building vendor_dlkm.img (EROFS)..."
    mkfs.erofs -zlz4hc "${DIST_DIR}/vendor_dlkm.img" "${DLKM_STAGE}"
  else
    log "Building vendor_dlkm.img (ext4)..."
    DLKM_SIZE_MB=$(du -sm "${DLKM_STAGE}" | awk '{print $1 + 32}')
    truncate -s "${DLKM_SIZE_MB}M" "${DIST_DIR}/vendor_dlkm.img"
    mkfs.ext4 -q -F -L vendor_dlkm -b 4096 -d "${DLKM_STAGE}" "${DIST_DIR}/vendor_dlkm.img"
  fi
else
  log "Warning: No staged modules found; skipping vendor_dlkm.img"
fi

# 8c. vendor_boot.img (header v4, page size 4096, dtb + first-stage vendor ramdisk)
if [ -f "${DIST_DIR}/dtb" ]; then
  log "Building vendor_boot.img (header v4)..."
  VRAM_STAGE="${WORKDIR}/vendor_ramdisk_stage"
  rm -rf "${VRAM_STAGE}"
  mkdir -p "${VRAM_STAGE}/lib/modules"

  # Copy first-stage + recovery modules matching stock LineageOS 24.0 vendor_boot architecture
  if [ -n "${MOD_SRC_DIR}" ]; then
    SEED_MODS="${WORKDIR}/vram_seed_modules.txt"
    : > "${SEED_MODS}"
    for list_file in \
      "${BUILDER_DIR}/config/vendor_boot_modules.load" \
      "${BUILDER_DIR}/config/vendor_boot_modules.load.recovery" \
      "${WORKDIR}/kernel/modules.list.msm.parrot"; do
      if [ -f "${list_file}" ]; then
        sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' -e 's|.*/||' -e 's/$/.ko/' -e 's/\.ko\.ko$/.ko/' "${list_file}" >> "${SEED_MODS}"
      fi
    done

    for extra_mod in \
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

    # Expand transitive dependencies from DLKM_STAGE/lib/modules/modules.dep & copy all .ko files
    python3 - "${SEED_MODS}" "${DLKM_STAGE}/lib/modules" "${VRAM_STAGE}/lib/modules" \
      "${BUILDER_DIR}/config/vendor_boot_modules.load" \
      "${BUILDER_DIR}/config/vendor_boot_modules.load.recovery" <<'PYEOF'
import os, shutil, sys
seed_file, dlkm_dir, vram_dir, stock_load_file, stock_rec_file = sys.argv[1:6]
dep_file = os.path.join(dlkm_dir, "modules.dep")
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
    src = os.path.join(dlkm_dir, m)
    if os.path.exists(src):
        shutil.copy2(src, os.path.join(vram_dir, m))

with open(seed_file) as f:
    for line in f:
        m = line.strip()
        if m:
            copy_with_deps(m)

present = {f for f in os.listdir(vram_dir) if f.endswith(".ko")}

# Write modules.load WITHOUT .ko suffix (exact match to LineageOS 24.0 vendor_boot)
if os.path.exists(stock_load_file):
    load_entries = []
    with open(stock_load_file) as f:
        for line in f:
            name = line.strip()
            if not name or name.startswith("#"):
                continue
            base = name[:-3] if name.endswith(".ko") else name
            if (base + ".ko") in present:
                load_entries.append(base)
    with open(os.path.join(vram_dir, "modules.load"), "w") as out:
        for entry in load_entries:
            out.write(entry + "\n")

# Write modules.load.recovery WITH .ko suffix (exact match to LineageOS 24.0 vendor_boot)
if os.path.exists(stock_rec_file):
    rec_entries = []
    with open(stock_rec_file) as f:
        for line in f:
            name = line.strip()
            if not name or name.startswith("#"):
                continue
            ko = name if name.endswith(".ko") else (name + ".ko")
            if ko in present:
                rec_entries.append(ko)
    with open(os.path.join(vram_dir, "modules.load.recovery"), "w") as out:
        for entry in rec_entries:
            out.write(entry + "\n")
print(f"Staged {len(present)} .ko files in vendor_boot/lib/modules")
PYEOF

    generate_flat_mod_deps "${VRAM_STAGE}/lib/modules" "/lib/modules/"
    [ -f "${BUILDER_DIR}/config/modules.blocklist" ] && cp -f "${BUILDER_DIR}/config/modules.blocklist" "${VRAM_STAGE}/lib/modules/"
  fi

  (cd "${VRAM_STAGE}" && find . | cpio -o -H newc --quiet | lz4 -l -12 --favor-decSpeed > "${WORKDIR}/vendor_ramdisk.cpio.lz4")

  cat > "${WORKDIR}/vendor_bootconfig.txt" <<'EOF'
androidboot.hardware=qcom
androidboot.memcg=1
androidboot.usbcontroller=a600000.dwc3
androidboot.load_modules_parallel=true
androidboot.serialconsole=0
EOF

  # If STOCK_VENDOR_BOOT_IMG (or STOCK_VENDOR_BOOT_URL) is provided, inject our modules into it cleanly via AOSP mkbootimg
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
      (cd "${SVBOOT_ROOT}" && find . | cpio -o -H newc --quiet | lz4 -l -12 --favor-decSpeed > "${WORKDIR}/repacked_vram.cpio.lz4")

      python3 "${TOOLS_DIR}/mkbootimg/mkbootimg.py" \
        --header_version 4 \
        --pagesize 4096 \
        --base 0x00000000 \
        --kernel_offset 0x00008000 \
        --ramdisk_offset 0x01000000 \
        --tags_offset 0x00000100 \
        --dtb_offset 0x01f00000 \
        --dtb "${SVBOOT_UNPACK}/dtb" \
        --vendor_cmdline " bootconfig" \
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
      --vendor_cmdline " bootconfig" \
      --vendor_bootconfig "${WORKDIR}/vendor_bootconfig.txt" \
      --ramdisk_type platform \
      --ramdisk_name "" \
      --vendor_ramdisk_fragment "${WORKDIR}/vendor_ramdisk.cpio.lz4" \
      --vendor_boot "${DIST_DIR}/vendor_boot.img"
  fi
else
  log "Warning: dist/dtb not found; skipping vendor_boot.img"
fi

# 8d. boot.img (GKI boot image, header v4)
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

# 9. Build AnyKernel3 flashable zip (Image + vendor_dlkm.img + vendor_ramdisk modules; preserve ROM dtb/dtbo)
log "Packaging AnyKernel3 flashable zip..."
AK3_WORK="${WORKDIR}/ak3_pkg"
rm -rf "${AK3_WORK}"
cp -r "${WORKDIR}/AnyKernel3" "${AK3_WORK}"
rm -rf "${AK3_WORK}/.git"
cp "${BUILDER_DIR}/anykernel.sh" "${AK3_WORK}/anykernel.sh"
cp "${IMAGE_PATH}" "${AK3_WORK}/Image"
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
