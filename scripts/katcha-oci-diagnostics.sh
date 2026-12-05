#!/usr/bin/env bash
# Fetch one sanitized event report through the existing production Bastion.
set -euo pipefail
umask 077

if [[ $# -ne 1 || ! "$1" =~ ^[1-9][0-9]{0,18}$ ]]; then
  echo 'Usage: bash scripts/katcha-oci-diagnostics.sh EVENT_ID' >&2
  exit 2
fi
event=$1
base="$HOME/.config/katcha/diagnostics"
region=${KATCHA_DIAGNOSTICS_OCI_REGION:?Set the OCI region}
bastion=${KATCHA_DIAGNOSTICS_BASTION_ID:?Set the approved Bastion OCID}
instance=${KATCHA_DIAGNOSTICS_INSTANCE_ID:?Set the approved primary instance OCID}
target=${KATCHA_DIAGNOSTICS_TARGET_IP:?Set the approved primary private IPv4}
if [[ ! "$region" =~ ^[a-z0-9-]+$ || ! "$bastion" =~ ^ocid1\.bastion\.[a-zA-Z0-9.-]+$
      || ! "$instance" =~ ^ocid1\.instance\.[a-zA-Z0-9.-]+$ ]]; then
  echo 'Invalid OCI region or resource OCID.' >&2
  exit 2
fi
if ! python3 -c 'import ipaddress, sys; ipaddress.IPv4Address(sys.argv[1])' "$target"; then
  echo 'Invalid primary IPv4.' >&2
  exit 2
fi
for file in oci.config target_key known_hosts; do
  if [[ ! -f "$base/$file" || ! -r "$base/$file" || -L "$base/$file" || ! -O "$base/$file" ]]; then
    echo "Diagnostics credential or host pin is missing: $file" >&2
    exit 2
  fi
  if (( 8#$(stat -c %a "$base/$file") & 077 )); then
    echo "Diagnostics file must be owner-only: $file" >&2
    exit 2
  fi
done
command -v oci >/dev/null
command -v timeout >/dev/null

temp=$(mktemp -d /tmp/katcha-diagnostics.XXXXXXXX)
oci_args=(--config-file "$base/oci.config" --profile KATCHA_DIAGNOSTICS --auth api_key
          --region "$region" --connection-timeout 10 --read-timeout 30)
cleanup() {
  rm -f -- "$temp/session_key" "$temp/session_key.pub" "$temp/ssh_config" "$temp/ssh-error"
  rmdir -- "$temp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ssh-keygen -q -t rsa -b 3072 -N '' -f "$temp/session_key"
primary_ip=$(oci "${oci_args[@]}" compute instance list-vnics --instance-id "$instance" \
  --query 'data[?"is-primary"==`true`]."private-ip" | [0]' --raw-output)
if [[ "$primary_ip" != "$target" ]]; then
  echo 'The approved IPv4 does not match the primary VNIC. No session was created.' >&2
  exit 2
fi
session=$(oci "${oci_args[@]}" bastion session create-port-forwarding \
  --bastion-id "$bastion" --display-name katcha-diagnostics \
  --ssh-public-key-file "$temp/session_key.pub" --target-private-ip "$target" \
  --target-port 22 --session-ttl 1800 --query data.id --raw-output)
if [[ ! "$session" =~ ^ocid1\.bastionsession\.[a-zA-Z0-9.-]+$ ]]; then
  echo 'OCI did not return a valid session ID. Check the Bastion before retrying.' >&2
  exit 2
fi

cat > "$temp/ssh_config" <<EOF
Host katcha-diagnostics-bastion
  HostName host.bastion.$region.oci.oraclecloud.com
  User $session
  IdentityFile $temp/session_key
Host katcha-diagnostics-primary
  HostName $target
  HostKeyAlias katcha-diagnostics-primary
  User katcha-diagnostics
  IdentityFile ~/.config/katcha/diagnostics/target_key
  ProxyJump katcha-diagnostics-bastion
Host *
  BatchMode yes
  IdentitiesOnly yes
  IdentityAgent none
  StrictHostKeyChecking yes
  UserKnownHostsFile ~/.config/katcha/diagnostics/known_hosts
  GlobalKnownHostsFile /dev/null
  ForwardAgent no
  ConnectTimeout 12
EOF

# OCI's target-IP and port conditions are available at creation, but not at
# GetSession/DeleteSession. Wait for SSH readiness without broadening IAM.
for ((attempt=1; attempt<=6; attempt++)); do
  if printf '%s\n' "$event" | timeout 15s ssh -T -F "$temp/ssh_config" \
    katcha-diagnostics-primary 2>"$temp/ssh-error"; then
    exit 0
  else
    status=$?
  fi
  if [[ "$status" != 255 || "$attempt" == 6 ]] ||
    grep -Eq 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' \
      "$temp/ssh-error" ||
    ! grep -Eq 'Connection (closed|refused)|@host\.bastion\.[^ ]+: Permission denied \(publickey\)' \
      "$temp/ssh-error"; then
    cat -- "$temp/ssh-error" >&2
    exit "$status"
  fi
  sleep 3
done
