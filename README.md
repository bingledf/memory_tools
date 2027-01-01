# memory_tools

## `adb_mem_recon.sh`

An ADB-based volatile memory reconnaissance and acquisition helper for Android devices.

### What it does
* **Default mode (no `-r` or `-p`):** Collects device/kernel info, checks memory acquisition readiness (`/dev/mem`, `/proc/kcore`, `/proc/iomem`, `/proc/config.gz`, `/proc/modules`, existing `.ko` `vermagic`), and captures volatile OS state (`ps`, `ss`/`netstat`, `lsof`, `dmesg`, `logcat`) without writing to device flash.
* **`-r`:** Tests `/dev/mem` readability and dumps `System RAM` ranges from `/proc/iomem` to the host via `adb exec-out`.
* **`-p <PID>`:** Dumps readable, non-device memory regions for a specific process via `/proc/<pid>/maps` and `/proc/<pid>/mem`.

### Usage
```bash
./adb_mem_recon.sh [-s <serial>] [-o <dir>] [-r] [-p <pid>]
```

### Target Compatibility
* **Default recon:** Broadly compatible with Android devices (Android ~5–14+, `armv7l`, `arm64`, `x86`, `x86_64`) over USB or TCP `adb`. Root (`uid=0`) is required for `/proc/iomem`, `dmesg`, `/proc/config.gz`, and `/proc/modules`.
* **Process dumps (`-p`):** Works on rooted Android devices where SELinux permits the `adb` root shell to read `/proc/<pid>/mem` (most reliable on Android 5–7, `userdebug`/`eng` builds, or permissive SELinux; 64-bit high kernel addresses may hit `bash` signed 64-bit arithmetic limits).
* **Physical RAM dumps (`-r`):** Only works on older, embedded, or custom/engineering kernels where `/dev/mem` is enabled and `CONFIG_STRICT_DEVMEM` is disabled (modern production Android devices disable or restrict `/dev/mem`).
