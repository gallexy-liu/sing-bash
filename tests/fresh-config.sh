#!/bin/bash
# Lightweight test: private directories, existing sing-box binary, no container/service/firewall changes.
set -e
umask 077
[ "$EUID" = 0 ] || exit 1
SOURCE=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
TEST_DIR=$(mktemp -d /tmp/sb-fresh-config.XXXXXXXX)
awk '/^check_cdn$/{exit} {print}' "$SOURCE/sing-box.sh" > "$TEST_DIR/functions.sh"
set +e
source "$TEST_DIR/functions.sh"
set -e
trap 'rm -rf -- "$TEMP_DIR" "$TEST_DIR"' EXIT
SCRIPT_DIR=$SOURCE
WORK_DIR="$TEST_DIR/work"
SUBSCRIBE_TEMPLATE="$SOURCE/templates"
SINGBOX_DAEMON_FILE="$TEST_DIR/sing-box.service"
ARGO_DAEMON_FILE="$TEST_DIR/argo.service"
FIREWALL_STATE_DIR="$WORK_DIR/firewall"
SERVICE_FIREWALL_STATE_FILE="$FIREWALL_STATE_DIR/service_ports.list"
mkdir -p "$WORK_DIR" "$TEST_DIR/bin"
PATH="$TEST_DIR/bin:$PATH"
L=C
SYSTEM=Ubuntu
# Simulate the package-manager boundary; never install packages on the production host.
install_system_packages() {
  printf '%s\n' "$@" > "$TEST_DIR/packages"
  ln -sf /etc/sing-box/jq "$TEST_DIR/bin/jq"
}
systemctl() { return 1; }
check_dependencies > "$TEST_DIR/deps.log" 2>&1
[ -x "$WORK_DIR/jq" ]
"$WORK_DIR/jq" --version >/dev/null
# Replace only environment-mutating boundaries; run the real variable/config/cert/export logic.
prepare_install_binaries() { ln -s /etc/sing-box/sing-box "$TEMP_DIR/sing-box"; }
install() {
  if [ "${*: -1}" = "$WORK_DIR/sing-box" ]; then
    ln -s /etc/sing-box/sing-box "$WORK_DIR/sing-box"
  else
    command install "$@"
  fi
}
systemctl() { return 0; }
cmd_systemctl() { return 0; }
sync_firewall_rules() { :; }
ensure_stats_data() { return 1; }
ping() { return 1; }
ping6() { return 1; }
IS_TUN=is_tun
IS_PREFER_GO=true
IS_BRUTAL=false
IS_SUB=no_sub
IS_ARGO=no_argo
NONINTERACTIVE_INSTALL=noninteractive_install
CHOOSE_PROTOCOLS=bc
# The real CI installation is still listening on 58881/58882.
# Pick an unused pair for configuration-only validation, without starting a service.
START_PORT=58891
while is_port_in_use "$START_PORT" || is_port_in_use "$((START_PORT + 1))"; do
  START_PORT=$((START_PORT + 2))
  [ "$START_PORT" -lt 59091 ] || { echo 'FAIL: no free test port pair'; exit 1; }
done
SERVER_IP=127.0.0.1
if [ "${1-}" = "--ports" ]; then
  REALITY_PORT=$START_PORT
  HY2_PORT=$((START_PORT + 4))
  TUIC_PORT=$((START_PORT + 8))
  while is_port_in_use "$HY2_PORT" || is_port_in_use "$TUIC_PORT"; do
    HY2_PORT=$((HY2_PORT + 9))
    TUIC_PORT=$((TUIC_PORT + 9))
    [ "$TUIC_PORT" -lt 59200 ] || exit 1
  done
  # Exercise an invalid number, an occupied port and an in-process duplicate.
  ss() { command ss "$@"; printf 'tcp LISTEN 0 1 127.0.0.1:59998 0.0.0.0:*\n'; }
  # Capture the displayed prompt when running with redirected input instead of a terminal.
  reading() { printf '%s\n' "$1" >&2; read -r "$2"; }
  PROMPT_NODE_PORTS=true
  START_PORT_DEFAULT=$REALITY_PORT
  unset START_PORT
  printf '65536\n59998\n\n%s\n%s\n' "$REALITY_PORT" "$HY2_PORT" > "$TEST_DIR/port-input"
else
  REALITY_PORT=$START_PORT
  HY2_PORT=$((START_PORT + 1))
  if [ -z "${1-}" ]; then
    START_PORT_DEFAULT=$START_PORT
    unset START_PORT
  fi
  : > "$TEST_DIR/port-input"
fi
check_arch
# Upstream interactive helpers intentionally use nonzero statuses; don't add global errexit to them.
set +e
(install_sing-box && export_list install) < "$TEST_DIR/port-input" > "$TEST_DIR/install.log" 2>&1
RESULT=$?
set -e
[ "$RESULT" = 0 ] || { printf 'FAIL: fresh config generation (private log suppressed)\n'; exit 1; }
if [ "${1-}" = "--ports" ]; then
  grep -Fq "端口 1/2：请输入 XTLS + reality 的监听端口（回车使用 $REALITY_PORT）" "$TEST_DIR/install.log"
  grep -Fq "端口 2/2：请输入 hysteria2 的监听端口（回车使用 $((REALITY_PORT + 1))）" "$TEST_DIR/install.log"
  grep -Fq "端口必须在 $MIN_PORT 到 $MAX_PORT 之间" "$TEST_DIR/install.log"
  grep -Fq '正在生成 sing-box 配置和本地 TLS 证书' "$TEST_DIR/install.log"
fi
/etc/sing-box/sing-box check -C "$WORK_DIR/conf" >/dev/null 2>&1
[ "$(find "$WORK_DIR/conf" -name '*_inbounds.json' | wc -l)" -eq 2 ]
! grep -Rqs '"warp-ep"' "$WORK_DIR/conf"
"$WORK_DIR/jq" -e '[.outbounds[] | select(.type=="vless" or .type=="hysteria2")] | length==2' "$WORK_DIR/subscribe/sing-box" >/dev/null
"$WORK_DIR/jq" -e --argjson reality "$REALITY_PORT" --argjson hy2 "$HY2_PORT" '
  any(.outbounds[]; .type == "vless" and .server_port == $reality) and
  any(.outbounds[]; .type == "hysteria2" and .server_port == $hy2)
' "$WORK_DIR/subscribe/sing-box" >/dev/null
[ -s "$SINGBOX_DAEMON_FILE" ]
! find "$WORK_DIR/conf" "$WORK_DIR/cert" "$WORK_DIR/subscribe" -type f -perm /077 | grep -q .
find "$WORK_DIR/conf" "$WORK_DIR/cert" -type f -exec sha256sum {} + > "$TEST_DIR/before.sha256"
if (install_sing-box) > /dev/null 2>&1; then echo 'FAIL: duplicate install accepted'; exit 1; fi
sha256sum --status -c "$TEST_DIR/before.sha256"
if [ "${1-}" = "--ports" ]; then
  nginx_sync() { :; }
  # Keep both installed nodes, add the first missing protocol (TUIC).
  # Reject a kept node's port even though its service has no active listener in this test.
  if ! (change_protocols) > "$TEST_DIR/cancel.log" 2>&1 <<< $'\na\ny'; then
    sha256sum --status -c "$TEST_DIR/before.sha256"
  else
    echo 'FAIL: protocol change did not stop after EOF at the port prompt.'
    exit 1
  fi
  set +e
  (change_protocols) > "$TEST_DIR/change.log" 2>&1 <<< "$(printf '\na\ny\n%s\n%s\n' "$REALITY_PORT" "$TUIC_PORT")"
  RESULT=$?
  set -e
  [ "$RESULT" = 0 ] || { echo 'FAIL: adding a protocol with a custom port'; exit 1; }
  grep -Fq '端口 1/1：请输入 tuic 的监听端口（回车使用 ' "$TEST_DIR/change.log"
  /etc/sing-box/sing-box check -C "$WORK_DIR/conf" >/dev/null 2>&1
  "$WORK_DIR/jq" -e --argjson reality "$REALITY_PORT" --argjson hy2 "$HY2_PORT" --argjson tuic "$TUIC_PORT" '
    any(.outbounds[]; .type == "vless" and .server_port == $reality) and
    any(.outbounds[]; .type == "hysteria2" and .server_port == $hy2) and
    any(.outbounds[]; .type == "tuic" and .server_port == $tuic)
  ' "$WORK_DIR/subscribe/sing-box" >/dev/null
  echo 'PASS: custom ports, occupied and duplicate port rejection, and preserving existing ports when adding a node.'
fi
printf 'PASS: missing-jq preparation, fresh Reality/Hysteria2 config+cert+exports, TUN without WARP, duplicate-install protection.\n'
