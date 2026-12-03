#!/usr/bin/env bash
# NOTE: This assumes the AWS CLI profile "bach-guest-admin" is configured
# (aws configure --profile bach-guest-admin).
#
# Step 4 of the demo (run in the MAIN terminal): tear everything down safely.
#   1. Tells you to quit the macOS node (third terminal) and closes the step-1 view.
#   2. Checks the AWS account and shows what OpenTofu will delete.
#   3. Runs tofu destroy (OpenTofu asks you to type yes).
#   4. Checks AWS for anything left over from this project.
#   5. Optionally removes the instances' SSH host keys and the macOS node's demo folder.
# Every step that deletes something asks first.
#
# Env:  AWS_PROFILE  AWS CLI profile (default bach-guest-admin)
#       DEMO_DIR     macOS node's folder, as in step 2 (default /tmp/qbt-demo)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/../infra" && pwd)"
DEMO_DIR="${DEMO_DIR:-/tmp/qbt-demo}"
export AWS_PROFILE="${AWS_PROFILE:-bach-guest-admin}"
REGION="us-west-1"
EXPECTED_ACCOUNT="181786506129"   # must match allowed_account_ids in infra/main.tf

ask() {  # ask "question" -> returns 0 for yes
  local reply
  read -r -p ">>> $1 [y/N] " reply
  [ "$reply" = "y" ] || [ "$reply" = "Y" ]
}

cd "$INFRA_DIR"
IPS=$(tofu output -json public_ips 2>/dev/null | tr -d '[]"' | tr ',' ' ' || true)

# --- 1. Stop the local side -----------------------------------------------------------
echo "=== 1. Stop the macOS node and the live view ==="
echo "  In the THIRD terminal (the macOS node), type:  QUIT"
read -r -p ">>> Press Enter once the macOS node has exited... " _
if tmux has-session -t qbt-demo 2>/dev/null; then
  tmux kill-session -t qbt-demo
  echo "  closed the step-1 view (tmux session qbt-demo)"
else
  echo "  step-1 view not open"
fi

# --- 2. Account check and preview --------------------------------------------------------
echo
echo "=== 2. Checking the AWS account ==="
if ! ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>&1); then
  echo "The AWS CLI can't authenticate: $ACCOUNT" >&2
  echo "Check the profile: aws configure --profile $AWS_PROFILE" >&2
  exit 1
fi
echo "  account   $ACCOUNT   (profile: $AWS_PROFILE)"
echo "  region    $REGION"
if [ "$ACCOUNT" != "$EXPECTED_ACCOUNT" ]; then
  echo "This is not account $EXPECTED_ACCOUNT, which owns the demo resources. Stopping." >&2
  exit 1
fi

RESOURCES=$(tofu state list 2>/dev/null || true)
if [ -z "$RESOURCES" ]; then
  echo "  The OpenTofu state is empty: nothing to destroy. Skipping to the leftover check."
else
  echo "  OpenTofu will delete these $(echo "$RESOURCES" | wc -l | tr -d ' ') resources:"
  echo "$RESOURCES" | sed 's/^/    /'

  # --- 3. Destroy ------------------------------------------------------------------------
  echo
  echo "=== 3. Destroy ==="
  if ask "Run 'tofu destroy' now? (OpenTofu will show the plan and ask you to type yes)"; then
    tofu destroy -var aws_region="$REGION"
  else
    echo "Nothing was deleted. The instances keep running (and billing) until you destroy them."
    exit 0
  fi
fi

# --- 4. Leftover check ------------------------------------------------------------------
echo
echo "=== 4. Checking $REGION for anything left from this project ==="
leftover=0
check() {  # check "label" <aws command...>  -> prints the result if non-empty
  local label=$1 out
  shift
  out=$("$@" 2>&1 || true)
  if [ -n "$out" ] && [ "$out" != "None" ]; then
    echo "  LEFT     $label: $out"; leftover=1
  else
    echo "  ok       no $label"
  fi
}
check "instances" aws ec2 describe-instances --region "$REGION" \
  --filters Name=tag:Project,Values=qBachTorRick Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text
check "VPCs" aws ec2 describe-vpcs --region "$REGION" \
  --filters Name=tag:Project,Values=qBachTorRick --query 'Vpcs[].VpcId' --output text
check "security groups" aws ec2 describe-security-groups --region "$REGION" \
  --filters Name=tag:Project,Values=qBachTorRick --query 'SecurityGroups[].GroupId' --output text
check "key pair" aws ec2 describe-key-pairs --region "$REGION" \
  --filters Name=key-name,Values=qbachtorrick --query 'KeyPairs[].KeyName' --output text
REMAINING=$(tofu state list 2>/dev/null || true)
if [ -n "$REMAINING" ]; then
  echo "  LEFT     in the OpenTofu state:"; echo "$REMAINING" | sed 's/^/             /'
  leftover=1
else
  echo "  ok       OpenTofu state is empty"
fi
if [ "$leftover" -eq 1 ]; then
  echo
  echo "Something is left. Run 'tofu destroy -var aws_region=$REGION' again from infra/;" >&2
  echo "if that fails, delete the items above in the AWS console ($REGION)." >&2
  exit 1
fi

# --- 5. Local cleanup (optional) ----------------------------------------------------------
echo
echo "=== 5. Local cleanup (optional) ==="
if [ -n "$IPS" ] && ask "Remove the instances' SSH host keys from ~/.ssh/known_hosts? (AWS reuses IPs)"; then
  for ip in $IPS; do ssh-keygen -R "$ip" >/dev/null 2>&1 || true; done
  echo "  removed host keys for: $IPS"
fi
if [ -d "$DEMO_DIR" ] && ask "Delete the macOS node's demo folder $DEMO_DIR (test files, torrents, config)?"; then
  rm -rf "$DEMO_DIR"
  echo "  deleted $DEMO_DIR"
fi

echo
echo "Teardown complete. Nothing from the demo is running in AWS."