#!/bin/sh
# wg-openwrt-installer.sh — OpenWrt WireGuard installer (conf + QR + rollback support)
#
# Description:
#   Automates the setup of a WireGuard VPN server on OpenWrt.
#   Generates server and peer keys, applies UCI network and firewall config,
#   outputs peer .conf files with optional QR codes, and supports rollback.
#
# Version: 2025.7.3 (fixed uci batch redirection)
# Version: 2025.7.4 (fixes empty PublicKey bug, clean QR, stricter validation)
# Version: 2025.7.5 (robustness updates and logic fixes)
# Version: 2025.8.1 (Added Option description for wiregaurd Peers and fixed rollback default of N)
# Version: 2025.11.1 (Adds /etc/wireguard to OpenWrt backup configuration)
# Version: 2025.11.2 (Adds automatic package installation option)
# Version: 2026.1.0 (Fix UCI section names with hyphens, use luci-proto-wireguard)
# Version: 2026.4.2 (Support apk package manager for OpenWrt 24.10+)
#
# Copyright (c) 2025-2026 C.Brown CoraleSoft
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

set -e
trap 'print_error "Error on line $LINENO"; exit 1' ERR

print_info()   { printf "\033[0;32m%s\033[0m\n" "$1"; }
print_error()  { printf "\033[0;31m%s\033[0m\n" "$1"; }
print_warn()   { printf "\033[0;33m%s\033[0m\n" "$1"; }
print_prompt() { printf "\033[0;33m%s\033[0m"   "$1"; }

# OpenWrt 24.10+ uses apk instead of opkg
if command -v apk >/dev/null 2>&1; then
  PKG_MGR="apk"
elif command -v opkg >/dev/null 2>&1; then
  PKG_MGR="opkg"
else
  print_error "No package manager found (need apk or opkg). Is this OpenWrt?"
  exit 1
fi

if ! command -v uci >/dev/null 2>&1; then
  print_error "UCI not found. This script requires OpenWrt."
  exit 1
fi

# Check for required packages
MISSING_PKGS=""
OPTIONAL_PKGS=""

# Check for WireGuard tools
if ! command -v wg >/dev/null 2>&1; then
  MISSING_PKGS="$MISSING_PKGS wireguard-tools"
fi

# Check if kmod-wireguard is loaded/available
if [ "$PKG_MGR" = "apk" ]; then
  kmod_installed=$(apk list --installed 2>/dev/null | grep -c "^kmod-wireguard" || true)
  kmod_available=$(apk list 2>/dev/null | grep -c "^kmod-wireguard" || true)
else
  kmod_installed=$(opkg list-installed 2>/dev/null | grep -c "kmod-wireguard" || true)
  kmod_available=$(opkg list 2>/dev/null | grep -c "^kmod-wireguard" || true)
fi
if [ "$kmod_installed" -eq 0 ] && [ "$kmod_available" -gt 0 ]; then
  MISSING_PKGS="$MISSING_PKGS kmod-wireguard"
fi

# Check for luci-proto-wireguard (required for LuCI interface support)
if [ "$PKG_MGR" = "apk" ]; then
  luci_installed=$(apk list --installed 2>/dev/null | grep -c "^luci-proto-wireguard" || true)
  luci_available=$(apk list 2>/dev/null | grep -c "^luci-proto-wireguard" || true)
else
  luci_installed=$(opkg list-installed 2>/dev/null | grep -c "luci-proto-wireguard" || true)
  luci_available=$(opkg list 2>/dev/null | grep -c "^luci-proto-wireguard" || true)
fi
if [ "$luci_installed" -eq 0 ] && [ "$luci_available" -gt 0 ]; then
  MISSING_PKGS="$MISSING_PKGS luci-proto-wireguard"
fi

# Check for optional qrencode
if ! command -v qrencode >/dev/null 2>&1; then
  if [ "$PKG_MGR" = "apk" ]; then
    qr_available=$(apk list 2>/dev/null | grep -c "^qrencode" || true)
  else
    qr_available=$(opkg list 2>/dev/null | grep -c "^qrencode" || true)
  fi
  if [ "$qr_available" -gt 0 ]; then
    OPTIONAL_PKGS="$OPTIONAL_PKGS qrencode"
  fi
fi

# Install missing packages if needed
if [ -n "$MISSING_PKGS" ] || [ -n "$OPTIONAL_PKGS" ]; then
  print_warn ""
  print_warn "Missing packages detected:"

  if [ -n "$MISSING_PKGS" ]; then
    print_error "  Required:$MISSING_PKGS"
  fi

  if [ -n "$OPTIONAL_PKGS" ]; then
    print_warn "  Optional:$OPTIONAL_PKGS (for QR codes)"
  fi

  print_info ""
  print_prompt "Install missing packages now? [Y/n]: "
  read -r install_pkgs
  install_pkgs=${install_pkgs:-y}

  if [ "${install_pkgs##[Nn]}" = "" ]; then
    if [ -n "$MISSING_PKGS" ]; then
      print_error "Required packages not installed. Cannot continue."
      if [ "$PKG_MGR" = "apk" ]; then
        print_info "Install manually: apk update && apk add$MISSING_PKGS"
      else
        print_info "Install manually: opkg update && opkg install$MISSING_PKGS"
      fi
      exit 1
    else
      print_info "Skipping optional packages. Continuing without QR code support."
    fi
  else
    print_info ""
    print_info "Updating package lists..."
    if [ "$PKG_MGR" = "apk" ]; then
      apk update
    else
      opkg update
    fi

    if [ -n "$MISSING_PKGS" ]; then
      print_info "Installing required packages:$MISSING_PKGS"
      if [ "$PKG_MGR" = "apk" ]; then
        if ! apk add $MISSING_PKGS; then
          print_error "Package installation failed. Check your internet connection."
          exit 1
        fi
      else
        if ! opkg install $MISSING_PKGS; then
          print_error "Package installation failed. Check your internet connection."
          exit 1
        fi
      fi
    fi

    if [ -n "$OPTIONAL_PKGS" ]; then
      print_info "Installing optional packages:$OPTIONAL_PKGS"
      if [ "$PKG_MGR" = "apk" ]; then
        apk add $OPTIONAL_PKGS || print_warn "Optional package install failed, continuing without QR support"
      else
        opkg install $OPTIONAL_PKGS || print_warn "Optional package install failed, continuing without QR support"
      fi
    fi

    print_info "Package installation complete!"
  fi
  print_info ""
fi

# Detect qrencode & PNG support
HAS_QR=0
HAS_PNG=0
if command -v qrencode >/dev/null 2>&1; then
  HAS_QR=1
  # Test PNG support
  if printf "[Interface]" | qrencode -t png -o /dev/null 2>&1 | grep -qv "disabled at compile time"; then
    HAS_PNG=1
  fi
fi

ask_var() {
  name=$1; prompt=$2; what=$3; why=$4; default=$5
  print_info ""
  print_info "→ $prompt"
  print_info "     What: $what"
  print_info "     Why : $why"
  print_prompt "   Enter $prompt [$default]: "
  read -r reply
  eval "$name=\"\${reply:-$default}\""
}

print_info ""
print_info "Welcome to the WireGuard auto‑setup for OpenWrt!"
print_info ""

# Collect inputs
ask_var WG_IFACE "WireGuard interface name"  "VPN interface name in UCI"            "Used in network & firewall configs"   "wg0"
ask_var WG_PORT  "UDP listen port"             "Port WireGuard listens on"            "Must be open/forwarded"                "51820"

# Validate port is numeric and in range
if ! printf '%s' "$WG_PORT" | grep -qE '^[0-9]+$' || [ "$WG_PORT" -lt 1 ] || [ "$WG_PORT" -gt 65535 ]; then
  print_error "Invalid port: $WG_PORT (must be 1-65535)"
  exit 1
fi

ask_var WG_ADDR  "Server VPN address (CIDR)"   "IP and subnet for the server"         "Defines VPN subnet"                     "192.168.20.1/24"

# Auto‑append /24 if mask missing
case "$WG_ADDR" in
  */*) ;;
  *)
    print_info "No subnet mask provided; assuming /24."
    WG_ADDR="$WG_ADDR/24"
    ;;
esac

# Basic IPv4/CIDR validation
if ! echo "$WG_ADDR" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$'; then
  print_error "Invalid Server VPN address. Must be IPv4/CIDR, e.g. 192.168.20.1/24"
  exit 1
fi

ask_var ENDPOINT "Public endpoint (host:port)" "Your OpenWrt’s public hostname or IP" "Used by peers to connect" "your.openwrt.hostname:$WG_PORT"
ask_var LAN_ZONE "LAN zone name"              "LAN firewall zone in OpenWrt"         "Enables LAN ↔ VPN traffic"              "lan"
ask_var WAN_ZONE "WAN zone name"              "WAN firewall zone in OpenWrt"         "Allows peer connections"                "wan"

# DNS & peer count
DEFAULT_DNS="$(printf '%s\n' "$WG_ADDR" | cut -d/ -f1)"
ask_var WG_DNS    "DNS server for peers"      "DNS IP to suggest to peers"          "Avoids DNS leaks / enables local names" "$DEFAULT_DNS"
ask_var NUM_PEERS "Number of peers to add"     "How many devices will connect"       "Each gets its own config & keypair"     "0"

# Ensure endpoint has port
case "$ENDPOINT" in *:*) ;; *) ENDPOINT="$ENDPOINT:$WG_PORT";; esac

# Validate peer count numeric
if ! printf '%s' "$NUM_PEERS" | grep -qE '^[0-9]+$'; then
  print_error "Invalid number of peers: $NUM_PEERS"
  exit 1
fi

# Backup existing configs
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
NET_BAK="/etc/config/network.bak.$TIMESTAMP"
FW_BAK="/etc/config/firewall.bak.$TIMESTAMP"
print_info ""
print_info "Creating backups…"
cp /etc/config/network "$NET_BAK"
cp /etc/config/firewall "$FW_BAK"
print_info "  • network → $NET_BAK"
print_info "  • firewall → $FW_BAK"

# Server keypair
KEYDIR="/etc/wireguard"
mkdir -p "$KEYDIR"
if [ ! -f "$KEYDIR/privatekey" ]; then
  print_info "Generating server keypair…"
  umask 077
  wg genkey | tee "$KEYDIR/privatekey" | wg pubkey > "$KEYDIR/publickey"
else
  print_info "Found existing server keypair."
fi

SERVER_PRIV=$(tr -d '\r\n' <"$KEYDIR/privatekey")
SERVER_PUB=$(tr -d '\r\n' <"$KEYDIR/publickey")
[ -z "$SERVER_PUB" ] && { print_error "Server public key missing"; exit 1; }

# Add WireGuard directory to OpenWrt backup
if [ -f /etc/sysupgrade.conf ]; then
  if ! grep -q "^/etc/wireguard" /etc/sysupgrade.conf 2>/dev/null; then
    print_info "Adding /etc/wireguard to backup configuration…"
    echo "/etc/wireguard" >> /etc/sysupgrade.conf
  fi
else
  print_info "Creating backup configuration…"
  echo "/etc/wireguard" > /etc/sysupgrade.conf
fi

print_info ""
print_info "Server public key: $SERVER_PUB"

# Prepare peer directory
PEERDIR="$KEYDIR/peers"
mkdir -p "$PEERDIR"
WG_SUBNET_BASE="$(echo "$WG_ADDR" | cut -d/ -f1 | awk -F. '{print $1"."$2"."$3}')"

# Remove old peer sections
for sec in $(uci show network 2>/dev/null | awk -F'[.=]' "/=wireguard_${WG_IFACE}/{print \$2}"); do
  uci delete network.$sec
done

# Add peers
PEERS=""
count=0
while [ "$count" -lt "$NUM_PEERS" ]; do
  peer_num=$((count+1))
  retries=0
  valid=0
  while [ "$valid" -eq 0 ]; do
    if [ "$retries" -ge 3 ]; then
      print_error "Too many invalid attempts for peer #$peer_num, skipping"
      break
    fi

    print_info ""
    print_info "Peer #$peer_num details:"
    print_prompt "   Name (no spaces): "
    read -r PNAME
    PNAME=${PNAME// /_}
    if [ -z "$PNAME" ]; then
      print_error "Name required"
      retries=$((retries+1))
      continue
    fi

    DEFAULT_PIP="$WG_SUBNET_BASE.$((count+2))/32"
    print_prompt "   Allowed IP [$DEFAULT_PIP]: "
    read -r PIP
    PIP=${PIP:-$DEFAULT_PIP}

    case "$PIP" in
      */32) ;;
      *)
        print_error "Must include /32"
        retries=$((retries+1))
        continue
        ;;
    esac
    if ! echo "$PIP" | grep -q "^$WG_SUBNET_BASE\."; then
      print_error "IP $PIP not in subnet $WG_SUBNET_BASE"
      retries=$((retries+1))
      continue
    fi

    valid=1
  done

  if [ "$valid" -eq 0 ]; then
    count=$((count+1))
    continue
  fi

  umask 077
  PPRIV=$(wg genkey)
  PPUB=$(printf '%s' "$PPRIV" | wg pubkey)

  printf '%s' "$PPRIV" >"$PEERDIR/$PNAME-privatekey"
  printf '%s' "$PPUB" >"$PEERDIR/$PNAME-publickey"

  cat >"$PEERDIR/$PNAME.conf" <<EOF
[Interface]
PrivateKey = $PPRIV
Address = $PIP
DNS = $WG_DNS
[Peer]
PublicKey = $SERVER_PUB
Endpoint = $ENDPOINT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

  print_info " Config generated: $PEERDIR/$PNAME.conf"
  if [ "$HAS_QR" -eq 1 ]; then
    qrencode -t ansiutf8 <"$PEERDIR/$PNAME.conf"
    if [ "$HAS_PNG" -eq 1 ]; then
      qrencode -t png -o "$PEERDIR/$PNAME.png" <"$PEERDIR/$PNAME.conf"
      print_info "  → PNG saved: $PEERDIR/$PNAME.png"
    fi
  fi

  PEERS="$PEERS
$PNAME:$PPUB:$PIP"
  count=$((count+1))
done

# Clean existing addresses entry
uci delete network.$WG_IFACE.addresses 2>/dev/null || true

print_info ""
print_info "Applying network config…"
uci batch <<EOF
set network.$WG_IFACE=interface
set network.$WG_IFACE.proto='wireguard'
set network.$WG_IFACE.private_key='$SERVER_PRIV'
set network.$WG_IFACE.listen_port='$WG_PORT'
add_list network.$WG_IFACE.addresses='$WG_ADDR'
EOF

printf '%s\n' "$PEERS" | while IFS=":" read -r NAME PUB IP; do
  [ -z "$NAME" ] && continue
  # Sanitize section name (UCI only allows alphanumeric and underscore)
  SNAME=$(echo "$NAME" | sed 's/[^a-zA-Z0-9_]/_/g')
  section="wireguard_${WG_IFACE}_${SNAME}"
  uci set network.$section=wireguard_${WG_IFACE}
  uci set network.$section.description="$NAME"
  uci set network.$section.public_key=$PUB
  uci set network.$section.persistent_keepalive=25
  uci delete network.$section.allowed_ips 2>/dev/null || true
  uci add_list network.$section.allowed_ips=$IP
done
uci commit network

print_prompt "Restart network now? [y/N]: "
read -r confirm
[ "${confirm##[Yy]}" != "" ] || /etc/init.d/network restart

print_info ""
print_info "Applying firewall rules…"
if ! uci show firewall | grep -q "firewall.@zone.*name='$WG_IFACE'"; then
  uci add firewall zone
  uci set firewall.@zone[-1].name="$WG_IFACE"
  uci set firewall.@zone[-1].input='ACCEPT'
  uci set firewall.@zone[-1].output='ACCEPT'
  uci set firewall.@zone[-1].forward='DROP'
  uci add_list firewall.@zone[-1].network="$WG_IFACE"
fi

# Skip forwarding/rules that already exist
fwd_wg_to_lan=0
fwd_lan_to_wg=0
for fwd in $(uci show firewall 2>/dev/null | grep "=forwarding$" | cut -d. -f2 | cut -d= -f1); do
  fwd_src=$(uci get firewall.$fwd.src 2>/dev/null)
  fwd_dest=$(uci get firewall.$fwd.dest 2>/dev/null)
  [ "$fwd_src" = "$WG_IFACE" ] && [ "$fwd_dest" = "$LAN_ZONE" ] && fwd_wg_to_lan=1
  [ "$fwd_src" = "$LAN_ZONE" ] && [ "$fwd_dest" = "$WG_IFACE" ] && fwd_lan_to_wg=1
done
if [ "$fwd_wg_to_lan" -eq 0 ]; then
  uci add firewall forwarding
  uci set firewall.@forwarding[-1].src="$WG_IFACE"
  uci set firewall.@forwarding[-1].dest="$LAN_ZONE"
fi
if [ "$fwd_lan_to_wg" -eq 0 ]; then
  uci add firewall forwarding
  uci set firewall.@forwarding[-1].src="$LAN_ZONE"
  uci set firewall.@forwarding[-1].dest="$WG_IFACE"
fi
if ! uci show firewall | grep -q "name='Allow-WG-$WG_IFACE'"; then
  uci add firewall rule
  uci set firewall.@rule[-1].name="Allow-WG-$WG_IFACE"
  uci set firewall.@rule[-1].src="$WAN_ZONE"
  uci set firewall.@rule[-1].proto='udp'
  uci set firewall.@rule[-1].dest_port="$WG_PORT"
  uci set firewall.@rule[-1].target='ACCEPT'
fi
uci commit firewall
/etc/init.d/firewall restart

print_info ""
print_info "WireGuard '$WG_IFACE' setup complete."
print_info "→ Peer configs in: $PEERDIR/"

# Summary
print_info ""
print_info "Summary:"
print_info "  Server:   $WG_ADDR"
print_info "  Endpoint: $ENDPOINT"
print_info "  Port:     $WG_PORT"
print_info "  Peers:    $NUM_PEERS"

print_info ""
print_prompt "Rollback to backups? [y/N]: "
read -r rollback
rollback=${rollback:-n}
if [ "${rollback##[Yy]}" = "" ]; then
  print_info "Rolling back…"
  cp "$NET_BAK" /etc/config/network
  cp "$FW_BAK" /etc/config/firewall
  /etc/init.d/network restart
  /etc/init.d/firewall restart
  print_info "Rollback complete."
fi
