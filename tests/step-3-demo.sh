#!/usr/bin/env bash
# NOTE: This assumes that a proper AWS account is configured and `tofu apply` was run
# within the infra/ directory as well as start-nodes.sh.
#
# Step 3 of the demo (run in the MAIN terminal, after step 2; watch the AWS nodes in the
# step-1 view).
#   1. Creates test files of 1 MB, 10 MB, 100 MB and 1 GB in the macOS node's data folder.
#   2. Prints the CREATE_TORRENT and ANNOUNCE commands for the macOS node (third terminal).
#   3. Copies the .torrent files to every AWS node, then types ADD_TORRENT and ANNOUNCE
#      into each node's prompt.
#   4. Types DOWNLOAD into each AWS node, so the AWS nodes connect to each other and
#      share pieces among themselves.
#   5. Prints the DOWNLOAD commands for the macOS node, which connects out to the AWS
#      nodes and starts seeding to them.
#   6. Optionally checks that every copy matches the original (SHA-256).
# The script pauses before each step that changes something, so you can pace the demo.
#
# Env:  SSH_KEY   private key path (default ~/.ssh/qbachtorrick)
#       DEMO_DIR  macOS node's folder, as in step 2 (default /tmp/qbt-demo)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/../infra" && pwd)"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEMO_DIR="${DEMO_DIR:-/tmp/qbt-demo}"
KEY="${SSH_KEY:-$HOME/.ssh/qbachtorrick}"

if [ ! -f "$DEMO_DIR/home-mac.json" ]; then
  echo "No macOS node config in $DEMO_DIR. Run tests/step-2-demo.sh first." >&2
  exit 1
fi
IPS=$(cd "$INFRA_DIR" && tofu output -json public_ips | tr -d '[]"' | tr ',' ' ')
if [ -z "$IPS" ]; then
  echo "No public_ips in the OpenTofu state. Run 'tofu apply' and ./start-nodes.sh first." >&2
  exit 1
fi

pause() { echo; read -r -p ">>> $1 Press Enter to continue... " _; echo; }

# Type one or more commands into an AWS node's prompt (its remote "qbt" tmux session).
send_to_node() {
  local ip=$1 keys="" cmd
  shift
  for cmd in "$@"; do
    keys="$keys '$cmd' Enter"
  done
  ssh -i "$KEY" "ubuntu@$ip" "tmux send-keys -t qbt$keys"
}

# --- 1. Test files ---------------------------------------------------------------
# Random bytes, so every piece is different (zero-filled files would hash identically).
echo "=== 1. Creating test files in $DEMO_DIR/data ==="
for spec in "1MB 1" "10MB 10" "100MB 100" "1GB 1024"; do
  set -- $spec
  name="demo-$1.bin"
  path="$DEMO_DIR/data/$name"
  if [ -f "$path" ] && [ "$(wc -c < "$path" | tr -d ' ')" -eq $(( $2 * 1048576 )) ]; then
    echo "  $name already exists, keeping it"
  else
    echo "  creating $name ..."
    head -c $(( $2 * 1048576 )) /dev/urandom > "$path"
  fi
done

# --- 2. Create the torrents on the macOS node -------------------------------------
cat <<TEXT

=== 2. Type these into the macOS node (third terminal) ===
  CREATE_TORRENT $DEMO_DIR/data/demo-1MB.bin
  CREATE_TORRENT $DEMO_DIR/data/demo-10MB.bin
  CREATE_TORRENT $DEMO_DIR/data/demo-100MB.bin
  CREATE_TORRENT $DEMO_DIR/data/demo-1GB.bin
  LIST_TORRENTS

Expected piece counts: 1 MB = 64, 10 MB = 640, 100 MB = 800, 1 GB = 512.
TEXT
pause "Once LIST_TORRENTS shows all four torrents,"

# Read swarm ID, name and piece count from each .torrent (the file name is the swarm ID).
TORRENTS=$(cd "$REPO_DIR" && uv run python - "$DEMO_DIR/torrents" <<'PY'
import pathlib, sys
from src.torrent import metainfo
found = [metainfo.Torrent.load(p) for p in pathlib.Path(sys.argv[1]).glob("*.torrent")]
for t in sorted(found, key=lambda t: t.info.total_length):
    print(f"{t.swarm_id:064x} {t.info.name} {t.info.num_pieces}")
PY
)
if [ -z "$TORRENTS" ]; then
  echo "No .torrent files in $DEMO_DIR/torrents. Create them on the macOS node first." >&2
  exit 1
fi

echo "=== Torrents found ==="
while read -r id name pieces; do
  printf "  %-16s %s  (%s pieces)\n" "$name" "${id:0:8}" "$pieces"
done <<< "$TORRENTS"

echo
echo "=== Type these into the macOS node (third terminal), so peers can find it ==="
while read -r id name pieces; do
  echo "  ANNOUNCE ${id:0:8}"
done <<< "$TORRENTS"
pause "Once the macOS node has announced all four,"

# --- 3. Give every AWS node the torrents ------------------------------------------
echo "=== 3. Copying the .torrent files to the AWS nodes, then ADD_TORRENT + ANNOUNCE ==="
for ip in $IPS; do
  echo "  $ip"
  scp -q -i "$KEY" "$DEMO_DIR"/torrents/*.torrent "ubuntu@$ip:"
  cmds=()
  while read -r id name pieces; do
    cmds+=("ADD_TORRENT /home/ubuntu/$id.torrent" "ANNOUNCE ${id:0:8}")
  done <<< "$TORRENTS"
  send_to_node "$ip" "${cmds[@]}"
done
echo "Waiting 15 s for every announcement to land..."
sleep 15

# --- 4. AWS nodes connect to each other ---------------------------------------------
pause "Next: DOWNLOAD on every AWS node, so they connect to each other and share pieces."
echo "=== 4. Sending DOWNLOAD to every AWS node ==="
for ip in $IPS; do
  cmds=()
  while read -r id name pieces; do
    cmds+=("DOWNLOAD ${id:0:8}")
  done <<< "$TORRENTS"
  send_to_node "$ip" "${cmds[@]}"
  echo "  sent to $ip"
done
cat <<TEXT

Each AWS node also tries the macOS node's home address and gives up after about 10 s
(it can't connect in through your home NAT). That is expected.
TEXT

# --- 5. macOS node starts seeding ----------------------------------------------------
echo
echo "=== 5. Type these into the macOS node (third terminal) ==="
while read -r id name pieces; do
  echo "  DOWNLOAD ${id:0:8}"
done <<< "$TORRENTS"
cat <<TEXT

The macOS node connects out to every AWS node and starts seeding. Pieces then spread
between the AWS nodes as well. Watch PROGRESS in the step-1 view, or type
PROGRESS <prefix> into the macOS node.
TEXT

# --- 5b. Watch PROGRESS on every AWS node until each torrent reaches 100% ----------------
# Every WATCH_INTERVAL seconds, types PROGRESS for each unfinished torrent into each AWS
# node (visible in the step-1 view), reads the answers back from the node's tmux pane,
# and prints a summary here. Stops when every node has every torrent; Ctrl-C stops early.
WATCH_INTERVAL="${WATCH_INTERVAL:-10}"
pause "Once the macOS node is seeding, watch PROGRESS on every AWS node every ${WATCH_INTERVAL} s until all reach 100%."
echo "=== 5b. Watching PROGRESS on the AWS nodes (Ctrl-C to stop) ==="
finished=" "     # space-separated "ip|name" entries that reached 100%
total_jobs=0
for ip in $IPS; do
  while read -r id name pieces; do total_jobs=$((total_jobs + 1)); done <<< "$TORRENTS"
done
while true; do
  done_jobs=0
  echo "--- $(date +%H:%M:%S)"
  for ip in $IPS; do
    keys=""
    while read -r id name pieces; do
      case "$finished" in *" $ip|$name "*) continue ;; esac
      keys="$keys 'PROGRESS ${id:0:8}' Enter"
    done <<< "$TORRENTS"
    if [ -n "$keys" ]; then
      pane=$(ssh -i "$KEY" "ubuntu@$ip" \
               "tmux send-keys -t qbt$keys; sleep 1; tmux capture-pane -p -J -t qbt -S -300" 2>/dev/null || true)
    else
      pane=""
    fi
    line="  $ip"
    while read -r id name pieces; do
      label=${name#demo-}; label=${label%.bin}
      case "$finished" in
        *" $ip|$name "*) line="$line  $label: done"; done_jobs=$((done_jobs + 1)); continue ;;
      esac
      # PROGRESS prints "<name>: <have>/<total> pieces (<pct>%)"; take the newest one.
      latest=$(echo "$pane" | grep -o "[^ ]*: [0-9]*/[0-9]* pieces (" \
                 | awk -F': ' -v n="$name" '$1 == n { v = $2 } END { print v }')
      have=${latest%%/*}
      if [ -n "$latest" ] && [ "$have" = "$pieces" ]; then
        finished="$finished$ip|$name "
        done_jobs=$((done_jobs + 1))
        line="$line  $label: done"
      else
        line="$line  $label: ${have:-?}/$pieces"
      fi
    done <<< "$TORRENTS"
    echo "$line"
  done
  if [ "$done_jobs" -eq "$total_jobs" ]; then
    echo "Every AWS node has every torrent (100%)."
    break
  fi
  sleep "$WATCH_INTERVAL"
done

# --- 6. Optional: verify every copy ---------------------------------------------------
pause "Verify the copies (SHA-256)."
echo "=== 6. SHA-256 of every file ==="
for f in "$DEMO_DIR"/data/demo-*.bin; do
  name=$(basename "$f")
  echo "-- $name"
  echo "   macOS     $(shasum -a 256 "$f" | cut -c1-16)"
  for ip in $IPS; do
    echo "   $ip  $(ssh -i "$KEY" "ubuntu@$ip" "if [ -f /home/ubuntu/data/$name ]; then sha256sum /home/ubuntu/data/$name | cut -c1-16; else echo missing; fi")"
  done
done
echo
echo "Every line for the same file should show the same hash."
echo
echo "When you are done, run tests/step-4-demo.sh"