#!/usr/bin/env bash
# NOTE: This assumes that a proper AWS account is configured and `tofu apply` was run
# within the infra/ directory as well as start-nodes.sh.
#
# Step 2 of the demo (run in the MAIN terminal).
#   1. Gets your public IP and asks which ports the macOS node should use (press Enter
#      for the defaults; enter your VPN's forwarded port as the peer port if you have one).
#   2. Writes the macOS node's config (your public IP and ports; node 1 on AWS as bootstrap).
#   3. Prints the commands to start the macOS node in a THIRD terminal, then check its
#      connections with ROUTING.
#
# Env:  DEMO_DIR  where the macOS node keeps its config, torrents and data (default /tmp/qbt-demo)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/../infra" && pwd)"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEMO_DIR="${DEMO_DIR:-/tmp/qbt-demo}"
CONFIG="$DEMO_DIR/home-mac.json"
AWS_DHT_PORT=6881   # the AWS nodes' DHT port (infra/main.tf dht_port)

IPS=$(cd "$INFRA_DIR" && tofu output -json public_ips 2>/dev/null | tr -d '[]"' | tr ',' ' ' || true)
if [ -z "$IPS" ]; then
  echo "No public_ips in the OpenTofu state. Run 'tofu apply' and ./start-nodes.sh first." >&2
  exit 1
fi
BOOTSTRAP=${IPS%% *}

ask_port() {  # ask_port "label" default -> prints the chosen port
  local reply
  while true; do
    read -r -p ">>> $1 [$2]: " reply
    reply=${reply:-$2}
    case "$reply" in
      *[!0-9]*|"") echo "  Enter a number." >&2 ;;
      *) if [ "$reply" -ge 1024 ] && [ "$reply" -le 65535 ]; then echo "$reply"; return; fi
         echo "  Use a port from 1024 to 65535." >&2 ;;
    esac
  done
}

# --- 1. Public IP and ports ---------------------------------------------------
echo "=== 1. Public IP and ports ==="
HOME_IP=$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')
if [ -z "$HOME_IP" ]; then
  echo "Couldn't get your public IP. Check your connection and try again." >&2
  exit 1
fi
echo "  Your public IP: $HOME_IP"
echo "  Press Enter to keep a default. If your VPN forwards a port to this Mac,"
echo "  enter that port as the peer port."
PEER_PORT=$(ask_port "TCP peer port" 9000)
DHT_PORT=$(ask_port "UDP DHT port" 6881)
if [ "$PEER_PORT" = "$DHT_PORT" ]; then
  echo "  (Peer and DHT ports are the same number; that's fine, one is TCP and the other UDP.)"
fi

# --- 2. macOS node config ------------------------------------------------------
echo
echo "=== 2. Writing the macOS node config ==="
mkdir -p "$DEMO_DIR/torrents" "$DEMO_DIR/data"
cat > "$CONFIG" <<JSON
{"advertise_ip": "$HOME_IP", "bind_ip": "0.0.0.0", "port": $DHT_PORT, "peer_port": $PEER_PORT,
 "torrents_dir": "$DEMO_DIR/torrents", "data_dir": "$DEMO_DIR/data", "bootstrap": ["$BOOTSTRAP", $AWS_DHT_PORT]}
JSON
echo "  Wrote $CONFIG"
echo "  home IP $HOME_IP, DHT port $DHT_PORT, peer port $PEER_PORT, bootstrap $BOOTSTRAP:$AWS_DHT_PORT"

# --- 3. Start the macOS node in a third terminal --------------------------------
cat <<TEXT

=== 3. Open a THIRD terminal and start the macOS node ===
  cd "$REPO_DIR"
  uv run python main.py "$CONFIG"

It should print "Joined DHT through $BOOTSTRAP:$AWS_DHT_PORT". If macOS asks whether Python
may accept incoming connections, click Allow.

=== Then, at the macOS node's prompt, run ===
  ROUTING

It should list the AWS nodes it knows, by their public IPs:
$(for ip in $IPS; do echo "  $ip:$AWS_DHT_PORT"; done)

When it does, the macOS node is part of the DHT. Continue with tests/step-3-demo.sh.
If your public IP changes (for example, you reconnect the VPN), run this script again
and restart the macOS node.
TEXT