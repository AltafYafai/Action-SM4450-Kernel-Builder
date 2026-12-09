# Action-SM4450-Kernel-Builder

GitHub Actions & local builder for **Xiaomi SM4450 (`sky` / `parrot` — Redmi 12 5G / POCO M6 Pro 5G)** using:

- [`AltafYafai/android_kernel_xiaomi_sm4450`](https://github.com/AltafYafai/android_kernel_xiaomi_sm4450)
- [`AltafYafai/android_kernel_xiaomi_sm4450-devicetrees`](https://github.com/AltafYafai/android_kernel_xiaomi_sm4450-devicetrees)
- [`AltafYafai/android_kernel_xiaomi_sm4450-modules`](https://github.com/AltafYafai/android_kernel_xiaomi_sm4450-modules)
- [`AltafYafai/AnyKernel3`](https://github.com/AltafYafai/AnyKernel3/tree/sky) (`sky` branch)

## GitHub Actions Usage
1. Open the **Actions** tab → **Build SM4450 Kernel** → **Run workflow**.
2. Choose:
   - `branch`: `lineage-24.0`
   - `variant`: `perf` | `consolidate` | `nethunter`
   - `device_name`: `sky`
   - `build_oot_modules`: `true` / `false`
   - `release`: `true` / `false`
3. Download the flashable AnyKernel3 `.zip` from **Releases** or workflow **Artifacts**.

## Local Usage
```bash
chmod +x build.sh
VARIANT=perf ./build.sh
```
Outputs are written to `dist/`:
- `SM4450-*.zip` (AnyKernel3 flashable zip)
- `boot.img` (fastboot flashable GKI boot v4)
- `vendor_boot.img` (fastboot flashable vendor_boot v4)
- `vendor_dlkm.img` (fastboot flashable vendor_dlkm ext4)
- `dtbo.img` (fastboot flashable dtbo)
- `Image` & `modules.tar.gz`
