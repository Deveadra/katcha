# Unattended Operations diagnostics

Chronos can use two independent, read-only clients. The Cloudflare client reads
the application monitor's recent Temporal event summary. The OCI client opens a
short Bastion session to the primary and reads retained evidence for one event
number. The clients use separate service credentials. Human dashboard access and
production repair still use the existing operator accounts.

## Cloudflare

1. Deploy the reviewed Katcha application with
   `GET /v1/operations/diagnostics`. Register a dedicated named principal with
   `scopes: ["operations:diagnostics:read"]`. Use an expiring, file-backed
   `credentials` entry in the existing private principal configuration. Mount
   its token file read-only inside the API process and verify that its UID can
   read it. This endpoint returns only Temporal incidents and their sanitized
   events from the existing bounded snapshot.
2. Create a dedicated Cloudflare Access service token. Give
   `infra/cloudflare-edge` the Access resource ID in
   `operations_diagnostics_service_token_id`. Review the plan for an exact-path
   Service Auth application and confirm that the existing broad API rule does
   not take precedence. Provision the client ID and secret outside Terraform
   state and keep the token expiry in the team credential inventory.
   If the exact-path application already exists in the Cloudflare dashboard,
   import it into the Terraform resource before applying a plan.
3. In Chronos WSL, store the issued credentials in the owner-only `0600` file
   `~/.config/katcha/diagnostics/cloudflare.json`. It contains three string
   fields, `client_id`, `client_secret`, and `katcha_token`. Run
   `python3 scripts/katcha-cloudflare-diagnostics.py`.
4. Verify that both credentials together return only the expected fields.
   From the public edge, test that the endpoint denies requests with each
   credential missing, denies an unrelated token, and that the scoped Katcha
   token cannot read the global Operations snapshot or initiate work. Confirm
   the human dashboard still prompts for the existing login.

See [Cloudflare Access service tokens](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/).

## OCI

1. Use an OCI machine identity dedicated to this reader. Use the existing Bastion
   with session creation restricted to the approved Bastion and primary instance.
   Grant the OCI CLI Bastion session creation only when the existing Bastion,
   port-forwarding type, fixed primary IPv4 and port 22 all match, plus the
   minimum supporting instance and networking reads. OCI does not supply the
   target conditions on session read/delete in the verified tenancy. Allow
   the sessions to expire, keeping those broader permissions out of the role.
   Enforce the primary IP and TCP port 22 at the network layer. If the current
   Bastion also reaches unrelated targets and its network access cannot be
   constrained, review a separate diagnostics Bastion before granting access.
   Validate that this identity cannot create a session for another instance or
   reach another port. Do not reuse the recovery or administrative OCI API key.
2. On the verified primary, install the accepted
   `scripts/inspect-operations-temporal-evidence.py` at
   `/usr/local/libexec/katcha-operations-evidence.py` as a root-owned file in a
   root-owned directory. Create a dedicated Linux user `katcha-diagnostics`
   with no admin groups, Docker socket access, or other sudo rights. Use a
   root-owned authorized-keys file and provision only the diagnostics public key.
3. Add the following narrow sudo rule via `visudo`, using the exact installed
   paths. A caller can supply one event number on standard input.

   ```sudoers
   katcha-diagnostics ALL=(root) NOPASSWD: /usr/bin/python3 -I /usr/local/libexec/katcha-operations-evidence.py --stdin-event
   ```

   Constrain the account in an SSH server drop-in and check the effective
   settings with `sshd -t` and `sshd -T -C user=katcha-diagnostics,host=localhost,addr=127.0.0.1`
   before reloading. Keep the existing operator session open during validation.

   ```text
   Match User katcha-diagnostics
       AuthenticationMethods publickey
       AuthorizedKeysFile /etc/ssh/authorized_keys/%u
       DisableForwarding yes
       PermitTTY no
       PermitUserRC no
       ForceCommand /usr/bin/sudo -n /usr/bin/python3 -I /usr/local/libexec/katcha-operations-evidence.py --stdin-event
   Match all
   ```

4. In the same private Chronos WSL directory, save the machine OCI CLI
   configuration as `oci.config` with profile `KATCHA_DIAGNOSTICS` and the
   dedicated private SSH key as `target_key`. Set
   `KATCHA_DIAGNOSTICS_OCI_REGION`, `KATCHA_DIAGNOSTICS_BASTION_ID`,
   `KATCHA_DIAGNOSTICS_INSTANCE_ID`, and `KATCHA_DIAGNOSTICS_TARGET_IP` to the
   approved region and target. Put independently verified public host keys in
   `known_hosts`, using the actual OCI Bastion hostname and the alias
   `katcha-diagnostics-primary` for the target. Run
   `bash scripts/katcha-oci-diagnostics.sh 1049`. The client requests a
   30-minute port-forwarding session. Its ephemeral SSH key is removed on exit,
   and the session expires in OCI.
5. Confirm a recent event lookup returns the expected status, a malformed
   event is rejected, the account has no interactive shell or forwarding,
   and the session expires in OCI. Old alerts may predate capture of
   per-execution records or the retention window. In that case the inspector
   can return the event timestamp for an operator to trace in Temporal.

See [OCI Bastion IAM policies](https://docs.oracle.com/en-us/iaas/Content/Bastion/Reference/bastionpolicyreference.htm)
and [OCI port forwarding](https://docs.oracle.com/en-us/iaas/Content/Bastion/Tasks/create-session-port-forwarding.htm).

To revoke access, revoke the Cloudflare service token and its Katcha principal,
then remove the OCI machine API key and the dedicated SSH public key. Remove
any active sessions belonging to the revoked identity. Never paste private
keys, token values, or raw Temporal payloads into chat or issues.
