#!/usr/bin/env bash
# Configure a Debian VM/LXC as a dual-stack client of the Mihomo gateway.
#
# The client keeps its IPv6 address and fallback route from the upstream router
# (RA/SLAAC). This script only adds a lower-metric default route via Mihomo's
# fixed link-local address and makes Mihomo the DNS resolver for this link.

set -Eeuo pipefail

readonly PROGRAM_NAME="mihomo-ipv6-client"
readonly TARGET_SCRIPT="/usr/local/sbin/${PROGRAM_NAME}"
readonly CONFIG_FILE="/etc/default/${PROGRAM_NAME}"
readonly UNIT_FILE="/etc/systemd/system/${PROGRAM_NAME}.service"

MIHOMO_IPV4="192.168.50.15"
MIHOMO_IPV6_GATEWAY="fe80::15"
MIHOMO_DNS="192.168.50.15"
MIHOMO_ROUTE_METRIC="10"
MIHOMO_INTERFACE=""

log() {
  printf '%s: %s\n' "$PROGRAM_NAME" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "run this command as root (for example: sudo $0 $*)"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

trim() {
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  printf '%s' "$value"
}

valid_ipv4() {
  local address=$1 part
  local -a parts
  IFS='.' read -r -a parts <<<"$address"
  [[ ${#parts[@]} -eq 4 ]] || return 1
  for part in "${parts[@]}"; do
    [[ $part =~ ^[0-9]{1,3}$ ]] || return 1
    ((10#$part <= 255)) || return 1
  done
}

load_config() {
  local line key value
  [[ -f $CONFIG_FILE ]] || return 0

  # Do not source /etc/default: this service runs as root. Parse the few
  # supported KEY=VALUE entries instead, so a malformed config is harmless.
  while IFS= read -r line || [[ -n $line ]]; do
    line=$(trim "$line")
    [[ -z $line || $line == \#* ]] && continue
    [[ $line == *=* ]] || die "invalid config line in $CONFIG_FILE: $line"
    key=$(trim "${line%%=*}")
    value=$(trim "${line#*=}")
    case $key in
      MIHOMO_IPV4|MIHOMO_IPV6_GATEWAY|MIHOMO_DNS|MIHOMO_ROUTE_METRIC|MIHOMO_INTERFACE)
        printf -v "$key" '%s' "$value"
        ;;
      *)
        die "unsupported setting in $CONFIG_FILE: $key"
        ;;
    esac
  done <"$CONFIG_FILE"

  valid_ipv4 "$MIHOMO_IPV4" || die "MIHOMO_IPV4 must be an IPv4 address"
  valid_ipv4 "$MIHOMO_DNS" || die "MIHOMO_DNS must be an IPv4 address"
  [[ $MIHOMO_IPV6_GATEWAY == *:* && $MIHOMO_IPV6_GATEWAY != *[[:space:]]* ]] || \
    die "MIHOMO_IPV6_GATEWAY must be an IPv6 address"
  [[ $MIHOMO_ROUTE_METRIC =~ ^[0-9]+$ ]] || die "MIHOMO_ROUTE_METRIC must be a number"
  if [[ -n $MIHOMO_INTERFACE ]]; then
    [[ $MIHOMO_INTERFACE =~ ^[[:alnum:]_.:-]+$ ]] || die "MIHOMO_INTERFACE contains invalid characters"
  fi
}

detect_interface() {
  local route interface
  if [[ -n $MIHOMO_INTERFACE ]]; then
    ip link show dev "$MIHOMO_INTERFACE" >/dev/null 2>&1 || \
      die "configured interface does not exist: $MIHOMO_INTERFACE"
    printf '%s' "$MIHOMO_INTERFACE"
    return
  fi

  route=$(ip -4 route get "$MIHOMO_IPV4") || die "cannot route to Mihomo IPv4 gateway $MIHOMO_IPV4"
  interface=$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}' <<<"$route")
  [[ -n $interface && $interface != lo ]] || die "could not detect a LAN interface; set MIHOMO_INTERFACE"
  printf '%s' "$interface"
}

require_resolved() {
  require_command resolvectl
  systemctl is-active --quiet systemd-resolved.service || \
    die "systemd-resolved is not active; refusing to change DNS incompletely"
}

verify_gateways() {
  local interface=$1
  ping -4 -c 1 -W 2 "$MIHOMO_IPV4" >/dev/null || \
    die "Mihomo IPv4 gateway is unreachable: $MIHOMO_IPV4"
  ping -6 -I "$interface" -c 1 -W 2 "$MIHOMO_IPV6_GATEWAY" >/dev/null || \
    die "Mihomo IPv6 link-local gateway is unreachable on $interface: $MIHOMO_IPV6_GATEWAY"
}

remove_route() {
  local interface=$1
  # The route is ours only when gateway, interface, and metric all match.
  while ip -6 route del default via "$MIHOMO_IPV6_GATEWAY" dev "$interface" \
      metric "$MIHOMO_ROUTE_METRIC" 2>/dev/null; do :; done
}

apply_configuration() {
  local interface
  require_root "$@"
  require_command ip
  require_command ping
  require_command systemctl
  load_config
  require_resolved
  interface=$(detect_interface)
  verify_gateways "$interface"

  remove_route "$interface"
  ip -6 route add default via "$MIHOMO_IPV6_GATEWAY" dev "$interface" \
    metric "$MIHOMO_ROUTE_METRIC" proto static

  # Replaces any DNS learnt through RA on this link. ~. makes this the
  # preferred resolver for every domain and prevents RDNSS DNS bypass.
  resolvectl dns "$interface" "$MIHOMO_DNS"
  resolvectl domain "$interface" '~.'
  resolvectl default-route "$interface" yes

  log "configured $interface: IPv6 default via $MIHOMO_IPV6_GATEWAY metric $MIHOMO_ROUTE_METRIC; DNS $MIHOMO_DNS"
}

revert_configuration() {
  local interface
  require_root "$@"
  require_command ip
  require_command systemctl
  load_config
  interface=$(detect_interface)
  remove_route "$interface"

  # Return the link to its RA/DHCP-derived resolver settings. This intentionally
  # removes any per-link DNS overrides previously installed by this script.
  if command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved.service; then
    resolvectl revert "$interface"
  fi
  log "reverted Mihomo IPv6 route and DNS override on $interface"
}

write_default_config() {
  [[ -e $CONFIG_FILE ]] && return
  install -d -m 0755 /etc/default
  umask 022
  {
    printf '%s\n' '# Values are parsed as KEY=VALUE; quotes and shell expansion are not supported.'
    printf '%s\n' 'MIHOMO_IPV4=192.168.50.15'
    printf '%s\n' 'MIHOMO_IPV6_GATEWAY=fe80::15'
    printf '%s\n' 'MIHOMO_DNS=192.168.50.15'
    printf '%s\n' 'MIHOMO_ROUTE_METRIC=10'
    printf '%s\n' '# Leave empty to auto-detect the interface used to reach MIHOMO_IPV4.'
    printf '%s\n' 'MIHOMO_INTERFACE='
  } >"$CONFIG_FILE"
  chown root:root "$CONFIG_FILE"
  chmod 0644 "$CONFIG_FILE"
}

write_unit() {
  umask 022
  {
    printf '%s\n' '[Unit]'
    printf '%s\n' 'Description=Prefer the Mihomo IPv6 gateway for this client'
    printf '%s\n' 'Wants=network-online.target'
    printf '%s\n' 'After=network-online.target systemd-resolved.service'
    printf '%s\n'
    printf '%s\n' '[Service]'
    printf '%s\n' 'Type=oneshot'
    printf '%s\n' 'ExecStart=/usr/local/sbin/mihomo-ipv6-client apply'
    printf '%s\n' 'ExecStop=/usr/local/sbin/mihomo-ipv6-client revert'
    printf '%s\n' 'RemainAfterExit=yes'
    printf '%s\n' 'Restart=on-failure'
    printf '%s\n' 'RestartSec=10'
    printf '%s\n'
    printf '%s\n' '[Install]'
    printf '%s\n' 'WantedBy=multi-user.target'
  } >"$UNIT_FILE"
  chown root:root "$UNIT_FILE"
  chmod 0644 "$UNIT_FILE"
}

install_client() {
  local source
  require_root "$@"
  require_command install
  require_command systemctl
  source=$(readlink -f "$0")
  [[ -f $source ]] || die "install needs a real script file; download it first instead of piping it to bash"

  install -d -m 0755 /usr/local/sbin
  if [[ $source != $TARGET_SCRIPT ]]; then
    install -m 0755 "$source" "$TARGET_SCRIPT"
  else
    chmod 0755 "$TARGET_SCRIPT"
  fi
  chown root:root "$TARGET_SCRIPT"
  write_default_config
  write_unit
  systemctl daemon-reload
  systemctl enable --now "${PROGRAM_NAME}.service"
  log "installed; edit $CONFIG_FILE only if this client differs from the documented defaults"
}

show_status() {
  local interface
  require_root "$@"
  require_command ip
  require_command systemctl
  load_config
  interface=$(detect_interface)

  printf 'Service:\n'
  systemctl --no-pager --full status "${PROGRAM_NAME}.service" || true
  printf '\nConfiguration:\n'
  printf '  interface: %s\n  IPv4 gateway: %s\n  IPv6 gateway: %s\n  DNS: %s\n  route metric: %s\n' \
    "$interface" "$MIHOMO_IPV4" "$MIHOMO_IPV6_GATEWAY" "$MIHOMO_DNS" "$MIHOMO_ROUTE_METRIC"
  printf '\nIPv6 default routes on %s:\n' "$interface"
  ip -6 route show default dev "$interface" || true
  if command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved.service; then
    printf '\nsystemd-resolved state for %s:\n' "$interface"
    resolvectl status "$interface" || true
  fi
}

remove_client() {
  require_root "$@"
  require_command systemctl
  systemctl disable --now "${PROGRAM_NAME}.service" 2>/dev/null || true
  rm -f "$UNIT_FILE" "$CONFIG_FILE" "$TARGET_SCRIPT"
  systemctl daemon-reload
  log "removed $PROGRAM_NAME; RA/SLAAC network settings are now used again"
}

usage() {
  cat <<'EOF'
Usage: mihomo-ipv6-client.sh <command>

Commands:
  install  Install the client script, defaults, and systemd service; start it.
  apply    Add the preferred IPv6 route and set DNS to Mihomo now.
  revert   Remove this script's route and DNS override now.
  status   Show service state, routes, and resolved DNS state.
  remove   Stop and disable the service, then delete installed files.
EOF
}

main() {
  local command=${1:-}
  case $command in
    install) install_client "$@" ;;
    apply) apply_configuration "$@" ;;
    revert) revert_configuration "$@" ;;
    status) show_status "$@" ;;
    remove) remove_client "$@" ;;
    -h|--help|help|'') usage ;;
    *) die "unknown command: $command (run '$0 --help')" ;;
  esac
}

main "$@"
