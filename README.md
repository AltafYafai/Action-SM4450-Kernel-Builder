# Action-SM4450-Kernel-Builder (AOSPA)

GitHub Actions & local builder for **Xiaomi SM4450 (`sky` / `parrot` — Redmi 12 5G / POCO M6 Pro 5G)** targeting **AOSPA `calcite-6.6`** ONLY, matched against:

- [`suvojeet-sengupta/device_xiaomi_sky-kernel`](https://github.com/suvojeet-sengupta/device_xiaomi_sky-kernel) (`calcite-6.6`)
- [`suvojeet-sengupta/device_xiaomi_sky_aospa`](https://github.com/suvojeet-sengupta/device_xiaomi_sky_aospa) (`calcite-6.6`)

Source repositories:
- [`AltafYafai/android_kernel_xiaomi_sm4450`](https://github.com/AltafYafai/android_kernel_xiaomi_sm4450)
- [`AltafYafai/android_kernel_xiaomi_sm4450-devicetrees`](https://github.com/AltafYafai/android_kernel_xiaomi_sm4450-devicetrees)
- [`AltafYafai/android_kernel_xiaomi_sm4450-modules`](https://github.com/AltafYafai/android_kernel_xiaomi_sm4450-modules)
- [`AltafYafai/AnyKernel3`](https://github.com/AltafYafai/AnyKernel3/tree/sky) (`sky` branch)

## GitHub Actions Usage
1. Open the **Actions** tab → **Build SM4450 Kernel (AOSPA)** → **Run workflow**.
2. Choose:
   - `branch`: `lineage-24.0`
   - `variant`: `perf` | `consolidate` | `nethunter`
   - `device_name`: `sky`
   - `build_oot_modules`: `true`
   - `strict_dlkm_modules`: `true`
   - `lto_mode`: `full` (default; `thin` | `none`)
   - `strip_debug`: `true` (default — drops DWARF5/BTF/KASAN_HW_TAGS/UBSAN while keeping `CFI_CLANG` & `MODVERSIONS`)
   - Toolchain: `clang-r596125` (Clang 22.0.2 from `refs/tags/android-17.0.0_r2`)
   - `release`: `true` / `false`
3. Download the flashable AnyKernel3 `.zip` (or individual `ext4` / `boot` images) from **Releases** or workflow **Artifacts**.

## Local Usage
```bash
chmod +x build.sh
VARIANT=perf ./build.sh
```
Outputs are written to `dist/`:
- `MiaKhalifa-AOSPA-sky-*.zip` (AnyKernel3 flashable zip: `Image` + `system_dlkm.img` + `vendor_dlkm.img` + `vendor_ramdisk_modules`)
- `boot.img` (GKI boot v4)
- `vendor_boot.img` (vendor_boot v4 with AOSPA cmdline & `.ko`-suffixed `modules.load`)
- `vendor_dlkm.img` (verified `ext4`, ordered 238-entry `modules.load`, `system_dlkm.modules.blocklist`)
- `system_dlkm.img` (verified `ext4`, 77 AOSPA GKI modules)
- `dtbo.img`
- `Image` & `modules.tar.gz`
