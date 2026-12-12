#!/usr/bin/env bash
#
# system_health.sh - collect basic host health metrics, log them, warn on
# thresholds and return a monitoring-friendly exit code.
#
# Exit codes: 0 = healthy, 1 = warning, 2 = critical, 3 = usage/internal error
#
set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly VERSION="1.0.0"

# ------------------------------- defaults -------------------------------
CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
CPU_CRIT=98
MEM_CRIT=95
DISK_CRIT=95
OUTPUT_JSON=false
QUIET=false
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_KB="${HEALTH_LOG_MAX_KB:-1024}" # rotate when the log exceeds this size
KEEP_LOGS="${HEALTH_LOG_KEEP:-5}"      # number of rotated files to keep
CPU_SAMPLE_SECONDS=1
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}" # optional Slack/Discord webhook

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [options]

Collects CPU, memory, disk (all mounted filesystems), load average and the
top 5 processes by memory. Appends a timestamped entry to the log file and
prints [WARNING]/[CRITICAL] lines when thresholds are exceeded.

Options:
  --cpu N            CPU usage warning threshold in % (default: ${CPU_WARN})
  --mem N            Memory usage warning threshold in % (default: ${MEM_WARN})
  --disk N           Disk usage warning threshold in % (default: ${DISK_WARN})
  --cpu-crit N       CPU critical threshold in % (default: ${CPU_CRIT})
  --mem-crit N       Memory critical threshold in % (default: ${MEM_CRIT})
  --disk-crit N      Disk critical threshold in % (default: ${DISK_CRIT})
  --json             Print and log the report as a single JSON line
  --log-file PATH    Log file (default: ${LOG_FILE}, env HEALTH_LOG_FILE)
  --max-size KB      Rotate the log above this size (default: ${MAX_LOG_KB}, env HEALTH_LOG_MAX_KB)
  --keep N           Rotated log files to keep (default: ${KEEP_LOGS}, env HEALTH_LOG_KEEP)
  -q, --quiet        Do not print the report, only warnings
  -h, --help         Show this help and exit
  -V, --version      Show version and exit

Environment:
  HEALTH_WEBHOOK_URL Slack/Discord-compatible webhook; when set, a message is
                     posted on warning or critical status.

Exit codes:
  0 healthy   1 warning   2 critical   3 usage or internal error

Examples:
  ${SCRIPT_NAME} --disk 80 --cpu 90 --mem 85
  ${SCRIPT_NAME} --json --log-file /var/log/system_health/health_log.txt
EOF
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 3
}

is_percent() {
  [[ "$1" =~ ^[0-9]+$ ]] && (("$1" >= 0 && "$1" <= 100))
}

require_value() {
  # $1 = option name, $2 = number of remaining args
  (("$2" >= 2)) || die "option $1 requires a value"
}

parse_args() {
  while (($# > 0)); do
    case "$1" in
      --cpu) require_value "$1" "$#"; CPU_WARN="$2"; shift 2 ;;
      --mem) require_value "$1" "$#"; MEM_WARN="$2"; shift 2 ;;
      --disk) require_value "$1" "$#"; DISK_WARN="$2"; shift 2 ;;
      --cpu-crit) require_value "$1" "$#"; CPU_CRIT="$2"; shift 2 ;;
      --mem-crit) require_value "$1" "$#"; MEM_CRIT="$2"; shift 2 ;;
      --disk-crit) require_value "$1" "$#"; DISK_CRIT="$2"; shift 2 ;;
      --json) OUTPUT_JSON=true; shift ;;
      --log-file) require_value "$1" "$#"; LOG_FILE="$2"; shift 2 ;;
      --max-size) require_value "$1" "$#"; MAX_LOG_KB="$2"; shift 2 ;;
      --keep) require_value "$1" "$#"; KEEP_LOGS="$2"; shift 2 ;;
      -q | --quiet) QUIET=true; shift ;;
      -h | --help) usage; exit 0 ;;
      -V | --version) printf '%s %s\n' "${SCRIPT_NAME}" "${VERSION}"; exit 0 ;;
      *) usage >&2; die "unknown option: $1" ;;
    esac
  done

  local name value
  for name in CPU_WARN MEM_WARN DISK_WARN CPU_CRIT MEM_CRIT DISK_CRIT; do
    value="${!name}"
    is_percent "${value}" || die "${name} must be an integer between 0 and 100 (got '${value}')"
  done
  [[ "${MAX_LOG_KB}" =~ ^[1-9][0-9]*$ ]] || die "--max-size must be a positive integer"
  [[ "${KEEP_LOGS}" =~ ^[1-9][0-9]*$ ]] || die "--keep must be a positive integer"
  ((CPU_CRIT >= CPU_WARN && MEM_CRIT >= MEM_WARN && DISK_CRIT >= DISK_WARN)) ||
    die "critical thresholds must be greater than or equal to warning thresholds"
}

require_commands() {
  local cmd
  for cmd in awk df ps date; do
    command -v "${cmd}" >/dev/null 2>&1 || die "required command not found: ${cmd}"
  done
  [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] || die "/proc is not readable (Linux only)"
}

# --------------------------------- collectors ---------------------------------

# Prints CPU usage % (one decimal) measured over CPU_SAMPLE_SECONDS.
cpu_usage() {
  local _cpu user nice system idle iowait irq softirq steal _rest
  local total1 idle1 total2 idle2
  read -r _cpu user nice system idle iowait irq softirq steal _rest </proc/stat
  total1=$((user + nice + system + idle + iowait + irq + softirq + steal))
  idle1=$((idle + iowait))
  sleep "${CPU_SAMPLE_SECONDS}"
  read -r _cpu user nice system idle iowait irq softirq steal _rest </proc/stat
  total2=$((user + nice + system + idle + iowait + irq + softirq + steal))
  idle2=$((idle + iowait))
  awk -v dt="$((total2 - total1))" -v di="$((idle2 - idle1))" \
    'BEGIN { if (dt <= 0) { print "0.0" } else { printf "%.1f", (dt - di) * 100 / dt } }'
}

# Prints "used_pct total_mb used_mb" based on MemAvailable.
memory_usage() {
  awk '
    /^MemTotal:/     { total = $2 }
    /^MemAvailable:/ { avail = $2 }
    END {
      if (total == 0) { print "0.0 0 0"; exit }
      used = total - avail
      printf "%.1f %d %d\n", used * 100 / total, total / 1024, used / 1024
    }' /proc/meminfo
}

# Prints one line per real mounted filesystem: "use_pct mountpoint size_kb used_kb".
disk_usage() {
  df -P -k -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null |
    awk 'NR > 1 && $2 > 0 { sub(/%/, "", $5); print $5, $6, $2, $3 }'
}

load_average() {
  local l1 l5 l15 _rest
  read -r l1 l5 l15 _rest </proc/loadavg
  printf '%s %s %s\n' "${l1}" "${l5}" "${l15}"
}

# Prints "pid mem_pct rss_kb command" for the top 5 processes by memory.
top_processes() {
  ps -eo pid=,pmem=,rss=,comm= --sort=-rss 2>/dev/null | head -n 5 |
    awk '{ cmd = $4; for (i = 5; i <= NF; i++) cmd = cmd " " $i; print $1, $2, $3, cmd }'
}

# --------------------------------- helpers ---------------------------------

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  printf '%s' "${s}"
}

# Compare a decimal value against an integer threshold: returns 0 if value > threshold.
exceeds() {
  awk -v v="$1" -v t="$2" 'BEGIN { exit !(v + 0 > t + 0) }'
}

rotate_logs() {
  [[ -f "${LOG_FILE}" ]] || return 0
  local size_kb i
  size_kb=$(($(wc -c <"${LOG_FILE}") / 1024))
  ((size_kb >= MAX_LOG_KB)) || return 0
  rm -f -- "${LOG_FILE}.${KEEP_LOGS}"
  for ((i = KEEP_LOGS - 1; i >= 1; i--)); do
    if [[ -f "${LOG_FILE}.${i}" ]]; then
      mv -f -- "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
    fi
  done
  mv -f -- "${LOG_FILE}" "${LOG_FILE}.1"
}

send_webhook() {
  local status="$1" text="$2" payload
  [[ -n "${WEBHOOK_URL}" ]] || return 0
  command -v curl >/dev/null 2>&1 || { printf '[ERROR] curl not found, webhook skipped\n' >&2; return 0; }
  # "text" is read by Slack, "content" by Discord.
  payload=$(printf '{"text":"%s","content":"%s"}' "$(json_escape "${text}")" "$(json_escape "${text}")")
  curl -fsS -m 10 -H 'Content-Type: application/json' -d "${payload}" "${WEBHOOK_URL}" >/dev/null ||
    printf '[ERROR] failed to send %s alert to webhook\n' "${status}" >&2
}

# ----------------------------------- main -----------------------------------

main() {
  parse_args "$@"
  require_commands

  local timestamp hostname_ cpu mem_pct mem_total mem_used l1 l5 l15
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  hostname_="$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)"
  cpu="$(cpu_usage)"
  read -r mem_pct mem_total mem_used <<<"$(memory_usage)"
  read -r l1 l5 l15 <<<"$(load_average)"

  local -a disks procs warnings=()
  mapfile -t disks < <(disk_usage)
  mapfile -t procs < <(top_processes)

  local status=0 line pct mount size used pid pmem rss cmd

  check() { # $1 label, $2 value, $3 warn, $4 crit
    if exceeds "$2" "$4"; then
      warnings+=("[CRITICAL] $1 is $2% (critical threshold $4%)")
      status=2
    elif exceeds "$2" "$3"; then
      warnings+=("[WARNING] $1 is $2% (threshold $3%)")
      ((status < 1)) && status=1
    fi
    return 0
  }

  check "CPU usage" "${cpu}" "${CPU_WARN}" "${CPU_CRIT}"
  check "Memory usage" "${mem_pct}" "${MEM_WARN}" "${MEM_CRIT}"
  for line in "${disks[@]}"; do
    read -r pct mount _ _ <<<"${line}"
    check "Disk usage on ${mount}" "${pct}" "${DISK_WARN}" "${DISK_CRIT}"
  done

  local status_text
  case "${status}" in
    0) status_text="healthy" ;;
    1) status_text="warning" ;;
    *) status_text="critical" ;;
  esac

  local report
  if [[ "${OUTPUT_JSON}" == true ]]; then
    local disks_json="" procs_json="" warn_json="" sep="" w
    for line in "${disks[@]}"; do
      read -r pct mount size used <<<"${line}"
      disks_json+="${sep}{\"mount\":\"$(json_escape "${mount}")\",\"used_pct\":${pct},\"size_kb\":${size},\"used_kb\":${used}}"
      sep=","
    done
    sep=""
    for line in "${procs[@]}"; do
      read -r pid pmem rss cmd <<<"${line}"
      procs_json+="${sep}{\"pid\":${pid},\"mem_pct\":${pmem},\"rss_kb\":${rss},\"command\":\"$(json_escape "${cmd}")\"}"
      sep=","
    done
    sep=""
    for w in "${warnings[@]}"; do
      warn_json+="${sep}\"$(json_escape "${w}")\""
      sep=","
    done
    report="{\"timestamp\":\"${timestamp}\",\"host\":\"$(json_escape "${hostname_}")\",\"status\":\"${status_text}\","
    report+="\"cpu_pct\":${cpu},\"memory\":{\"used_pct\":${mem_pct},\"total_mb\":${mem_total},\"used_mb\":${mem_used}},"
    report+="\"load_avg\":{\"1m\":${l1},\"5m\":${l5},\"15m\":${l15}},\"disks\":[${disks_json}],"
    report+="\"top_processes\":[${procs_json}],\"warnings\":[${warn_json}]}"
  else
    report="===== ${timestamp} host=${hostname_} status=${status_text} ====="$'\n'
    report+="CPU usage:    ${cpu}%"$'\n'
    report+="Memory usage: ${mem_pct}% (${mem_used} MB / ${mem_total} MB)"$'\n'
    report+="Load average: ${l1} ${l5} ${l15}"$'\n'
    report+="Disk usage:"$'\n'
    for line in "${disks[@]}"; do
      read -r pct mount _ _ <<<"${line}"
      report+="$(printf '  %-30s %3s%%' "${mount}" "${pct}")"$'\n'
    done
    report+="Top 5 processes by memory (pid mem% rss_kb command):"$'\n'
    for line in "${procs[@]}"; do
      read -r pid pmem rss cmd <<<"${line}"
      report+="$(printf '  %-8s %5s%% %10s  %s' "${pid}" "${pmem}" "${rss}" "${cmd}")"$'\n'
    done
    for line in "${warnings[@]}"; do
      report+="${line}"$'\n'
    done
  fi

  # Log (rotate first so a single run never writes into an oversized file).
  local log_dir
  log_dir="$(dirname -- "${LOG_FILE}")"
  mkdir -p -- "${log_dir}" || die "cannot create log directory ${log_dir}"
  rotate_logs
  printf '%s\n' "${report}" >>"${LOG_FILE}" || die "cannot write to ${LOG_FILE}"

  if [[ "${QUIET}" != true ]]; then
    printf '%s\n' "${report}"
  elif ((${#warnings[@]} > 0)); then
    printf '%s\n' "${warnings[@]}"
  fi

  if ((status > 0)); then
    local IFS=$'\n'
    send_webhook "${status_text}" "${hostname_}: ${status_text}"$'\n'"${warnings[*]}"
  fi

  return "${status}"
}

main "$@"
