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
session=
oci_args=(--config-file "$base/oci.config" --profile KATCHA_DIAGNOSTICS --auth api_key
          --region "$region" --connection-timeout 10 --read-timeout 30)
cleanup() {
  if [[ -n "$session" ]] && ! oci "${oci_args[@]}" bastion session delete \
    --session-id "$session" --force >/dev/null; then
    echo 'Bastion session cleanup failed. Check the session in OCI. Its TTL is 30 minutes.' >&2
  fi
  rm -f -- "$temp/session_key" "$temp/session_key.pub" "$temp/ssh_config"
  rmdir -- "$temp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ssh-keygen -q -t rsa -b 3072 -N '' -f "$temp/session_key"
candidate=$(oci "${oci_args[@]}" bastion session create-port-forwarding \
  --bastion-id "$bastion" --display-name katcha-diagnostics \
  --ssh-public-key-file "$temp/session_key.pub" --target-resource-id "$instance" \
  --target-port 22 --session-ttl 1800 --query data.id --raw-output)
if [[ ! "$candidate" =~ ^ocid1\.bastionsession\.[a-zA-Z0-9.-]+$ ]]; then
  echo 'OCI did not return a valid session ID. Check the Bastion before retrying.' >&2
  exit 2
fi
session=$candidate
for ((attempt=0; attempt<20; attempt++)); do
  state=$(oci "${oci_args[@]}" bastion session get --session-id "$session" \
    --query 'data."lifecycle-state"' --raw-output)
  case "$state" in
    ACTIVE) break ;;
    CREATING|UPDATING) sleep 3 ;;
    *) echo 'Bastion session did not become active.' >&2; exit 2 ;;
  esac
done
if [[ "$state" != ACTIVE ]]; then
  echo 'Bastion session activation timed out.' >&2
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
printf '%s\n' "$event" | timeout 45s ssh -T -F "$temp/ssh_config" katcha-diagnostics-primary
