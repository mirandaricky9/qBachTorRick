#!/usr/bin/env bash
# NOTE: This assumes `tofu apply` was run within the infra/ directory, start-nodes.sh was
# run, and step 3 of the demo created the test files on the macOS node.
#
# Verify the demo transfer: compares the SHA-256 of every test file on the macOS node
# (the original) with each AWS node's copy, and reports MATCH, DIFFERENT or missing.
# Run it any time after step 3, as often as you like; it changes nothing.
#
# Usage:  tests/verify-sha256.sh               all demo-*.bin files
#         tests/verify-sha256.sh demo-1GB.bin  only the files named
# Env:    SSH_KEY   private key path (default ~/.ssh/qbachtorrick)
#         DEMO_DIR  macOS node's folder, as in step 2 (default /tmp/qbt-demo)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/../infra" && pwd)"
DEMO_DIR="${DEMO_DIR:-/tmp/qbt-demo}"
KEY="${SSH_KEY:-$HOME/.ssh/qbachtorrick}"
REMOTE_DATA=/home/ubuntu/data   # data_dir in infra/start-nodes.sh

IPS=$(cd "$INFRA_DIR" && tofu output -json public_ips 2>/dev/null | tr -d '[]"' | tr ',' ' ' || true)
if [ -z "$IPS" ]; then
  echo "No public_ips in the OpenTofu state. Run 'tofu apply' and ./start-nodes.sh first." >&2
  exit 1
fi

# Which files to check: the names given, or every demo file on the macOS node.
FILES=()
if [ "$#" -gt 0 ]; then
  for name in "$@"; do FILES+=("$DEMO_DIR/data/$(basename "$name")"); done
else
  for f in "$DEMO_DIR"/data/demo-*.bin; do [ -f "$f" ] && FILES+=("$f"); done
fi
if [ "${#FILES[@]}" -eq 0 ]; then
  echo "No demo files in $DEMO_DIR/data. Run tests/step-3-demo.sh first." >&2
  exit 1
fi

echo "=== SHA-256 of every copy (first 16 hex digits) ==="
mismatches=0
for f in "${FILES[@]}"; do
  name=$(basename "$f")
  if [ ! -f "$f" ]; then
    echo "-- $name: not found on the macOS node ($f); skipping"
    mismatches=$((mismatches + 1))
    continue
  fi
  original=$(shasum -a 256 "$f" | cut -c1-16)
  size=$(wc -c < "$f" | tr -d ' ')
  echo "-- $name  ($size bytes)"
  printf "   %-16s %s  original\n" "macOS" "$original"
  for ip in $IPS; do
    # One SSH call per copy: prints "<hash> <size>", or "missing".
    remote=$(ssh -n -i "$KEY" -o ConnectTimeout=10 "ubuntu@$ip" \
      "f=$REMOTE_DATA/$name; if [ -f \"\$f\" ]; then echo \"\$(sha256sum \"\$f\" | cut -c1-16) \$(stat -c %s \"\$f\")\"; else echo missing; fi" \
      2>/dev/null || echo "unreachable")
    case "$remote" in
      missing|unreachable)
        printf "   %-16s %-16s  %s\n" "$ip" "-" "$remote"; mismatches=$((mismatches + 1)) ;;
      *)
        rhash=${remote%% *}; rsize=${remote##* }
        if [ "$rhash" = "$original" ]; then
          printf "   %-16s %s  MATCH\n" "$ip" "$rhash"
        else
          note="DIFFERENT"
          [ "$rsize" != "$size" ] && note="DIFFERENT (size $rsize, expected $size)"
          printf "   %-16s %s  %s\n" "$ip" "$rhash" "$note"
          mismatches=$((mismatches + 1))
        fi ;;
    esac
  done
done

echo
if [ "$mismatches" -eq 0 ]; then
  echo "All copies match the original."
else
  echo "$mismatches copy/copies don't match. If a download is still running, check PROGRESS"
  echo "on that node and run this script again; RECHECK <prefix> re-hashes the pieces on disk."
  exit 1
fi
