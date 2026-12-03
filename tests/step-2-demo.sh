#!/usr/bin/env bash
# NOTE: This assumes that a proper AWS account is configured and `tofu apply` was run
# within the infra/ directory as well as start-nodes.sh.
#
# Step 2 of the demo (run in the MAIN terminal).
#   1. Writes the macOS node's config (your current public IP; node 1 on AWS as bootstrap).
#   2. Prints the commands to start the macOS node in a THIRD terminal, then check its
#      connections with ROUTING.
#
# Env:  DEMO_DIR  where the macOS node keeps its config, torrents and data (default /tmp/qbt-demo)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/../infra" && pwd)"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEMO_DIR="${DEMO_DIR:-/tmp/qbt-demo}"
CONFIG="$DEMO_DIR/home-mac.json"

IPS=$(cd "$INFRA_DIR" && tofu output -json public_ips | tr -d '[]"' | tr ',' ' ')
if [ -z "$IPS" ]; then
  echo "No public_ips in the OpenTofu state. Run 'tofu apply' and ./start-nodes.sh first." >&2
  exit 1
fi
BOOTSTRAP=${IPS%% *}
HOME_IP=$(curl -s https://checkip.amazonaws.com)

# --- 1. macOS node config ----------------------------------------------------
mkdir -p "$DEMO_DIR/torrents" "$DEMO_DIR/data"
cat > "$CONFIG" <<JSON
{"advertise_ip": "$HOME_IP", "bind_ip": "0.0.0.0", "port": 6881, "peer_port": 9000,
 "torrents_dir": "$DEMO_DIR/torrents", "data_dir": "$DEMO_DIR/data", "bootstrap": ["$BOOTSTRAP", 6881]}
JSON
echo "Wrote $CONFIG  (home IP $HOME_IP, bootstrap $BOOTSTRAP:6881)"

# --- 2. Start the macOS node in a third terminal -----------------------------
cat <<TEXT

=== Open a THIRD terminal and start the macOS node ===
  cd "$REPO_DIR"
  uv run python main.py "$CONFIG"

It should print "Joined DHT through $BOOTSTRAP:6881". If macOS asks whether Python
may accept incoming connections, click Allow.

=== Then, at the macOS node's prompt, run ===
  ROUTING

It should list the AWS nodes it knows, by their public IPs:
$(for ip in $IPS; do echo "  $ip:6881"; done)

When it does, the macOS node is part of the DHT. Continue with tests/step-3-demo.sh.
TEXT