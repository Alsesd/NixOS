# EMR release and recovery gates

Review branch only. Do not switch a live machine on the strength of an evaluation. The first release needs both this installer and the EMR data contract v1. An existing contract-free executable cannot serve as its fallback.

## Before changing a host

- The host owner must verify console recovery, a working administrator password and a second independent access path before passwordless wheel access is removed. In a disposable VM inspect the effective sudo and Nix trust lists, prove ordinary users cannot start arbitrary root units and test every helper from its intended systemd service. Replace the repository key with a read-only deploy key separately. Boot-time coding agents are disabled. Any future agent needs its own non-wheel account, no Nix trust, no installer rights and no control-plane credentials.
- Move Telegram and heartbeat settings out of app-owned configuration into root-managed credentials with a planned rotation. Verify filesystem ownership of all ancestors, move immutable releases outside the app-writable parent and test per-service network restrictions. Track SSH host keys, Tailscale ACLs and Serve mappings, DNS, tunnel routing, Telegram chats, Drive credentials, R2 configuration, restic password and recovery contacts in a separate protected inventory. The application kit alone cannot reconstruct the host.
- The existing panel reader list grants reads only. An operator must also be listed in the root-managed /var/lib/legkyi-panel/operators file. Keep widget/export identities out. POST JSON, display the returned 409 question and only after consent repeat the same action and argument with the returned nonce within 180 seconds. A new challenge supersedes the previous one. Clearing Drive from the panel is disabled. Review Telegram folder permissions and deletion policy separately.
- Keep public status unpublished. Require an explicit allowlist, no host details or action URLs, bounded age, authenticated source and route verification before a separate review. Diagnose dev expiry against actual logs. Give failed builds bounded retries and a visible retry action. Add a durable Telegram media queue, duplicate protection and confirmation after upload before cleanup.

## Staged promotion

1. Use a pinned tag reachable from origin/main. Check the CI commit and owner sign-off independently. Run legkyi-deploy --tag TAG as the deploy user. The first run caches the exact timestamped artifact under ~/.cache/legkyi-candidates and stops without approval. Arbitrary binaries and uncommitted trees are refused.
2. Have a second operator verify provenance and the candidate SHA-256 through a trusted channel. Do not approve based only on the deploy user's displayed digest. For an approved release the root-owned file /run/legkyi-approvals/FULL_COMMIT must contain exactly the lowercase 64-digit digest. Repeat the same pinned command. The approval is consumed before switching. A restart clears outstanding approvals. Verify dev has independent test data and cannot read the live service or credentials. Prove that transient build stdin/stdout transfers preserve the binary and that the staging network sees only its own loopback.
3. Staging proves empty startup, health and contract creation. Separately rehearse upgrades with synthetic old fixtures including queued pushes and signed orders. Confirm the last local backup, acknowledged off-site upload and restore drill before allowing writes. Inspect the current and prior build digests, the contract and the actual running version afterwards. Never trust the tag alone.
4. A health failure permits reversal only to a matching contract-v1 artifact with a verified checksum. For an unmarked legacy writer or later incompatible contract, isolate ingress, retain all databases, sidecars and builds and fix forward. Avoid automatic database reversal. Practice simultaneous backup, rollout and restore lock contention and failed service activation.

Unmarked failed attempts are retained for diagnosis outside the five verified release slots. Check free space and review them individually before any separately authorized cleanup. Never remove the active release or the rehearsed fallback.

## Explicit recovery procedure

1. Obtain owner approval for the snapshot and lost-write interval. Freeze ingress, the watchdog, timers and deploy automation. Capture a separate current kit, reconcile later transactions and verify custody of the restic password. Restore first to a disposable host. Inspect manifest hashes, SQLite integrity, foreign keys and version. Use only trusted archives and a separately installed matching executable with its contract-v1 checksum. Older kits need an offline migration rehearsal. Never copy an unreviewed executable into service.
2. Use legkyi-restore with an explicit snapshot ID or verified kit. It stages a fixed file list on the same filesystem before stop. The marker /var/lib/legkyi-backup/restore-pending records the recovery directory and fences startup. Normal pre-start failures put files back. After startup is possible, preserve both versions and investigate before taking further action.
3. For a power cut or SIGKILL, keep the service stopped and copy the marker, live directory and referenced restore directory to separate storage. Verify previous-build against app/current. Before the activating marker, original files are split between live and old. After that marker, the old set is complete unless compensation already began. Inspect old, new and live together and reconcile using the saved pre-restore kit, including reports.db-wal, reports.db-shm, .env, secret.key, vapid.key, tunnel flags and tunnel/token. Do not mix generations. If writes may have resumed, replay approved later transactions into a separate verified copy first. Require a second review before clearing the fence.
4. Check integrity and foreign keys again, permissions, service journal, local health, authenticated synthetic workflows, backup receipt and alerts. Reopen traffic only after sign-off. Retain the earlier files until the owner accepts the result.

## Candidate rehearsal

Use a disposable x86_64 Linux runner with KVM, Nix flakes, Git, Node 22, Go 1.26.12, Python 3.11+, Chrome and uv. Use a full EMR clone including PR 66 history. From the Nix repository run the following with EMR checked out at the candidate pin. Keep all generated binaries local.

```bash
set -euo pipefail
emr="$(realpath ../EasyMourningReport)"
test "$(git -C "$emr" rev-parse HEAD)" = ca24d03e4db758970e08d7507a70e5bd29767c9c
work="$(mktemp -d)"
python3 tests/hardening.py
nix shell --inputs-from . nixpkgs#restic -c python3 tests/backup-local.py
nix flake check --print-build-logs --keep-going
bash tests/build-fixtures.sh "$emr" "$work/rc"
python3 tests/upgrade.py "$work/rc"
bash tests/verify-vm.sh "$work/rc"
CHROMIUM_PATH=/usr/bin/google-chrome uv run tests/offline-browser.py "$work/rc"
(cd "$emr/frontend" && npm ci --no-audit && npm run build)
(cd "$emr" && go build -o "$work/dev" ./cmd/server)
CHROMIUM_PATH=/usr/bin/google-chrome LEGKYI_E2E_BINARY="$work/dev" uv run tests/signer-browser.py
```

The test uses a **simulated promotion**. It overlays exactly four marker files from 810200e on the candidate and on 77d06c9. The latter is a backend fixture only. Neither fixture nor the VM's local synthetic tag authorizes an actual release. The VM exercises the deployed modules with a fixture build script that checks isolation and transfers known bytes. The real frontend, Go, bundle and smoke builds run outside the guest. Record the CI run, both heads and artifact hashes. Repin and repeat after any code or marker change.

## Owner go/no-go record

Record reviewer, UTC time, result and an evidence reference in a private change record. Never paste credentials, tokens, subscriber URLs, customer data or a recovery kit into a PR.

| Owner | Inputs and checks | Stop if |
|---|---|---|
| Host owner | On an approved **disposable replica** run `nix build --no-link .#nixosConfigurations.vps-emr.config.system.build.toplevel`. Test independent console and second login. Run `sudo -v`, `sudo -l`, `nix config show trusted-users` and `systemctl --failed`. Verify password recovery, login paths and allowed commands after reboot. | Any restoration of access depends on the account being changed, or a builder has root or Nix trust. |
| Recovery owner | Supply the independent recovery contact, encrypted repository access and password custody, a verified snapshot ID, restore time objective and accepted maximum loss interval. With authorization use `sudo legkyi-backup-snapshots` and restore the selected kit to an isolated matching host first. Verify data, settings, backup age and service health. | No current verified snapshot, failed drill, unexplained new writes, missing keys or unresolved restore marker. |
| Operations | Supply a consenting test chat and isolated alert credentials. Verify retry after network loss, recovery notification and stale status. Verify a reader gets 403 and an operator needs a fresh confirmation. Keep public status disabled. | Wrong recipient, silent alert loss, stale green state or unintended write access. |
| Product and data owners | Complete the paired EMR `docs/audit-roadmap.md` record, including real iOS/Android, approved staff policy, price history evidence, rollback writer and four-file parity sign-off. | Unapproved differences, ambiguous amounts silently reclassified or missing consent. |
| Release engineer | Record approved main tag, commit, independently verified digest, fallback build ID and digest. Require green runs on actual merge and promotion commits. Rehearse the **same** fallback on a copy after writes. | Digest or commit mismatch, absent compatible fallback without a signed forward-only recovery plan, or failed rehearsal. |

After separate change approval, apply the reviewed host configuration first during a write freeze with console access. Follow Staged promotion above. Before reopening, run `systemctl is-active legkyi`, `curl -fsS http://127.0.0.1:8000/healthz`, `sudo readlink /var/lib/legkyi/app/current`, `sudo cat /var/lib/legkyi/app/current/BUILD` and `sudo sh -c 'cd /var/lib/legkyi/app/current && sha256sum -c contract-v1'`. Match the reviewed commit and digest. Require a healthy private workflow and fresh backup receipt. On failure keep traffic closed, inspect the actual current link and journal, and use `sudo legkyi-rollback VERIFIED_BUILD_ID` only for the rehearsed compatible target. Recheck all observations. If incompatible, preserve writes and fix forward. Database restoration is a separate decision.

## Further resilience exercises

Build remaining host closures separately. In a VM repeat with disk exhaustion, corrupted or incompatible kits, signals at every rename, power loss, failed restart, a stale card and Telegram outages. Verify real acknowledgement, alert retries, pinned-card behavior and failure recovery with test recipients. Use a local restic repository first to check skipped uploads, interrupted upload, settings-only changes, concurrent maintenance, weekly retention and full restore. Schedule pruning away from backup peaks and monitor lock contention. Test desktop, WSL and remote building with password and trust changes before authorizing any host switch.
