#!/bin/bash
set -u

# ==============================================================================
#  CONFIGURABLE SETTINGS - EDIT YOUR PROXY HERE
# ==============================================================================
# Set PROXY_URL to match your proxy server before running this script.
#
# Supported proxy types (tun2socks v2.6.0):
#   SOCKS5 (no auth)        : socks5://192.168.1.50:1080
#   SOCKS5 (user + pass)    : socks5://myuser:mypass@192.168.1.50:1080
#   SOCKS4                  : socks4://192.168.1.50:1080
#   HTTP CONNECT proxy      : http://192.168.1.50:8080
#   HTTP CONNECT (auth)     : http://myuser:mypass@192.168.1.50:8080
#   Shadowsocks             : ss://aes-256-gcm:mypass@192.168.1.50:8388
#   Relay                   : relay://myuser:mypass@192.168.1.50:1080
#
# Tip: If your password contains special characters (@, :, /), URL-encode them
# (for example: @ -> %40, : -> %3A). You can also override this at runtime with:
#   ./socks-tun.sh --proxy socks5://192.168.1.50:1080
# ==============================================================================
PROXY_URL="socks5://YOUR_PROXY_IP:1080"

# Virtual TUN interface settings (usually no need to change)
TUN_DEV="tun0"
TUN_IP="10.0.0.1"
TUN_CIDR="10.0.0.1/24"

# tun2socks log verbosity: debug | info | warn | error | silent
# "info" logs every connection to LOG_FILE for the [l] Live Log view while
# keeping the main menu clean.
LOG_LEVEL="info"

# Policy routing IDs for SSH (port 22) bypass so incoming SSH stays reachable
FWMARK_ID=100
BYPASS_TABLE=100

STATE_FILE="/run/socks-tun.state"
PID_FILE="/run/socks-tun.pid"
LOG_FILE="/tmp/socks-tun.log"
SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || echo "$0")"

# Colors only when stdout is a terminal
if [ -t 1 ]; then
  C_RESET="\033[0m"
  C_BOLD="\033[1m"
  C_GREEN="\033[32m"
  C_YELLOW="\033[33m"
  C_RED="\033[31m"
  C_CYAN="\033[36m"
else
  C_RESET="" C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN=""
fi

ok()   { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn() { echo -e "${C_YELLOW}[!]${C_RESET} $*"; }
err()  { echo -e "${C_RED}[ERR]${C_RESET} $*"; }

print_help() {
  cat <<EOF
Usage: $(basename "$0") [--proxy <url>] [command]

Options:
  -p, --proxy <url>  Override PROXY_URL (e.g. socks5://192.168.1.50:1080)
  -h, --help         Show this guide

Commands:
  (no args)   Start tunnel in foreground with interactive keys:
                [b] Shift to background (keeps running if terminal closes)
                [l] Live traffic log (press [q], [Esc], or [Enter] to go back)
                [s] Check live status & external IP
                [q] or Ctrl+C  Stop tunnel & restore direct network
              (If already running in background, opens control menu.)
  start       Start tunnel directly in background
  stop        Disable tunnel & restore direct network (aliases: disable, off)
  status      Show current tunnel state, proxy reachability, and external IP
  logs        Stream live tun2socks traffic log (press [q] or Ctrl+C to exit)
EOF
}

ORIG_ARGS=("$@")
CMD=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help|help)
      print_help
      exit 0
      ;;
    -p|--proxy)
      if [ -z "${2:-}" ]; then
        err "Missing URL after $1"
        exit 1
      fi
      PROXY_URL="$2"
      shift 2
      ;;
    *)
      if [ -z "$CMD" ]; then
        CMD="$1"
      else
        err "Unexpected argument: $1"
        print_help
        exit 1
      fi
      shift
      ;;
  esac
done
CMD="${CMD:-fg}"

# Parse proxy host & port safely (without exposing credentials; supports query params)
PROXY_HOSTPORT="${PROXY_URL#*://}"
PROXY_HOSTPORT="${PROXY_HOSTPORT##*@}"
PROXY_HOSTPORT="${PROXY_HOSTPORT%%/*}"
PROXY_HOSTPORT="${PROXY_HOSTPORT%%\?*}"
PROXY_HOST="${PROXY_HOSTPORT%%:*}"
PROXY_PORT="${PROXY_HOSTPORT##*:}"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ] || [ "$PROXY_HOST" = "YOUR_PROXY_IP" ]; then
  err "PROXY_URL is not configured yet."
  echo "  Edit PROXY_URL at the top of: $SCRIPT_PATH"
  echo "  Or pass one directly: $0 --proxy socks5://192.168.1.50:1080"
  exit 1
fi

# Re-exec with sudo if not root (preserves --proxy via ORIG_ARGS)
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  exec sudo bash "$SCRIPT_PATH" "${ORIG_ARGS[@]}"
fi

check_deps() {
  local missing=()
  for bin in tun2socks ip iptables setsid nohup timeout pgrep awk tail; do
    command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    err "Missing required tools: ${missing[*]}"
    echo "  See README.md for installation instructions."
    return 1
  fi
  if [ ! -c /dev/net/tun ]; then
    err "/dev/net/tun is missing (kernel TUN support required)."
    return 1
  fi
  return 0
}

resolve_proxy_ip() {
  if [[ "$PROXY_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    PROXY_IP="$PROXY_HOST"
  else
    PROXY_IP=$(getent ahostsv4 "$PROXY_HOST" 2>/dev/null | awk '{print $1; exit}')
  fi
  [ -n "${PROXY_IP:-}" ]
}

get_running_pid() {
  if [ -f "$PID_FILE" ]; then
    local p
    p=$(cat "$PID_FILE" 2>/dev/null || true)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      echo "$p"
      return 0
    fi
  fi
  pgrep -x tun2socks | head -n 1 || true
}

check_proxy_reachable() {
  local target="${PROXY_IP:-$PROXY_HOST}"
  timeout 3 bash -c "cat < /dev/null > /dev/tcp/$target/$PROXY_PORT" 2>/dev/null
}

detect_network() {
  DEFAULT_GATEWAY=$(ip -4 route show default | awk -v t="$TUN_DEV" '$5 != t {print $3; exit}')
  NET_DEV=$(ip -4 route show default | awk -v t="$TUN_DEV" '$5 != t {print $5; exit}')
  if [ -z "$NET_DEV" ] || [ -z "$DEFAULT_GATEWAY" ]; then
    return 1
  fi
  LAN_NETWORK=$(ip -4 route show dev "$NET_DEV" proto kernel scope link | awk '{print $1; exit}')
  LAN_SRC=$(ip -4 -o addr show dev "$NET_DEV" | awk '{split($4,a,"/"); print a[1]; exit}')
  [ -n "$LAN_NETWORK" ] && [ -n "$LAN_SRC" ]
}

stop_tunnel() {
  local quiet="${1:-0}"
  [ "$quiet" -eq 0 ] && echo "" && warn "Stopping tunnel and restoring network..."

  local saved_gw="" saved_bypass=""
  if [ -f "$STATE_FILE" ]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE" 2>/dev/null || true
    saved_gw="${SAVED_GATEWAY:-}"
    saved_bypass="${SAVED_BYPASS_ROUTE:-}"
  fi

  if [ -f "$PID_FILE" ]; then
    local pid
    pid=$(cat "$PID_FILE" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
      sleep 0.3
      kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
  fi
  if pgrep -x tun2socks >/dev/null 2>&1; then
    pkill -TERM -x tun2socks 2>/dev/null || true
    sleep 0.2
    pkill -KILL -x tun2socks 2>/dev/null || true
  fi

  while iptables -t mangle -D OUTPUT -p tcp --sport 22 -j MARK --set-mark "$FWMARK_ID" 2>/dev/null; do :; done
  while iptables -t mangle -D PREROUTING -p tcp --dport 22 -j MARK --set-mark "$FWMARK_ID" 2>/dev/null; do :; done
  while ip rule del fwmark "$FWMARK_ID" table "$BYPASS_TABLE" 2>/dev/null; do :; done
  ip route flush table "$BYPASS_TABLE" 2>/dev/null || true

  ip route del 0.0.0.0/1 via "$TUN_IP" dev "$TUN_DEV" 2>/dev/null || true
  ip route del 128.0.0.0/1 via "$TUN_IP" dev "$TUN_DEV" 2>/dev/null || true
  ip route del 0.0.0.0/1 dev "$TUN_DEV" 2>/dev/null || true
  ip route del 128.0.0.0/1 dev "$TUN_DEV" 2>/dev/null || true

  if [ -n "$saved_bypass" ] && [ -n "$saved_gw" ]; then
    ip route del "$saved_bypass" via "$saved_gw" 2>/dev/null || true
  fi

  ip link delete "$TUN_DEV" 2>/dev/null || true
  rm -f "$STATE_FILE"

  [ "$quiet" -eq 0 ] && ok "Tunnel disabled. Normal direct routing restored."
}

start_tunnel() {
  check_deps || return 1

  if ! detect_network; then
    err "Could not detect active default network interface or gateway."
    return 1
  fi

  if ! resolve_proxy_ip; then
    err "Could not resolve proxy host: $PROXY_HOST"
    return 1
  fi

  if ! check_proxy_reachable; then
    err "Proxy $PROXY_HOST:$PROXY_PORT is not reachable. Network left unchanged."
    return 1
  fi

  if ip link show "$TUN_DEV" >/dev/null 2>&1 || pgrep -x tun2socks >/dev/null 2>&1; then
    stop_tunnel 1
  fi

  # Add /32 bypass route only when proxy sits outside the direct LAN subnet
  local bypass_route=""
  if ip -4 route get "$PROXY_IP" 2>/dev/null | grep -q ' via '; then
    bypass_route="$PROXY_IP/32"
    ip route replace "$bypass_route" via "$DEFAULT_GATEWAY" dev "$NET_DEV"
  fi

  cat > "$STATE_FILE" <<EOF
SAVED_GATEWAY="$DEFAULT_GATEWAY"
SAVED_NET_DEV="$NET_DEV"
SAVED_LAN_NETWORK="$LAN_NETWORK"
SAVED_LAN_SRC="$LAN_SRC"
SAVED_BYPASS_ROUTE="$bypass_route"
EOF

  ip tuntap add dev "$TUN_DEV" mode tun
  ip addr add "$TUN_CIDR" dev "$TUN_DEV"
  ip link set dev "$TUN_DEV" up

  # Keep LAN SSH local and route remote SSH replies through the original gateway
  ip route replace "$LAN_NETWORK" dev "$NET_DEV" proto kernel scope link src "$LAN_SRC" table "$BYPASS_TABLE"
  ip route replace default via "$DEFAULT_GATEWAY" dev "$NET_DEV" table "$BYPASS_TABLE"
  ip rule show | grep -qE "fwmark (0x64|$FWMARK_ID) lookup $BYPASS_TABLE" || \
    ip rule add fwmark "$FWMARK_ID" table "$BYPASS_TABLE"
  iptables -t mangle -C OUTPUT -p tcp --sport 22 -j MARK --set-mark "$FWMARK_ID" 2>/dev/null || \
    iptables -t mangle -A OUTPUT -p tcp --sport 22 -j MARK --set-mark "$FWMARK_ID"

  # Override default route via two /1 routes
  ip route replace 0.0.0.0/1 via "$TUN_IP" dev "$TUN_DEV"
  ip route replace 128.0.0.0/1 via "$TUN_IP" dev "$TUN_DEV"

  : > "$LOG_FILE"
  setsid nohup tun2socks \
    -device "$TUN_DEV" \
    -interface "$NET_DEV" \
    -proxy "$PROXY_URL" \
    -loglevel "$LOG_LEVEL" \
    -tcp-auto-tuning \
    </dev/null >"$LOG_FILE" 2>&1 &
  local pid=$!
  echo "$pid" > "$PID_FILE"

  sleep 0.8
  if ! kill -0 "$pid" 2>/dev/null; then
    err "tun2socks failed to stay running. Recent log:"
    tail -n 10 "$LOG_FILE" 2>/dev/null || true
    stop_tunnel 1
    return 1
  fi

  TUN_PID="$pid"
  return 0
}

show_status() {
  resolve_proxy_ip || true
  local pid
  pid=$(get_running_pid)
  echo -e "${C_BOLD}--- Tunnel Status ---${C_RESET}"
  if [ -n "$pid" ] && ip link show "$TUN_DEV" >/dev/null 2>&1; then
    ok "Tunnel: ACTIVE (PID $pid, device $TUN_DEV)"
  else
    warn "Tunnel: INACTIVE"
  fi
  if check_proxy_reachable; then
    ok "Proxy : $PROXY_HOST:$PROXY_PORT reachable"
  else
    err "Proxy : $PROXY_HOST:$PROXY_PORT unreachable"
  fi
  if command -v curl >/dev/null 2>&1; then
    local ext_ip
    ext_ip=$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null || true)
    if [ -n "$ext_ip" ]; then
      ok "Internet IP: $ext_ip"
    else
      warn "Internet check timed out (check proxy upstream)"
    fi
  fi
  echo "---------------------"
}

view_live_logs() {
  local exit_label="${1:-Back to menu}"
  local prev_int_trap
  prev_int_trap=$(trap -p INT)
  local stop_tail=0
  trap 'stop_tail=1' INT

  echo ""
  echo -e "${C_CYAN}${C_BOLD}=== Live Traffic Log ($LOG_FILE | level: $LOG_LEVEL) ===${C_RESET}"
  echo -e "  ${C_BOLD}[q / Esc / Enter / Ctrl+C]${C_RESET} $exit_label   ${C_BOLD}[c]${C_RESET} Clear log"
  echo "----------------------------------------------------------------"

  touch "$LOG_FILE"
  if [ ! -t 0 ]; then
    tail -n 20 "$LOG_FILE"
    if [ -n "$prev_int_trap" ]; then eval "$prev_int_trap"; else trap - INT; fi
    return 0
  fi

  tail -n 20 -f "$LOG_FILE" &
  local tail_pid=$!

  while [ "$stop_tail" -eq 0 ] && kill -0 "$tail_pid" 2>/dev/null; do
    local k=""
    if read -rsn1 -t 0.3 k 2>/dev/null; then
      case "$k" in
        q|Q|b|B|"")
          break
          ;;
        $'\e')
          # Flush any trailing ANSI escape bytes (e.g. arrow keys) before returning
          read -rsn2 -t 0.05 _ 2>/dev/null || true
          break
          ;;
        c|C)
          : > "$LOG_FILE"
          echo -e "${C_YELLOW}--- Log cleared ---${C_RESET}"
          ;;
      esac
    fi
  done

  kill "$tail_pid" 2>/dev/null || true
  wait "$tail_pid" 2>/dev/null || true
  echo ""

  if [ -n "$prev_int_trap" ]; then
    eval "$prev_int_trap"
  else
    trap - INT
  fi
}

print_fg_banner() {
  echo ""
  echo -e "${C_CYAN}${C_BOLD}==================================================${C_RESET}"
  echo -e "${C_CYAN}${C_BOLD}  SOCKS Tunnel - ACTIVE (Foreground)${C_RESET}"
  echo -e "${C_CYAN}${C_BOLD}==================================================${C_RESET}"
  ok "Interface : $NET_DEV ($LAN_NETWORK via $DEFAULT_GATEWAY)"
  ok "Proxy     : $PROXY_HOST:$PROXY_PORT"
  ok "Tunnel    : $TUN_DEV ($TUN_IP) | PID: $TUN_PID | loglevel: $LOG_LEVEL"
  echo "--------------------------------------------------"
  echo -e "  ${C_BOLD}[b]${C_RESET} Shift to background (stays active after exit)"
  echo -e "  ${C_BOLD}[l]${C_RESET} Live traffic log (press key to return here)"
  echo -e "  ${C_BOLD}[s]${C_RESET} Check status & external IP"
  echo -e "  ${C_BOLD}[q]${C_RESET} or ${C_BOLD}[Ctrl+C]${C_RESET} Disable tunnel & restore network"
  echo -e "${C_CYAN}${C_BOLD}==================================================${C_RESET}"
}

run_foreground_loop() {
  trap 'stop_tunnel 0; exit 0' EXIT HUP INT TERM
  print_fg_banner

  while kill -0 "$TUN_PID" 2>/dev/null; do
    local key=""
    if read -rsn1 -t 1 key 2>/dev/null; then
      case "$key" in
        b|B)
          trap - EXIT HUP INT TERM
          echo ""
          ok "Tunnel shifted to background (PID $TUN_PID). Safe to close this terminal."
          echo ""
          echo "  Quick Guide (how to check, view logs, or disable later):"
          echo "    Check status : sudo $SCRIPT_PATH status"
          echo "    Live logs    : sudo $SCRIPT_PATH logs"
          echo "    Disable/Stop : sudo $SCRIPT_PATH stop"
          echo "    Or just run  : $SCRIPT_PATH"
          echo ""
          exit 0
          ;;
        s|S)
          echo ""
          show_status
          ;;
        l|L)
          view_live_logs "Back to main menu"
          print_fg_banner
          ;;
        q|Q)
          exit 0
          ;;
      esac
    fi
  done

  err "tun2socks exited unexpectedly. Recent log:"
  tail -n 10 "$LOG_FILE" 2>/dev/null || true
  exit 1
}

already_running_menu() {
  local pid="$1"
  while true; do
    pid=$(get_running_pid)
    if [ -z "$pid" ]; then
      warn "Tunnel is no longer running."
      return 0
    fi
    echo ""
    echo -e "${C_YELLOW}${C_BOLD}==================================================${C_RESET}"
    echo -e "${C_YELLOW}${C_BOLD}  SOCKS Tunnel is ALREADY running in background${C_RESET}"
    echo -e "${C_YELLOW}${C_BOLD}==================================================${C_RESET}"
    echo "  PID: $pid | Device: $TUN_DEV | Proxy: $PROXY_HOST:$PROXY_PORT"
    echo "--------------------------------------------------"
    echo -e "  ${C_BOLD}[d]${C_RESET} Disable / Stop tunnel & restore normal network"
    echo -e "  ${C_BOLD}[l]${C_RESET} Live traffic log (press key to return here)"
    echo -e "  ${C_BOLD}[s]${C_RESET} Check status & external IP"
    echo -e "  ${C_BOLD}[r]${C_RESET} Restart tunnel in foreground"
    echo -e "  ${C_BOLD}[q]${C_RESET} Exit (keep running in background)"
    echo -e "${C_YELLOW}${C_BOLD}==================================================${C_RESET}"
    read -rp "Choose [d/l/s/r/q]: " choice
    case "${choice:-q}" in
      d|D|1)
        stop_tunnel 0
        break
        ;;
      l|L|2)
        view_live_logs "Back to menu"
        ;;
      s|S|3)
        echo ""
        show_status
        read -rsn1 -p "Press any key to return to menu..." _ 2>/dev/null || true
        echo ""
        ;;
      r|R|4)
        stop_tunnel 1
        start_tunnel && run_foreground_loop
        break
        ;;
      *)
        ok "Keeping tunnel running in background (PID $pid)."
        break
        ;;
    esac
  done
}

case "$CMD" in
  stop|disable|off)
    stop_tunnel 0
    ;;
  status)
    show_status
    ;;
  logs|log)
    view_live_logs "Exit live log"
    ;;
  start|bg)
    existing=$(get_running_pid)
    if [ -n "$existing" ]; then
      ok "Tunnel is already running in background (PID $existing)."
      show_status
      exit 0
    fi
    start_tunnel || exit 1
    ok "Tunnel started in background (PID $TUN_PID)."
    echo "  To view live logs : sudo $SCRIPT_PATH logs"
    echo "  To disable later  : sudo $SCRIPT_PATH stop"
    ;;
  fg|"")
    existing=$(get_running_pid)
    if [ -n "$existing" ]; then
      already_running_menu "$existing"
      exit 0
    fi
    start_tunnel || exit 1
    run_foreground_loop
    ;;
  *)
    err "Unknown command: $CMD"
    print_help
    exit 1
    ;;
esac
