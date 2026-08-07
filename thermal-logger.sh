#!/usr/bin/env bash

# thermal-logger.sh - log system thermals to CSV, alert on anomalies.
#
# Written after an AIO with an out-of-box pump failure left the CPU idling
# at ~95C: the pump reported 0 rpm even with duty forced to 100% via
# 'sudo liquidctl set pump speed 100', so heat never reached the coolant
# loop. Full story and setup in README.md; internals in thermal-logger.md.
#
# Runs as a normal user. Reads everything from `sensors -j` (lm-sensors),
# so no root and no liquidctl needed for monitoring.
#
# Dependencies: lm-sensors, jq, libnotify-bin (notify-send)

set -u

LOG_DIR="${THERMAL_LOG_DIR:-$HOME/.local/share/thermal-watch}"
INTERVAL="${THERMAL_INTERVAL:-30}"              # seconds between samples
GAP_LIMIT="${THERMAL_GAP_LIMIT:-40}"            # max allowed Tctl - coolant (C)
GAP_STRIKES="${THERMAL_GAP_STRIKES:-3}"         # consecutive samples over gap limit
TCTL_LIMIT="${THERMAL_TCTL_LIMIT:-90}"          # sustained Tctl alarm level (C)
TCTL_STRIKES="${THERMAL_TCTL_STRIKES:-3}"       # consecutive samples over limit
ALERT_COOLDOWN="${THERMAL_ALERT_COOLDOWN:-300}" # seconds between repeat alerts

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/$(date +%Y-%m-%d).csv"

# CPU usage from /proc/stat (delta between samples)
prev_total=0
prev_idle=0
cpu_usage() {
    read -r _ user nice system idle iowait irq softirq steal _ </proc/stat
    local total=$((user + nice + system + idle + iowait + irq + softirq + steal))
    local didle=$((idle + iowait - prev_idle))
    local dtotal=$((total - prev_total))
    prev_total=$total
    prev_idle=$((idle + iowait))
    if ((dtotal <= 0)); then
        echo 0
        return
    fi
    echo $(((100 * (dtotal - didle)) / dtotal))
}
cpu_usage >/dev/null # prime the counters

notify() {
    notify-send -u critical "Thermal watch" "$1" 2>/dev/null || true
    echo "$(date -Is) ALERT: $1" >>"$LOG_DIR/alerts.log"
}

over_tctl_count=0
over_gap_count=0
last_alert=0

maybe_alert() {
    local msg="$1"
    local now
    now=$(date +%s)
    if ((now - last_alert >= ALERT_COOLDOWN)); then
        notify "$msg"
        last_alert=$now
    fi
}

while true; do
    ts=$(date -Is)
    j=$(sensors -j 2>/dev/null)

    # Kraken (pump/fan/coolant) - key names carry a bus suffix, so match by prefix.
    kraken=$(jq -r 'to_entries[] | select(.key | startswith("kraken")) | .value' <<<"$j")
    pump=$(jq -r '[..|objects|to_entries[]|select(.key|startswith("fan1_input"))][0].value // empty' <<<"$kraken")
    fan=$(jq -r '[..|objects|to_entries[]|select(.key|startswith("fan2_input"))][0].value // empty' <<<"$kraken")
    coolant=$(jq -r '[..|objects|to_entries[]|select(.key|startswith("temp1_input"))][0].value // empty' <<<"$kraken")

    # CPU: k10temp Tctl
    tctl=$(jq -r 'to_entries[] | select(.key | startswith("k10temp")) | .value.Tctl.temp1_input // empty' <<<"$j")

    # Motherboard temp3
    temp3=$(jq -r 'to_entries[] | select(.key | startswith("gigabyte_wmi")) | .value.temp3.temp3_input // empty' <<<"$j")

    # NVMe composite
    nvme=$(jq -r 'to_entries[] | select(.key | startswith("nvme")) | .value.Composite.temp1_input // empty' <<<"$j")

    usage=$(cpu_usage)

    # Write header once per file
    if [[ ! -s "$LOG_FILE" ]]; then
        echo "timestamp,cpu_usage,tctl,coolant,pump_rpm,fan_rpm,temp3,nvme" >"$LOG_FILE"
    fi
    echo "$ts,$usage,${tctl:-},${coolant:-},${pump:-},${fan:-},${temp3:-},${nvme:-}" >>"$LOG_FILE"

    # Alert rules
    if [[ -n "${pump:-}" ]] && (($(printf '%.0f' "$pump") == 0)); then
        maybe_alert "Pump RPM is 0 - coolant not circulating. Save work and shut down."
    fi

    # Gap rule uses consecutive strikes: Ryzen boost makes Tctl spike
    # for a second or two on tiny background tasks, which can catch a sample
    # mid-spike. A real circulation failure sustains the gap for minutes.
    if [[ -n "${tctl:-}" && -n "${coolant:-}" ]]; then
        gap=$(awk -v t="$tctl" -v c="$coolant" 'BEGIN{printf "%.0f", t-c}')
        if ((gap > GAP_LIMIT)); then
            ((over_gap_count++)) || true
            if ((over_gap_count >= GAP_STRIKES)); then
                maybe_alert "Tctl-coolant gap is ${gap}C (limit ${GAP_LIMIT}C) for ${over_gap_count} consecutive samples - heat not reaching the loop. Check pump."
            fi
        else
            over_gap_count=0
        fi
    fi

    if [[ -n "${tctl:-}" ]] && awk -v t="$tctl" -v l="$TCTL_LIMIT" 'BEGIN{exit !(t>l)}'; then
        ((over_tctl_count++)) || true
        if ((over_tctl_count >= TCTL_STRIKES)); then
            maybe_alert "Tctl over ${TCTL_LIMIT}C for ${over_tctl_count} consecutive samples."
        fi
    else
        over_tctl_count=0
    fi

    sleep "$INTERVAL"
done
