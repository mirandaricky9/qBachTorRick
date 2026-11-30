#!/usr/bin/env bash
# Start a qBachTorRick node on every EC2 instance created by OpenTofu in this folder.
#
# For each instance, in order, this:
#   1. waits for its boot setup (cloud-init) to finish,
#   2. writes ~/config.json with the instance's PUBLIC IP (node 1 has no bootstrap;
#      every other node bootstraps through node 1's public IP),
#   3. (re)starts the node in a tmux session named "qbt".
# Running it again restarts every node.
#
# Usage:  ./start-nodes.sh            (run from anywhere; it switches to its own folder)
# Env:    SSH_KEY     private key path   (default ~/.ssh/qbachtorrick)
#         DHT_PORT    UDP DHT port       (default 6881, must match infra/main.tf)
#         PEER_PORT   TCP peer port      (default 9000, must match infra/main.tf)
set -euo pipefail

cd "$(dirname "$0")"   # tofu output must run where the state file is

KEY="${SSH_KEY:-$HOME/.ssh/qbachtorrick}"
DHT_PORT="${DHT_PORT:-6881}"
PEER_PORT="${PEER_PORT:-9000}"

IPS=$(tofu output -json public_ips | tr -d '[]"' | tr ',' ' ')
if [ -z "$IPS" ]; then
  echo "No public_ips in the OpenTofu state. Run 'tofu apply' first." >&2
  exit 1
fi
FIRST=${IPS%% *}

for ip in $IPS; do
  if [ "$ip" = "$FIRST" ]; then
    BOOT=""
  else
    BOOT=", \"bootstrap\": [\"$FIRST\", $DHT_PORT]"
  fi

  echo "== $ip: waiting for setup, writing config"
  printf '{"advertise_ip": "%s", "bind_ip": "0.0.0.0", "port": %s, "peer_port": %s, "torrents_dir": "/home/ubuntu/torrents", "data_dir": "/home/ubuntu/data"%s}\n' \
      "$ip" "$DHT_PORT" "$PEER_PORT" "$BOOT" \
    | ssh -i "$KEY" -o StrictHostKeyChecking=accept-new "ubuntu@$ip" \
        'cloud-init status --wait >/dev/null; cat > ~/config.json'

  ssh -i "$KEY" "ubuntu@$ip" \
    "tmux kill-session -t qbt 2>/dev/null; tmux new-session -d -s qbt -c ~/qBachTorRick 'python3 main.py ~/config.json'"
  echo "   started node on $ip"
  sleep 1
done

echo
echo "Attach to a node:  ssh -t -i $KEY ubuntu@<ip> tmux attach -t qbt   (detach: Ctrl-b, then d)"