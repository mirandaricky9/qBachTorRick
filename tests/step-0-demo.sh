#!/usr/bin/env bash
# NOTE: This assumes the AWS CLI profile "cs249" is configured (aws configure --profile cs249)
# and that infra/terraform.tfvars exists.
#
# Step 0 of the demo (run in the MAIN terminal): set up the whole project on AWS.
#   1. Checks the tools and files the demo needs.
#   2. Shows which AWS account and region will be used, and whether the vCPU quota fits.
#   3. Checks that your current public IP matches ssh_cidr in infra/terraform.tfvars
#      (SSH is only allowed from that IP), and offers to update it.
#   4. Shows and optionally runs: tofu init, tofu plan, tofu apply.
#   5. Waits until every EC2 instance has finished initializing (SSH answers, boot setup
#      done, repo cloned).
# Every step that changes something asks first.
#
# Env:  SSH_KEY      private key path (default ~/.ssh/qbachtorrick)
#       AWS_PROFILE  AWS CLI profile (default cs249)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/../infra" && pwd)"
TFVARS="$INFRA_DIR/terraform.tfvars"
KEY="${SSH_KEY:-$HOME/.ssh/qbachtorrick}"
export AWS_PROFILE="${AWS_PROFILE:-cs249}"

ask() {  # ask "question" -> returns 0 for yes
  local reply
  read -r -p ">>> $1 [y/N] " reply
  [ "$reply" = "y" ] || [ "$reply" = "Y" ]
}
tfvar() {  # tfvar name -> value from terraform.tfvars (quotes removed), empty if not set
  grep -E "^[[:space:]]*$1[[:space:]]*=" "$TFVARS" 2>/dev/null | tail -1 \
    | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*(#.*)?$//; s/^"(.*)"$/\1/'
}

# --- 1. Tools and files -----------------------------------------------------------
echo "=== 1. Checking tools and files ==="
missing=0
for tool in tofu aws ssh tmux uv curl; do
  if command -v "$tool" >/dev/null 2>&1; then
    echo "  ok       $tool"
  else
    echo "  MISSING  $tool"; missing=1
  fi
done
if [ "$missing" -eq 1 ]; then
  echo "Install the missing tools first (macOS: brew install opentofu awscli tmux uv)." >&2
  exit 1
fi
if [ ! -f "$KEY" ] || [ ! -f "$KEY.pub" ]; then
  echo "SSH key $KEY (and $KEY.pub) not found. Create it with:" >&2
  echo "  ssh-keygen -t ed25519 -f $KEY -C qbachtorrick" >&2
  exit 1
fi
echo "  ok       SSH key $KEY"
if [ ! -f "$TFVARS" ]; then
  echo "$TFVARS not found. Create it with at least ssh_public_key_path, ssh_cidr," >&2
  echo "instance_count and aws_region." >&2
  exit 1
fi
echo "  ok       $TFVARS"

# --- 2. AWS account, region, quota ---------------------------------------------------
REGION="us-east-2"   # the demo always runs here (the account's policy blocks the other US regions)
TFVARS_REGION=$(tfvar aws_region)
if [ -n "$TFVARS_REGION" ] && [ "$TFVARS_REGION" != "$REGION" ]; then
  echo "  NOTE      terraform.tfvars says aws_region = \"$TFVARS_REGION\"; the demo overrides it with $REGION."
fi
COUNT=$(tfvar instance_count); COUNT=${COUNT:-10}
echo
echo "=== 2. AWS account ==="
if ! ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>&1); then
  echo "The AWS CLI can't authenticate: $ACCOUNT" >&2
  echo "Set the profile first, e.g.  export AWS_PROFILE=<name>" >&2
  exit 1
fi
echo "  account   $ACCOUNT   (profile: ${AWS_PROFILE:-default})"
echo "  region    $REGION"
echo "  instances $COUNT x t3.micro = $((COUNT * 2)) vCPUs"
QUOTA=$(aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A \
          --region "$REGION" --query 'Quota.Value' --output text 2>/dev/null || true)
if [ -n "$QUOTA" ] && [ "$QUOTA" != "None" ]; then
  if [ "${QUOTA%.*}" -lt $((COUNT * 2)) ]; then
    echo "  WARNING   vCPU quota in $REGION is $QUOTA; $COUNT instances need $((COUNT * 2))."
    echo "            Lower instance_count in terraform.tfvars, or request a quota increase."
  else
    echo "  ok        vCPU quota $QUOTA"
  fi
else
  echo "  (couldn't read the vCPU quota; continuing)"
fi

# --- 3. Your public IP vs ssh_cidr ------------------------------------------------------
echo
echo "=== 3. Checking your public IP against ssh_cidr ==="
CURRENT_IP=$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')
CONFIGURED=$(tfvar ssh_cidr)
echo "  current public IP    $CURRENT_IP"
echo "  ssh_cidr in tfvars   ${CONFIGURED:-(not set)}"
if [ "$CONFIGURED" = "$CURRENT_IP/32" ]; then
  echo "  ok       they match"
else
  echo "  MISMATCH SSH to the instances will time out from this IP."
  if ask "Set ssh_cidr = \"$CURRENT_IP/32\" in terraform.tfvars?"; then
    tmp=$(mktemp)
    if grep -qE '^[[:space:]]*ssh_cidr[[:space:]]*=' "$TFVARS"; then
      awk -v cidr="$CURRENT_IP/32" '
        /^[[:space:]]*ssh_cidr[[:space:]]*=/ { print "ssh_cidr            = \"" cidr "\""; next }
        { print }' "$TFVARS" > "$tmp"
    else
      cat "$TFVARS" > "$tmp"
      echo "ssh_cidr            = \"$CURRENT_IP/32\"" >> "$tmp"
    fi
    cat "$tmp" > "$TFVARS"; rm -f "$tmp"
    echo "  updated  ssh_cidr = \"$CURRENT_IP/32\""
    echo "  (If the instances already exist, 'tofu apply' below updates the SSH rule.)"
  else
    echo "  left unchanged"
  fi
fi

# --- 4. OpenTofu: init, plan, apply ---------------------------------------------------
cat <<TEXT

=== 4. Create the infrastructure (run from infra/) ===
  cd "$INFRA_DIR"
  tofu init       # once per machine: downloads the AWS provider
  tofu plan  -var aws_region=$REGION   # preview; expect $COUNT aws_instance.dht[...]
  tofu apply -var aws_region=$REGION   # creates everything; type yes when asked
TEXT
cd "$INFRA_DIR"
if ask "Run 'tofu init' and 'tofu plan' now?"; then
  tofu init -input=false >/dev/null && echo "  tofu init done"
  tofu plan -var aws_region="$REGION"
fi
if ask "Run 'tofu apply' now? (OpenTofu will show the plan again and ask you to type yes)"; then
  tofu apply -var aws_region="$REGION"
fi

# --- 5. Wait for the instances to finish initializing -----------------------------------
IPS=$(tofu output -json public_ips 2>/dev/null | tr -d '[]"' | tr ',' ' ' || true)
if [ -z "$IPS" ]; then
  echo
  echo "No instances in the OpenTofu state yet. Run 'tofu apply', then run this script again."
  exit 0
fi
echo
echo "=== 5. Waiting for every instance to finish initializing ==="
not_ready=0
for ip in $IPS; do
  printf "  %-16s " "$ip"
  ready=0
  for attempt in $(seq 1 30); do
    if status=$(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "ubuntu@$ip" \
                  'cloud-init status --wait >/dev/null 2>&1; cloud-init status; test -f ~/qBachTorRick/main.py && echo repo-ok' 2>/dev/null); then
      ready=1; break
    fi
    printf "."
    sleep 10
  done
  if [ "$ready" -eq 0 ]; then
    echo " no SSH after 5 minutes (check the IP step above, and the instance in the AWS console)"
    not_ready=1
  elif echo "$status" | grep -q "status: done" && echo "$status" | grep -q "repo-ok"; then
    echo " ready (boot setup done, repo cloned)"
  else
    echo " boot setup FAILED:"; echo "$status" | sed 's/^/      /'
    echo "      Inspect with: ssh -i $KEY ubuntu@$ip sudo tail -50 /var/log/cloud-init-output.log"
    not_ready=1
  fi
done

echo
if [ "$not_ready" -eq 0 ]; then
  cat <<TEXT
All instances are ready. Next:
  infra/start-nodes.sh       # start a node on every instance
  test/step-1-demo.sh        # in a SECOND terminal: live view of the AWS nodes
  test/step-2-demo.sh        # back in this terminal: set up the macOS node
TEXT
else
  echo "Some instances aren't ready. Fix the issue above, then run this script again."
  exit 1
fi