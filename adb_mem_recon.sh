#!/usr/bin/env bash
# adb_mem_recon.sh - Volatile memory & acquisition readiness script over ADB
# Collects kernel/memory acquisition metadata, captures volatile OS state,
# and optionally dumps System RAM (/dev/mem) or a specific process (/proc/<pid>/mem).

set -uo pipefail

ADB_TARGET=""
DUMP_RAM=0
DUMP_PID=""
OUT_DIR="mem_recon_$(date +%Y%m%d_%H%M%S)"

usage() {
    cat <<EOF
Usage: $0 [options]
  -s <serial>   ADB device serial or host:port (e.g. 192.168.0.1:5555)
  -o <dir>      Output directory (default: mem_recon_<timestamp>)
  -r            Attempt physical System RAM dump via /dev/mem (using /proc/iomem ranges)
  -p <pid>      Attempt process memory dump via /proc/<pid>/maps and /proc/<pid>/mem
  -h            Show this help
EOF
    exit 1
}

while getopts "s:o:rp:h" opt; do
    case "$opt" in
        s) ADB_TARGET="-s $OPTARG" ;;
        o) OUT_DIR="$OPTARG" ;;
        r) DUMP_RAM=1 ;;
        p) DUMP_PID="$OPTARG" ;;
        h) usage ;;
        *) usage ;;
    esac
done

adb_cmd() {
    # shellcheck disable=SC2086
    adb $ADB_TARGET "$@"
}

echo "[*] Checking ADB connection..."
if ! adb_cmd get-state >/dev/null 2>&1; then
    echo "[!] No ADB device ready. Check USB/TCP connection (or pass -s <serial>)."
    exit 1
fi

mkdir -p "$OUT_DIR"
echo "[*] Saving output to: $OUT_DIR"

# Run full recon only when neither -r nor -p is specified
if [[ "$DUMP_RAM" -eq 0 && -z "$DUMP_PID" ]]; then
    # 1. Identity & privilege check
    ID_OUT=$(adb_cmd shell id 2>/dev/null | tr -d '\r')
    UNAME_OUT=$(adb_cmd shell uname -a 2>/dev/null | tr -d '\r')
    ARCH_OUT=$(adb_cmd shell uname -m 2>/dev/null | tr -d '\r')

    echo "[*] ID:    $ID_OUT"
    echo "[*] Uname: $UNAME_OUT"
    echo "[*] Arch:  $ARCH_OUT"

    {
        echo "=== Identity & Kernel ==="
        echo "id: $ID_OUT"
        echo "uname: $UNAME_OUT"
        echo "arch: $ARCH_OUT"
        echo ""
        echo "=== Build Properties ==="
        adb_cmd shell "getprop ro.product.model; getprop ro.hardware; getprop ro.board.platform; getprop ro.build.version.release; getprop ro.build.type" 2>/dev/null | tr -d '\r'
    } > "$OUT_DIR/device_info.txt"

    if [[ "$ID_OUT" != *"uid=0"* ]]; then
        echo "[!] Warning: ADB shell is NOT running as root (uid=0). Physical/other-process RAM dumps will likely be blocked."
    fi

    # 2. Kernel config & module readiness (for LiME / /dev/mem / /proc/kcore)
    echo "[*] Checking kernel config and memory interfaces..."
    {
        echo "=== Memory Devices ==="
        adb_cmd shell "ls -la /dev/mem /dev/fmem /proc/kcore /proc/iomem /proc/config.gz 2>&1" | tr -d '\r'
        echo ""
        echo "=== Kernel Config (memory & modules) ==="
        adb_cmd shell "zcat /proc/config.gz 2>/dev/null | grep -E 'CONFIG_MODULES|CONFIG_MODULE_SIG|CONFIG_MODVERSIONS|CONFIG_DEVMEM|CONFIG_STRICT_DEVMEM|CONFIG_PROC_KCORE|CONFIG_KALLSYMS|CONFIG_BPF'" | tr -d '\r' || true
        echo ""
        echo "=== Loaded Modules (/proc/modules) ==="
        adb_cmd shell "cat /proc/modules 2>&1" | tr -d '\r'
        echo ""
        echo "=== Existing .ko vermagic (useful if compiling LiME) ==="
        adb_cmd shell "find /system /vendor /lib -name '*.ko' 2>/dev/null | head -n 5 | xargs -r modinfo 2>/dev/null | grep -E 'filename|vermagic'" | tr -d '\r' || true
    } > "$OUT_DIR/kernel_readiness.txt"

    # Capture /proc/iomem and /proc/meminfo
    adb_cmd shell "cat /proc/iomem 2>/dev/null" | tr -d '\r' > "$OUT_DIR/iomem.txt"
    adb_cmd shell "cat /proc/meminfo 2>/dev/null" | tr -d '\r' > "$OUT_DIR/meminfo.txt"

    echo "[*] System RAM ranges from /proc/iomem:"
    grep -i "System RAM" "$OUT_DIR/iomem.txt" || echo "    (none readable)"

    # 3. Volatile OS state (does not modify flash)
    echo "[*] Capturing volatile OS state (ps, netstat/ss, lsof, dmesg, logcat)..."
    PS_LINES=$(adb_cmd shell "ps -A 2>/dev/null | wc -l" | tr -d '\r ')
    if [[ "${PS_LINES:-0}" -gt 2 ]]; then
        adb_cmd shell "ps -A" | tr -d '\r' > "$OUT_DIR/ps.txt"
    else
        adb_cmd shell "ps" | tr -d '\r' > "$OUT_DIR/ps.txt"
    fi
    adb_cmd shell "ss -tunap 2>/dev/null || netstat -tunap 2>/dev/null || netstat -an" | tr -d '\r' > "$OUT_DIR/network.txt"
    adb_cmd shell "lsof 2>/dev/null" | tr -d '\r' > "$OUT_DIR/lsof.txt" || true
    adb_cmd shell "dmesg 2>/dev/null" | tr -d '\r' > "$OUT_DIR/dmesg.txt"
    adb_cmd shell "logcat -d 2>/dev/null" | tr -d '\r' > "$OUT_DIR/logcat.txt"

    # 4. Test /dev/mem readability (1 page read)
    if adb_cmd shell "test -r /dev/mem" 2>/dev/null; then
        FIRST_RANGE=$(grep -i "System RAM" "$OUT_DIR/iomem.txt" | head -n 1 | awk -F: '{print $1}' | tr -d ' ')
        if [[ -n "$FIRST_RANGE" ]]; then
            START_HEX="0x${FIRST_RANGE%-*}"
            SKIP_PAGES=$(( START_HEX / 4096 ))
            TEST_BYTES=$(adb_cmd exec-out "dd if=/dev/mem bs=4096 skip=$SKIP_PAGES count=1 2>/dev/null" | wc -c)
            if [[ "$TEST_BYTES" -eq 4096 ]]; then
                echo "[+] /dev/mem test read succeeded at $START_HEX (4096 bytes)."
            else
                echo "[-] /dev/mem exists but test read returned $TEST_BYTES bytes (likely CONFIG_STRICT_DEVMEM=y)."
            fi
        fi
    else
        echo "[-] /dev/mem is not present or not readable."
    fi

    echo "[*] Done. Review $OUT_DIR/kernel_readiness.txt for next steps."
    exit 0
fi

# -r: Dump System RAM ranges via /dev/mem
if [[ "$DUMP_RAM" -eq 1 ]]; then
    adb_cmd shell "cat /proc/iomem 2>/dev/null" | tr -d '\r' > "$OUT_DIR/iomem.txt"
    DEVMEM_OK=0
    if adb_cmd shell "test -r /dev/mem" 2>/dev/null; then
        FIRST_RANGE=$(grep -i "System RAM" "$OUT_DIR/iomem.txt" | head -n 1 | awk -F: '{print $1}' | tr -d ' ')
        if [[ -n "$FIRST_RANGE" ]]; then
            START_HEX="0x${FIRST_RANGE%-*}"
            SKIP_PAGES=$(( START_HEX / 4096 ))
            TEST_BYTES=$(adb_cmd exec-out "dd if=/dev/mem bs=4096 skip=$SKIP_PAGES count=1 2>/dev/null" | wc -c)
            [[ "$TEST_BYTES" -eq 4096 ]] && DEVMEM_OK=1
        fi
    fi

    if [[ "$DEVMEM_OK" -ne 1 ]]; then
        echo "[!] Cannot dump physical RAM via /dev/mem (/dev/mem missing, unreadable, or restricted)."
    else
        mkdir -p "$OUT_DIR/ram_dump"
        echo "[*] Dumping System RAM ranges via /dev/mem..."
        while IFS= read -r line; do
            RANGE=$(echo "$line" | awk -F: '{print $1}' | tr -d ' ')
            START_HEX="0x${RANGE%-*}"
            END_HEX="0x${RANGE#*-}"
            # Inclusive end address -> +1 byte
            SIZE=$(( END_HEX - START_HEX + 1 ))
            SKIP=$(( START_HEX / 4096 ))
            COUNT=$(( SIZE / 4096 ))
            OUT_FILE="$OUT_DIR/ram_dump/ram_${START_HEX}_${END_HEX}.bin"
            echo "    Dumping $START_HEX - $END_HEX ($(( SIZE / 1048576 )) MB) -> $OUT_FILE"
            adb_cmd exec-out "dd if=/dev/mem bs=4096 skip=$SKIP count=$COUNT 2>/dev/null" > "$OUT_FILE"
        done < <(grep -i "System RAM" "$OUT_DIR/iomem.txt")
        echo "[+] RAM dump complete."
    fi
fi

# -p <pid>: Dump a specific process's readable memory via /proc/<pid>/mem
if [[ -n "$DUMP_PID" ]]; then
    echo "[*] Dumping readable memory regions for PID $DUMP_PID..."
    mkdir -p "$OUT_DIR/pid_${DUMP_PID}"
    adb_cmd shell "cat /proc/$DUMP_PID/maps 2>/dev/null" | tr -d '\r' > "$OUT_DIR/pid_${DUMP_PID}/maps.txt"
    if [[ ! -s "$OUT_DIR/pid_${DUMP_PID}/maps.txt" ]]; then
        echo "[!] Could not read /proc/$DUMP_PID/maps (invalid PID or insufficient permissions)."
    else
        while IFS= read -r line; do
            RANGE=$(echo "$line" | awk '{print $1}')
            PERMS=$(echo "$line" | awk '{print $2}')
            # Only dump readable, non-device regions
            if [[ "$PERMS" == r* ]] && [[ "$line" != *"/dev/"* ]]; then
                START_HEX="0x${RANGE%-*}"
                END_HEX="0x${RANGE#*-}"
                SKIP=$(( START_HEX / 4096 ))
                COUNT=$(( (END_HEX - START_HEX) / 4096 ))
                if [[ "$COUNT" -gt 0 ]]; then
                    OUT_BIN="$OUT_DIR/pid_${DUMP_PID}/${RANGE}.bin"
                    adb_cmd exec-out "dd if=/proc/$DUMP_PID/mem bs=4096 skip=$SKIP count=$COUNT 2>/dev/null" > "$OUT_BIN" || true
                    # Remove empty files if region was unreadable
                    [[ -s "$OUT_BIN" ]] || rm -f "$OUT_BIN"
                fi
            fi
        done < "$OUT_DIR/pid_${DUMP_PID}/maps.txt"
        echo "[+] Process memory dump saved in $OUT_DIR/pid_${DUMP_PID}/"
    fi
fi
