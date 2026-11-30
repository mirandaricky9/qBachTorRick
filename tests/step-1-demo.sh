#!/usr/bin/env bash
# NOTE: This assumes that a proper AWS account is configured and `tofu apply` was run
# within the infra/ directory as well as start-nodes.sh.
#
# Step 1 of the demo (run in a SECOND terminal).
# Opens one local tmux window split into a pane per AWS node, each showing that node's
# live prompt (its remote "qbt" tmux session, attached read-only). Commands are sent to
# the nodes from the main terminal; you watch the results appear here.
#
# Controls:  Ctrl-b, then d   detach from this view (the AWS nodes keep running)
#            Re-run this script to open the view again.
#
# Env:  SSH_KEY  private key path (default ~/.ssh/qbachtorrick)
set -euo pipefail

cd "$(dirname "$0")/../infra"   # tofu output must run where the state file is (infra/)

KEY="${SSH_KEY:-$HOME/.ssh/qbachtorrick}"
SESSION="qbt-demo"

if ! command -v tmux >/dev/null 2>&1; then
  echo "tmux is not installed on this machine. Install it with: brew install tmux" >&2
  exit 1
fi

IPS=$(tofu output -json public_ips | tr -d '[]"' | tr ',' ' ')
if [ -z "$IPS" ]; then
  echo "No public_ips in the OpenTofu state. Run 'tofu apply' and ./start-nodes.sh first." >&2
  exit 1
fi

# One pane per node. Each pane SSHes in and attaches read-only (-r) to the node's tmux
# session, so typing here can't disturb the nodes. TERM is set explicitly because the
# instance may not know the terminal type of the local tmux. If the connection drops,
# the pane stays open with a message instead of vanishing.
pane_command() {
  local n=$1 ip=$2
  printf "ssh -t -i '%s' -o StrictHostKeyChecking=accept-new ubuntu@%s 'TERM=xterm-256color tmux attach -r -t qbt'; echo; echo 'Node %s (%s) disconnected. Press Enter to close this pane.'; read" \
    "$KEY" "$ip" "$n" "$ip"
}

tmux kill-session -t "$SESSION" 2>/dev/null || true

n=0
for ip in $IPS; do
  n=$((n + 1))
  if [ "$n" -eq 1 ]; then
    tmux new-session -d -s "$SESSION" -n nodes "$(pane_command "$n" "$ip")"
  else
    tmux split-window -t "$SESSION:nodes" "$(pane_command "$n" "$ip")"
    tmux select-layout -t "$SESSION:nodes" tiled >/dev/null
  fi
  tmux select-pane -t "$SESSION:nodes" -T "node $n  $ip"
done

# Label each pane with its node number and IP.
tmux set-option -t "$SESSION" pane-border-status top >/dev/null
tmux set-option -t "$SESSION" pane-border-format " #{pane_title} " >/dev/null
tmux select-layout -t "$SESSION:nodes" tiled >/dev/null

echo "Showing $n node(s). Detach with Ctrl-b, then d."
exec tmux attach -t "$SESSION"