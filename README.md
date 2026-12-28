# homekube-apps

ArgoCD applications for the [homekube](https://github.com/jangroth/homekube) cluster, managed via the [App-of-Apps pattern](https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/).

ArgoCD watches this repo. A single root application (`applications/kustomization.yaml`) deploys everything below. Wave annotations control deployment order.

See [spec 005](https://github.com/jangroth/homekube/blob/main/docs/archive/specs/005-production-cluster-setup.md) for full capability descriptions, version policy, and acceptance criteria.

---

## Deployed Components

The full component/version/access table lives in the top-level [`homekube` README](../README.md#argocd-deployed-workloads) — this repo only covers ArgoCD-specific mechanics and repo-local operational runbooks.

> ArgoCD itself is installed via Ansible (`homekube-main`), not managed here.

### Dex (human step)

Cap-9 (Identity & SSO) uses Google as the upstream identity provider via Dex. Dex is the sign-in for Grafana, ArgoCD and Coder, so a broken Dex Secret locks all three out of SSO; each keeps a local break-glass login.

**1. Enable Tailscale HTTPS on pi0** (one-time, gives Dex a publicly trusted cert via Let's Encrypt):

```sh
ssh homekube@pi0
tailscale cert pi0.taild13083.ts.net   # issues the cert, stored in /var/lib/tailscale/certs/
```

**2. Create the Google OAuth2 client** in [Google Cloud Console](https://console.cloud.google.com/apis/credentials) (one-time; rotation adds a secret to the same client):
- Application type: **Web application**
- Name: `homekube-dex`
- Authorized redirect URIs: `https://pi0.taild13083.ts.net/dex/callback`
- Keep the dialog with the **Client ID** and **Client Secret** open until step 3 has them in Infisical; they go in no password manager.

**3. Secrets in Infisical.** Dex's two Secrets come from Infisical project `dex-idp` (`applications/wave-02-apps/dex-extras/infisicalsecrets.yaml`), whose project and machine identity come from `homekube-main`'s `terraform/infisical/`. If Infisical was rebuilt empty rather than restored, set `identityId` in both InfisicalSecrets to `dex-idp` from its `terraform output identity_ids`. Dex syncs in the same wave as Infisical, so on a fresh cluster its pod waits for its Secrets until Infisical is up and filled.

Infisical UI (`https://192.168.86.247`) → project `dex-idp` → Production, one folder per Secret:

| Path | Keys | Synced into |
|------|------|-------------|
| `/google-oauth` | `clientID`, `clientSecret` (step 2) | `dex/dex-google-oauth` |
| `/coder-client` | `CODER_CLIENT_SECRET` (= Coder's `CODER_OIDC_CLIENT_SECRET`) | `dex/dex-coder-client` |

Dex restarts within about a minute of a change (`syncConfig.resyncInterval` plus `secrets.infisical.com/auto-reload`). Infisical holds the only copy of these values, covered by its daily backup. On a rebuild with an empty Infisical, add a new Google client secret (rotation below) and generate a new Coder client secret ([Coder](#coder-human-step) step 1).

**4. After Dex is deployed**, configure `tailscale serve` on pi0 to proxy HTTPS → Dex LB VIP:

```sh
ssh homekube@pi0
sudo tailscale serve --bg --https=443 http://192.168.86.244:5556
# Verify: curl -s https://pi0.taild13083.ts.net/dex/.well-known/openid-configuration | jq .issuer
```

**5. Approve the Tailscale route** if prompted in the [Tailscale admin console](https://login.tailscale.com/admin).

#### Rotation

- **Google client secret**, make-before-break: Google Cloud Console → Credentials → `homekube-dex` → **Add secret**. Enter it as `clientSecret` in `/google-oauth` (the client ID stays). Once Dex has restarted, sign in through Dex (Verify), then **Disable** and **Delete** the old secret in the console.
- **Coder client secret**: the same value lives in Dex's `/coder-client` and Coder's `/coder`, and Coder's sign-in fails while they differ. Generate one value, save it in Dex's folder, wait for Dex to restart, then save it in Coder's:

```sh
openssl rand -hex 32 | pbcopy
# → paste as CODER_CLIENT_SECRET in dex-idp /coder-client, then as CODER_OIDC_CLIENT_SECRET in coder /coder
pbcopy </dev/null
```

#### Verify

The Secrets are owned by their InfisicalSecrets, and sign-in through Dex works for each client. The identity's isolation is checked once per Terraform apply, not here (`homekube-main` README, "Infisical configuration (human step)"). If a Secret is missing while its InfisicalSecret reports synced, restart the operator (homekube#132 (deleted Secret not recreated)): `kubectl -n infisical-operator rollout restart deploy/infisical-controller-manager`.

```sh
for s in dex-google-oauth dex-coder-client; do
  kubectl -n dex get infisicalsecret $s -o jsonpath="$s: {.status.conditions[*].status}{'\n'}"     # True True True
  kubectl -n dex get secret $s -o jsonpath="$s: {.metadata.ownerReferences[*].kind}{'\n'}"         # InfisicalSecret only
done
kubectl -n dex rollout status deploy/dex
```

Then sign in with Dex, in a private window, to Grafana (`https://192.168.86.243`), ArgoCD (`https://192.168.86.241`) and Coder (`https://192.168.86.248`).

#### Cutover from sealed secrets

One-time, homekube#127 (Dex's secrets from Infisical). ArgoCD's prune of the SealedSecrets deletes today's Secrets; the running Dex pod keeps its environment, and the rolling restart waits for the new Secrets. Infisical must be filled before the merge, and step 3 follows straight away: a Dex pod rescheduled before the Secrets exist fails to start, taking down sign-in for all three clients.

1. Add a new Google client secret (Rotation) and enter `clientID` (unchanged; copy it from the console) and the new `clientSecret` in `/google-oauth`. Keep the old secret enabled.
2. Generate the new Coder client secret (Rotation) and save it in Dex's `/coder-client` only. Nothing reads it before the merge.
3. Merge. Coder's sign-in fails from Dex's restart until step 4. Once ArgoCD has synced, restart the operator (homekube#132 (deleted Secret not recreated)) and wait for `kubectl -n dex rollout status deploy/dex`.
4. Save the same value as `CODER_OIDC_CLIENT_SECRET` in Coder's `/coder`; Coder restarts within about a minute.
5. Run **Verify**, including all three sign-ins.
6. Disable and delete the old Google client secret in the console, and delete any password-manager copy of the old Google client.

---

### Alertmanager Telegram secret (human step)

Before pushing the Alertmanager Telegram config, create the sealed secret:

```sh
# 1. Create a bot via @BotFather; get the bot token and target chat ID.
# 2. Seal and commit:
kubectl create secret generic alertmanager-telegram \
  --from-literal=bot_token=<YOUR_TELEGRAM_BOT_TOKEN> \
  --namespace observability \
  --dry-run=client -o yaml | \
  kubeseal \
    --controller-name sealed-secrets \
    --controller-namespace kube-system \
    --namespace observability \
  > applications/wave-01-apps/prometheus-extras/alertmanager-telegram.yaml

# 3. Get the chat ID — send a message to the bot, then:
#      curl https://api.telegram.org/bot<TOKEN>/getUpdates | jq '.result[].message.chat.id'
#    Replace chat_id: 0 in kube-prometheus.yaml (alertmanager.config.receivers) with the integer.
# 4. Commit alertmanager-telegram.yaml first (or in the same commit), then push.
#    Alertmanager mounts this secret — it cannot start without it.
```

---

### Grafana admin (human step)

Grafana's local `admin` account is the break-glass login when Dex is down. Its Secret `observability/prometheus-grafana-admin` comes from Infisical project `grafana` (`applications/wave-01-apps/prometheus-extras/infisicalsecret.yaml`), whose project and machine identity come from `homekube-main`'s `terraform/infisical/`. If Infisical was rebuilt empty rather than restored, set `identityId` to `grafana` from its `terraform output identity_ids`. Grafana syncs in wave 01, before Infisical in wave 02, so on a fresh cluster its pod waits for the Secret until Infisical is up and filled.

Infisical UI (`https://192.168.86.247`) → project `grafana` → Production → path `/admin`, keys `admin-user` (`admin`) and `admin-password`. Infisical holds the only copy, covered by its daily backup; none goes in the password manager. Infisical doesn't sign in through Dex, so the password stays reachable when Dex is down.

Grafana has no persistent volume: every new pod rebuilds its database, taking the admin password from the Secret. So a change in Infisical takes effect when the auto-reload rollout replaces the pod, within about a minute (`syncConfig.resyncInterval` plus `secrets.infisical.com/auto-reload`); no `grafana cli admin reset-admin-password` is needed.

#### Rotation

```sh
openssl rand -hex 24 | pbcopy
# → paste as admin-password in grafana /admin
pbcopy </dev/null
```

#### Verify

The Secret is owned by its InfisicalSecret, and the password in it signs in. The identity's isolation is checked once per Terraform apply, not here (`homekube-main` README, "Infisical configuration (human step)"). If the Secret is missing while its InfisicalSecret reports synced, restart the operator (homekube#132 (deleted Secret not recreated)): `kubectl -n infisical-operator rollout restart deploy/infisical-controller-manager`.

```sh
kubectl -n observability get infisicalsecret prometheus-grafana-admin -o jsonpath="{.status.conditions[*].status}{'\n'}"   # True True True
kubectl -n observability get secret prometheus-grafana-admin -o jsonpath="{.metadata.ownerReferences[*].kind}{'\n'}"       # InfisicalSecret only
kubectl -n observability rollout status deploy/prometheus-grafana

grafana_login() {   # prints the HTTP status for admin:<password>
  curl -s --cacert <(kubectl -n observability get configmap homekube-ca -o jsonpath='{.data.homekube-ca\.crt}') \
    -o /dev/null -w '%{http_code}\n' -u "admin:$1" https://192.168.86.243/api/user
}
grafana_login "$(kubectl -n observability get secret prometheus-grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)"   # 200
```

#### Cutover from sealed secrets

One-time, homekube#128 (Grafana admin from Infisical). ArgoCD's prune of the SealedSecret deletes today's Secret; the running Grafana pod keeps its environment, and the rolling restart waits for the new Secret. Run the steps in one shell: step 5 uses `OLD` from step 2 and `grafana_login` from **Verify**.

1. Enter `admin-user` = `admin` and a new `admin-password` (Rotation) in `/admin`. Nothing reads it before the merge.
2. Keep the old password in your shell for step 5: `OLD=$(kubectl -n observability get secret prometheus-grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)`.
3. Merge. Once ArgoCD has synced, restart the operator (homekube#132 (deleted Secret not recreated)).
4. Run **Verify**.
5. Check that the old password no longer works, then forget it: `grafana_login "$OLD"` (from **Verify**) returns `401`; `unset OLD`.
6. Delete any password-manager copy of the old Grafana admin password.

---

### Homepage widget credentials (human step)

The Homepage dashboard ([spec 007](https://github.com/jangroth/homekube/blob/main/docs/archive/specs/007-homepage-dashboard.md)) authenticates its ArgoCD widget with an API token. The token cannot be pre-generated in source: it is minted by hand and entered in Infisical, and the Infisical operator syncs it into the Secret `homepage-widget-secrets` (`applications/wave-03-apps/homepage/infisicalsecret.yaml`). Homepage's project and machine identity come from `homekube-main`'s `terraform/infisical/` ("Infisical configuration (human step)" in its README). On a cluster rebuild, re-apply that Terraform, then re-mint the token. If Infisical was rebuilt empty rather than restored, the identity is new: set `identityId` in `infisicalsecret.yaml` to its `terraform output identity_ids`.

> Grafana gets a **link only, no widget**: Homepage's Grafana widget unconditionally calls `/api/admin/stats`, which requires Grafana server-admin credentials — unacceptable in the pod env of an unauthenticated dashboard. See spec 007, Open Question 2.

**1. ArgoCD API token.** The `homepage` local account (`apiKey` capability, `role:readonly`) is declared in the ArgoCD Helm values in `homekube-main` (`ansible/roles/gitops/files/argocd-helm-values.yaml`) — only the token is minted by hand:

```sh
argocd login 192.168.86.241 --username admin --insecure --grpc-web
argocd account get --account homepage            # note the IDs of tokens to revoke afterwards
argocd account generate-token --account homepage
```

**2. Enter it in Infisical.** UI (`https://192.168.86.247`) → project `homepage` → Production → path `/` → Add Secret: key `HOMEPAGE_VAR_ARGOCD_TOKEN`, value the token. Homepage restarts with it within about a minute (`syncConfig.resyncInterval` plus `secrets.infisical.com/auto-reload`).

**3. Verify and revoke the old token.**

```sh
kubectl -n homepage get infisicalsecret homepage-widget-secrets -o jsonpath='{.status.conditions[*].status}{"\n"}'   # True True True
kubectl -n homepage get secret homepage-widget-secrets -o jsonpath='{.metadata.ownerReferences[0].kind}'   # InfisicalSecret
argocd account delete-token --account homepage <old token ID>
```

If `homepage-widget-secrets` is missing while the InfisicalSecret reports synced, restart the operator: it skips unchanged secrets without checking the Secret still exists, see homekube#132 (deleted Secret not recreated).

```sh
kubectl -n infisical-operator rollout restart deploy/infisical-controller-manager
```

The identity's isolation is checked once per Terraform apply, not here (`homekube-main` README, "Infisical configuration (human step)").

---

### Infisical (human step)

Infisical ([spec 009](https://github.com/jangroth/homekube/blob/main/docs/archive/specs/009-infisical-phase-1.md)) needs its own bootstrap secrets, a backup before every version bump, and a manual restore procedure.

**1. Bootstrap secrets.** Generate the values, store them in the password manager **before** sealing, then seal. `ENCRYPTION_KEY` encrypts every stored secret and can't be rotated, so losing it makes the data unrecoverable even when you have a backup. On a rebuild, re-seal from the password-manager values; don't generate new ones.

```sh
ENC=$(openssl rand -hex 16); AUTH=$(openssl rand -base64 32); PGPW=$(openssl rand -hex 24)
# → store ENC, AUTH, PGPW in the password manager now

cd applications/wave-02-apps/infisical-extras
seal() { kubeseal --controller-name sealed-secrets --controller-namespace kube-system -o json; }   # zsh doesn't word-split "$VAR" commands

kubectl create secret generic infisical-secrets -n infisical --dry-run=client -o json \
  --from-literal=ENCRYPTION_KEY="$ENC" --from-literal=AUTH_SECRET="$AUTH" \
  --from-literal=DB_CONNECTION_URI="postgresql://infisical:$PGPW@postgres.infisical.svc.cluster.local:5432/infisical" \
  --from-literal=REDIS_URL='redis://redis.infisical.svc.cluster.local:6379' \
| seal > infisical-sealedsecret.yaml

kubectl create secret generic postgres-credentials -n infisical --dry-run=client -o json \
  --from-literal=POSTGRES_USER=infisical --from-literal=POSTGRES_PASSWORD="$PGPW" --from-literal=POSTGRES_DB=infisical \
| seal > postgres-sealedsecret.yaml

unset ENC AUTH PGPW
```

`rolloutOnEveryRender` is off, so changing `infisical-secrets` doesn't restart the pod. After the sync, run `kubectl -n infisical rollout restart deploy/infisical`.

**2. Before merging an Infisical bump.** Each release runs its DB migrations at startup, and there's no down-migration: the only way back is to restore the volume. Take a manual Longhorn backup of the `data-postgres-0` volume and wait for it to finish (Longhorn UI → Volumes → the `pvc-…` volume whose PVC is `data-postgres-0` → Create Backup), then merge. Postgres and Redis major bumps are disabled in Renovate. A Postgres major is a dump-and-restore migration.

**3. Restore.** The manifests are in [`manual/infisical-restore/`](manual/infisical-restore/). They restore a backup into a new volume in the throwaway namespace `infisical-restore`, so the live namespace is untouched. The same procedure is the starting point for a real recovery.

```sh
cd manual/infisical-restore
# 1. Set spec.fromBackup in 01-volume.yaml to the backup URL (Longhorn UI → Backup → volume → backup → URL)
kubectl apply -f 01-volume.yaml
kubectl -n longhorn-system get volumes.longhorn.io infisical-restore-pg -w   # wait for state "detached"
kubectl apply -f 02-pv-pvc.yaml
# 2. Create plain Secrets infisical-secrets and postgres-credentials in infisical-restore
#    (the commands in step 1 without --dry-run/seal, -n infisical-restore, and hosts *.infisical-restore.svc)
kubectl apply -f 03-workloads.yaml   # Infisical restarts until Postgres is up
kubectl -n infisical-restore port-forward deploy/infisical 8080:8080   # http://localhost:8080
# 3. Clean up
kubectl delete namespace infisical-restore
kubectl delete pv infisical-restore-pg
kubectl -n longhorn-system delete volumes.longhorn.io infisical-restore-pg
```

**4. Alert drills.** Both alerts route to Telegram. `root-app` restores each child Application's sync policy, and the child app restores its resources, so pause both for the drill and resume them in reverse order. Use `kubectl patch`: `argocd app set` refuses multi-source apps such as `infisical` without `--source-position`.

```sh
pause()  { kubectl -n argocd patch app "$1" --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'; }
resume() { kubectl -n argocd patch app "$1" --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'; }

# InfisicalDown: fires after 10m without a ready replica
pause root-app; pause infisical
kubectl -n infisical scale deploy/infisical --replicas=0
# … wait for the Telegram alert, then resume by 13m after the scale-down:
resume infisical   # restores replicas from git
resume root-app

# InfisicalSecretSyncErrors: fires after 15m of failed reconciles
pause root-app; pause homepage
kubectl -n homepage patch infisicalsecret homepage-widget-secrets --type merge \
  -p '{"spec":{"authentication":{"kubernetesAuth":{"serviceAccountRef":{"name":"no-such-sa"}}}}}'
# … wait for the Telegram alert, then:
resume homepage    # restores the InfisicalSecret from git
resume root-app
```

An Infisical outage also fails every InfisicalSecret's resync, so an outage of 15m, including the couple of minutes Infisical takes to become ready, fires the sync-error alert as well. That alert stays firing for about 20m after the last failed reconcile (its `[20m]` window), so let it clear before starting the second drill.

---

### Agent Vault proxy (human step)

The Agent Vault proxy ([spec 010](https://github.com/jangroth/homekube/blob/main/docs/archive/specs/010-agent-vault-hermes.md)) attaches Hermes's API credentials to its outbound requests, so Hermes only holds a session token. Its proxy, services, bundle and session live in Infisical and are created in the UI. Needs Infisical `>= v0.167.2` (proxy tokens); older servers only issue enrollment tokens, which `infisical/cli >= 0.44.7` can't use.

**1. Infisical UI** (`https://192.168.86.247`, default Agent Vault project; the open-source edition can't create others). Each token is shown once: keep its dialog open until step 2 has it in Infisical. Neither goes in the password manager.

- **Proxy** `homekube`: Advanced Options → traffic policy **Any host**, poll interval `60`. The **proxy token** goes into Infisical (step 2), not the password manager.
- **Access bundle** `hermes`, with services:
  - `tavily`: host `api.tavily.com`, method `POST`, paths `/search`, `/extract`. Bearer credential: header `Authorization`, prefix `Bearer`, value the real Tavily key.
  - `telegram`: host `api.telegram.org`, methods `GET`, `POST`, no paths, no credential. One substitution on surface **Path** (not Header: the token is in `/bot<token>/…`), placeholder `agent-vault-telegram`, value the real bot token.
- **Session** on bundle `hermes`, label `hermes-<YYYY-MM-DD>` so rotations can be told apart, expiry **Never** (the default is 7 days).

**2. Store both tokens.** The proxy token comes from Infisical project `agent-vault` (`applications/wave-03-apps/agent-vault/infisicalsecret.yaml`), whose project and machine identity come from `homekube-main`'s `terraform/infisical/`. If Infisical was rebuilt empty rather than restored, set `identityId` to `agent-vault` from its `terraform output identity_ids`. Infisical UI → project `agent-vault` → Production → path `/` → key `INFISICAL_AGENT_VAULT_PROXY_TOKEN`, value the proxy token. It syncs into `agent-vault/agent-vault-proxy-token`, and the proxy restarts within about a minute of a change (`syncConfig.resyncInterval` plus `secrets.infisical.com/auto-reload`).

Hermes's session goes into Infisical project `hermes`, folder `/agent-vault`, key `HTTPS_PROXY`, which the herminator chart syncs into `hermes/hermes-agent-vault` (herminator README, "Secrets in Infisical (human step)"). The session token is the password half of that URL. `read -s` keeps it out of shell history (zsh syntax; bash: `read -s -p "Session token: " ST`):

```sh
read -s "ST?Session token: "; echo
printf '%s' "http://x-agent-vault:${ST}@agent-vault-proxy.agent-vault.svc:17323" | pbcopy
unset ST
```

Paste it as `HTTPS_PROXY` in `/agent-vault`, then clear the clipboard: `pbcopy </dev/null`. Hermes restarts with it within about a minute.

The proxy pod doesn't start without `agent-vault-proxy-token`. Once it is Ready, the Proxies page shows `homekube` as connected, with a Certificate Authority fingerprint.

**3. Hermes's CA.** The proxy's CA goes into `applications/wave-03-apps/hermes.yaml` as `agentVault.caCert`, which also switches the chart's proxy settings on:

```sh
kubectl -n agent-vault port-forward deploy/agent-vault-proxy 17323 &
curl -s http://localhost:17323/_agent-vault/ca | jq -er .certificate > /tmp/agent-vault-ca.pem
kill %1
openssl x509 -in /tmp/agent-vault-ca.pem -noout -fingerprint -sha256
```

The fingerprint must match the one on the Proxies page (hover for the full value) before the PEM goes into `caCert`; keep it in the comment above `caCert`. A changed `caCert` restarts Hermes.

**4. Hermes's `.env`.** Brokered keys are placeholders on the PVC; Hermes treats `dummy`, `placeholder`, `changeme`, `none` and all-`x` values as unset, so use `agent-vault-<service>`:

```sh
kubectl -n hermes exec deploy/hermes -c hermes -- \
  sed -i -e 's/^TAVILY_API_KEY=.*/TAVILY_API_KEY=agent-vault-tavily/' \
    -e 's/^TELEGRAM_BOT_TOKEN=.*/TELEGRAM_BOT_TOKEN=agent-vault-telegram/' /opt/data/.env
kubectl -n hermes rollout restart deploy/hermes
```

Check with a web search from Hermes: the proxy log (`kubectl -n agent-vault logs deploy/agent-vault-proxy`) shows `"decision":"brokered"` for service `tavily`; a Telegram message shows `telegram` lines with `"substituted":["path"]`. Passthrough requests are not logged at info, so a substitution that doesn't fire leaves no trace: Telegram rejects the placeholder and Hermes parks the platform until `hermes gateway restart`.

On a rebuild, the proxy token and Hermes's session come back with Infisical's backup. A new proxy token re-enrolls the proxy and changes its CA, so `caCert` has to be fetched again; a new session only needs `HTTPS_PROXY` updated in Infisical.

#### Rotation

- **Brokered key** (e.g. Tavily): edit the credential on the service in bundle `hermes`. The proxy picks it up within one poll interval (60s); Hermes is untouched. If Hermes saw a 401 meanwhile it marks the key exhausted: `kubectl -n hermes exec deploy/hermes -c hermes -- su -s /bin/sh hermes -c 'hermes auth reset tavily'`.
- **Telegram bot token**: BotFather `/revoke` issues the new token at once and kills the old one; set it as the `telegram` substitution value. Polls in between get 401 and may park Telegram, so restart Hermes if it stops replying.
- **Session**, make-before-break: create a new session on bundle `hermes` and update `HTTPS_PROXY` in Infisical (step 2). Hermes restarts on its own. Once a web search shows `brokered`, revoke the old session. A revoked session gets 403 on every proxied request, so revoking first cuts off all of Hermes's web access.
- **Proxy token**, make-before-break: create a new token on proxy `homekube` and set it as `INFISICAL_AGENT_VAULT_PROXY_TOKEN` (step 2); the proxy restarts on its own and re-enrolls, so expect a new CA and redo step 3's `caCert` (Hermes fails TLS until it syncs). Once a web search from Hermes shows `brokered`, revoke the old token. A revoked proxy token gets 503 on every request.

#### Verify

The Secret is owned by its InfisicalSecret. The identity's isolation is checked once per Terraform apply, not here (`homekube-main` README, "Infisical configuration (human step)"). If the Secret is missing while its InfisicalSecret reports synced, restart the operator (homekube#132 (deleted Secret not recreated)): `kubectl -n infisical-operator rollout restart deploy/infisical-controller-manager`.

```sh
kubectl -n agent-vault get infisicalsecret        # agent-vault-proxy-token: READY True
kubectl -n agent-vault get secret agent-vault-proxy-token -o jsonpath='{.metadata.ownerReferences[*].kind}{"\n"}'   # InfisicalSecret only
```

Then run a web search from Hermes: the proxy log shows `"decision":"brokered"` for `tavily`.

#### Cutover from sealed secrets

One-time, homekube#124 (Agent Vault's proxy token from Infisical). ArgoCD's prune of the SealedSecret deletes today's Secret; the running proxy keeps its old token until it restarts, but a restart before Infisical has the value leaves it down.

1. Create a new token on proxy `homekube` and enter it in Infisical (step 2). Keep the old token.
2. Merge. Once ArgoCD has synced, restart the operator (homekube#132 (deleted Secret not recreated)) and then the proxy (`kubectl -n agent-vault rollout restart deploy/agent-vault-proxy`): auto-reload fires on a change, so a recreated Secret may leave the running pod on the old token. Until the operator restart, the new pod from the merge sits in `CreateContainerConfigError` while the old one keeps serving. Then run **Verify**.
3. Compare the fingerprint on the Proxies page with the comment above `caCert`. A new token re-enrolls the proxy, so expect a new CA: redo step 3's `caCert` in a follow-up PR. Hermes's proxied requests fail TLS from the proxy restart until that PR syncs, so do both back to back.
4. Revoke the old token, and delete "Agent Vault proxy token (homekube)" from the password manager.

---

### Coder (human step)

Coder ([spec 011](https://github.com/jangroth/homekube/blob/main/docs/archive/specs/011-coder-install.md)) needs bootstrap secrets, two owner accounts, a template-push user, and a backup before every version bump.

**1. Secrets.** Coder's four Secrets come from Infisical project `coder` (`applications/wave-03-apps/coder-extras/infisicalsecrets.yaml`), whose project and machine identity come from `homekube-main`'s `terraform/infisical/`. If Infisical was rebuilt empty rather than restored, set `identityId` in all four InfisicalSecrets to `coder` from its `terraform output identity_ids`. The Dex client secret is in both Coder's and Dex's projects; it changes as [Dex](#dex-human-step) Rotation describes.

Infisical UI (`https://192.168.86.247`) → project `coder` → Production, one folder per Secret:

| Path | Keys | Synced into |
|------|------|-------------|
| `/coder` | `CODER_PG_CONNECTION_URL`, `CODER_OIDC_CLIENT_SECRET` (= `DEX_CLIENT_SECRET`) | `coder/coder-secrets` |
| `/postgres` | `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | `coder/postgres-credentials` |
| `/agent-vault-session` | `HTTPS_PROXY` of the shared session no workspace reads any more; removed with #142 (token minter) | `coder-workspaces/agent-vault-session` |
| `/template-push` | `CODER_SESSION_TOKEN` (step 3) | `coder/template-push-token` |

Coder and Postgres restart within about a minute of a change (`syncConfig.resyncInterval` plus `secrets.infisical.com/auto-reload`). Postgres reads `POSTGRES_PASSWORD` only when it initialises an empty volume; on an existing volume, the password changes with `ALTER USER` (rotation below). A volume restored from backup keeps the backup's password: if Infisical's differs, `ALTER USER` to Infisical's value.

Infisical holds the only copy of these values, covered by its daily backup; none goes in the password manager. Each can be regenerated: the Postgres password with `ALTER USER` (local connections in the pod are trusted), the OIDC secret as Dex's Rotation describes, the session with a new one, the push token as step 3 describes.

**Rebuild** (empty volume). Generate, fill the `/coder` and `/postgres` folders, and enter the OIDC secret in Dex's `/coder-client` too:

```sh
PGPW=$(openssl rand -hex 24); OIDC=$(openssl rand -hex 32)

echo "Coder (spec 011)
POSTGRES_USER=coder
POSTGRES_PASSWORD=$PGPW
POSTGRES_DB=coder
CODER_PG_CONNECTION_URL=postgres://coder:$PGPW@postgres.coder.svc.cluster.local:5432/coder?sslmode=disable
CODER_OIDC_CLIENT_SECRET=$OIDC"
# → enter in Infisical coder /coder and /postgres, and CODER_CLIENT_SECRET=$OIDC in dex-idp /coder-client; clear the terminal afterwards

unset PGPW OIDC
```

**Rotate the Postgres password.** The OIDC secret stays. Enter the new values in Infisical, change the password in the database, then save `POSTGRES_PASSWORD` and `CODER_PG_CONNECTION_URL` in Infisical straight away. Coder's open connections survive until it restarts with the new URL.

```sh
PGPW=$(openssl rand -hex 24)
echo "POSTGRES_PASSWORD=$PGPW
CODER_PG_CONNECTION_URL=postgres://coder:$PGPW@postgres.coder.svc.cluster.local:5432/coder?sslmode=disable"
# → edit in Infisical /coder and /postgres, but don't save yet; clear the terminal afterwards

printf "ALTER USER coder PASSWORD '%s';\n" "$PGPW" | kubectl -n coder exec -i postgres-0 -- psql -U coder -d coder
unset PGPW
```

**Verify** after any change: the Secrets are owned by their InfisicalSecrets. The identity's isolation is checked once per Terraform apply, not here (`homekube-main` README, "Infisical configuration (human step)"). If a Secret is missing while its InfisicalSecret reports synced, restart the operator (homekube#132 (deleted Secret not recreated)): `kubectl -n infisical-operator rollout restart deploy/infisical-controller-manager`.

```sh
for s in coder/coder-secrets coder/postgres-credentials coder-workspaces/agent-vault-session coder/template-push-token; do
  kubectl -n ${s%/*} get infisicalsecret ${s#*/} -o jsonpath="${s}: {.status.conditions[*].status}{'\n'}"     # True True True
  kubectl -n ${s%/*} get secret ${s#*/} -o jsonpath="${s}: {.metadata.ownerReferences[*].kind}{'\n'}"         # InfisicalSecret only
done
```

Then sign in with Dex and run the template smoke test (step 3).

**Cutover from sealed secrets** (one-time, homekube#123 (Coder's secrets from Infisical)). Every value is new except the OIDC secret, which changed with Dex's in homekube#127 (Dex's secrets from Infisical). ArgoCD's prune of the SealedSecrets deletes today's Secrets, so Infisical must be filled before the merge.

1. Create a new Agent Vault session and enter its `HTTPS_PROXY` in `/agent-vault-session` ([Agent Vault for workspaces](#agent-vault-for-workspaces-human-step) steps 1 and 2). Keep the old session.
2. Copy the current OIDC secret into `/coder` as `CODER_OIDC_CLIENT_SECRET`: `kubectl -n coder get secret coder-secrets -o jsonpath='{.data.CODER_OIDC_CLIENT_SECRET}' | base64 -d | pbcopy`, then `pbcopy </dev/null`.
3. Run the rotation block above up to the `ALTER USER` line, and enter its values plus `POSTGRES_USER=coder` and `POSTGRES_DB=coder` in `/coder` and `/postgres`. Nothing reads them before the merge, so save them now.
4. Run the `ALTER USER` line, then merge straight away.
5. Once ArgoCD has synced, restart the operator (homekube#132 (deleted Secret not recreated)), then run **Verify**, sign in and run the smoke test.
6. Revoke the old Agent Vault session.

**2. Owners.** Coder emails are unique, so the break-glass owner uses a `+breakglass` alias. With OIDC signups off, the daily user is created up front, and the first Dex login links to it by email. Don't use "Convert to OIDC" in account settings: it removes the password.

1. **Right after the first sync**, open `https://192.168.86.248` and create the first user with `<you>+breakglass@<domain>`. Store its password in the password manager. Until a user exists, anyone who reaches the UI can claim the owner account through any login method, whatever the signup settings say.
2. From darth (`brew install coder`, ideally matching the server version; homekube-ca must be trusted in the macOS keychain). The email must match the Google account exactly, since the first Dex login links by email:
   ```sh
   coder login https://192.168.86.248   # browser opens; sign in as the break-glass owner, paste the token back
   coder users create --login-type oidc --email <you>@<domain> --username <user>
   coder users edit-roles <user> --roles owner
   coder users list                     # both users, both owner
   ```
3. Log out, then **Sign in with Dex** as the daily user. Another Google account should get "Signups are disabled".

**3. Template.** The template in [`applications/wave-03-apps/coder-template/`](applications/wave-03-apps/coder-template/) is Coder state, not a Kubernetes object. ArgoCD app `coder-template` packs it into a ConfigMap and, after each sync, runs the Job `coder-template-push`. The Job pulls the active version and pushes only if the files differ, since every push creates a new version even for identical files. Its ConfigMap name changes with the template, so a merge that touches the template, a Renovate image bump included, syncs the app and pushes. The Job pushes the same directory as two templates, set apart by the Terraform variable `mode`: `task-workspace` (`mode=task`, task workspaces Hermes creates) and `debug-workspace` (`mode=debug`, the owner's workspaces for inspecting the agent's environment: same image and egress, no `repo`, no session token, no GitHub). It then sets the task template's autostop to 2 h (`--default-ttl`), so a workspace orphaned by a Hermes restart stops on its own. Change the template in git only; never edit it in the UI.

```sh
coder templates versions list task-workspace                # newest version is active, created by template-pusher
coder templates versions list debug-workspace               # same
kubectl -n coder logs job/coder-template-push               # "nothing to push", or the push output
```

A failed push fails the app's sync in ArgoCD, which retries a few times (coderd may still be starting after a rebuild).

**Renaming a template (human step).** The Job finds templates by name, and a push to an unknown name creates a new template. On a fresh cluster the Job creates both templates directly. To rename one on a running cluster, rename it in Coder before merging the new name, so the Job finds it there. Existing workspaces keep running, since they reference the template by ID. The task template was renamed from `kubernetes` this way:

```sh
coder templates edit kubernetes --name task-workspace --display-name "Task workspace" --yes
coder templates list                                        # task-workspace and debug-workspace only
```

The Job pushes as `template-pusher`, a password user with role Template Admin, the least role that can push templates; service accounts are a Premium feature. Its token lives in Infisical `/template-push` (step 1) and nowhere else. Create the user once, as an owner, then mint a token straight into Infisical:

```sh
coder users create --username template-pusher --email template-pusher@homekube.local \
  --login-type password --password "$(openssl rand -base64 36)"   # random, never recorded; the user only works through tokens
coder users edit-roles template-pusher --roles template-admin
coder tokens create --user template-pusher --name argocd-template-push --lifetime 8760h
# → enter as CODER_SESSION_TOKEN in Infisical coder /template-push; clear the terminal afterwards
```

**Rotate** before the year is up: mint a new token as above, replace it in Infisical, then `coder tokens rm --user template-pusher <old-token-name>`. The Job reads the token only when it runs, so nothing restarts.

On a fresh coderd, the first push creates the template, so no hand push is needed after a rebuild once the token is in Infisical.

Existing workspaces keep their version until updated: `coder update <owner>/<workspace>` or **Update** in the UI. The home volume survives the update. A workspace whose stored `repo` or `issue` no longer passes the template's validation (one created before both became required) can't be updated: delete it and create a new one, on `debug-workspace` if it was for inspecting.

For daily use, log the CLI in as the daily user (`coder login`, then **Sign in with Dex**). `coder ssh <name>` only finds the logged-in user's workspaces; as another owner, use `<owner>/<name>`.

Smoke test after a template change:

```sh
coder create ws1 --template debug-workspace --use-parameter-defaults --yes
coder ssh ws1 -- 'echo hello > ~/persist.txt'
coder stop ws1 --yes && coder start ws1 --yes
coder ssh ws1 -- 'cat ~/persist.txt'                # hello
coder delete ws1 --yes
kubectl -n coder-workspaces get pod,pvc             # nothing left
```

Every build, stop and delete included, runs `terraform init`, which fetches provider checksums from registry.terraform.io and github.com. A failure in "Initializing Terraform Directory" with a 5xx from GitHub is upstream: retry the build.

**4. Before merging a Coder bump.** Coder runs DB migrations at startup and has no down-migration. Back up the `data-postgres-0` volume in namespace `coder` first (Longhorn UI → Volumes → the `pvc-…` volume whose PVC is `data-postgres-0` → Create Backup), wait for it to finish, then merge. Coder chart bumps arrive as their own Renovate PR.

---

### GitHub App `homekube-agent` and `agent-sandbox` (human step)

Agents reach GitHub as the GitHub App `homekube-agent` (ADR-0019), installed only on the repos an agent may work on; for now that is `jangroth/agent-sandbox`, a public trivial codebase (public because rulesets on a personal account's private repos are enforced only with GitHub Pro).

**1. App.** GitHub → Settings → Developer settings → GitHub Apps → New GitHub App:

- Name `homekube-agent`, homepage `https://github.com/jangroth/agent-sandbox`, no callback or setup URL
- Webhook **inactive**
- Repository permissions: **Contents** read/write, **Pull requests** read/write, Metadata read; everything else no access
- Installable **only on this account**

**2. Install** (App → Install App → `jangroth`): **Only select repositories** → `agent-sandbox`. The installation ID is the number at the end of the resulting `/settings/installations/<id>` URL.

**3. Ruleset** on the default branch: PR with one approval (the App can't approve its own PR, so it's the owner's), stale approvals dismissed, no force push or deletion, empty bypass list.

```sh
gh api -X POST repos/jangroth/agent-sandbox/rulesets --input - <<'EOF'
{
  "name": "main: PR + owner approval",
  "target": "branch",
  "enforcement": "active",
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "bypass_actors": [],
  "rules": [
    { "type": "pull_request", "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false } },
    { "type": "non_fast_forward" },
    { "type": "deletion" }
  ]
}
EOF
gh api repos/jangroth/agent-sandbox/rules/branches/main --jq '[.[].type]'   # pull_request, non_fast_forward, deletion
```

**4. Private key.** App → Credentials → Key pairs → New key. Store the `.pem` contents, App ID, Client ID and installation ID in the password manager as "GitHub App homekube-agent", verify (step 5), then delete the download. Not sealed yet: nothing in the cluster uses the key until the token minter of [Spec: Hermes drives Coder](https://github.com/jangroth/homekube/issues/115).

**5. Mint an installation token by hand** (also the verification). Tokens last one hour.

```sh
PEM=<path-to-pem> APP_ID=<app-id> INSTALLATION_ID=<installation-id>
b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
now=$(date +%s)
h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64)
p=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$APP_ID" | b64)
jwt="$h.$p.$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$PEM" | b64)"
resp=$(curl -fsS -X POST -H "Authorization: Bearer $jwt" \
  "https://api.github.com/app/installations/$INSTALLATION_ID/access_tokens")
jq -c '{permissions, repository_selection}' <<<"$resp"   # contents/pull_requests write, metadata read, selected
TOKEN=$(jq -r .token <<<"$resp")
curl -fsS -H "Authorization: Bearer $TOKEN" https://api.github.com/installation/repositories \
  | jq -c '[.repositories[].full_name]'                 # ["jangroth/agent-sandbox"]
# Revoke when done: curl -fsS -X DELETE -H "Authorization: Bearer $TOKEN" https://api.github.com/installation/token
```

#### Rotation

- **Private key**, make-before-break: create a new key, store it, mint a token with it (step 5), then delete the old key under Credentials → Key pairs. Tokens already minted stay valid until they expire.

---

### Aperture egress Tailscale key (human step)

Workspaces reach Aperture through one shared egress pod (ADR-0020), the only tailnet device on their behalf, tagged `tag:coder-workspaces`. The tag and its tests live in the tailnet policy file in the private `ai-gateway` repo.

The auth key is read only on the first join: the pod keeps its tailnet identity in its state Secret, and tagged devices don't expire. The key is `optional` in the Deployment, so the egress starts from that state even while the key's Secret is missing. Without state and without a key, the `tailscale` container waits for an interactive login instead.

**1. Auth key.** Tailscale admin console → Settings → Keys → Generate auth key: description `homekube coder-workspaces egress`, **reusable**, **not ephemeral** (the device must survive pod restarts), pre-approved, tag `tag:coder-workspaces`, 90-day expiry. Keep the dialog open until step 2 has it in Infisical; it goes in no password manager.

**2. Enter it in Infisical.** The key comes from Infisical project `aperture-egress` (`applications/wave-03-apps/aperture-egress/infisicalsecret.yaml`), whose project and machine identity come from `homekube-main`'s `terraform/infisical/`. If Infisical was rebuilt empty rather than restored, set `identityId` to `aperture-egress` from its `terraform output identity_ids`. Infisical UI (`https://192.168.86.247`) → project `aperture-egress` → Production → path `/` → key `TS_AUTHKEY`, value the auth key. It syncs into `aperture-egress/aperture-egress-tailscale`, and the egress restarts within about a minute of a change (`syncConfig.resyncInterval` plus `secrets.infisical.com/auto-reload`). The Deployment is `Recreate`, so each restart cuts workspaces off from Aperture for a few seconds.

#### Rotation

An expired key matters only when the state is lost (rebuild, deleted state Secret). Then generate a new key (step 1), enter it in Infisical (step 2), and the egress joins with it. Revoke the old key in the admin console.

#### Verify

The Secret is owned by its InfisicalSecret, the egress is running, and a workspace reaches Aperture through it (`ws1` is any running workspace). If the Secret is missing while its InfisicalSecret reports synced, restart the operator (homekube#132 (deleted Secret not recreated)): `kubectl -n infisical-operator rollout restart deploy/infisical-controller-manager`. The identity's isolation is checked once per Terraform apply, not here (`homekube-main` README, "Infisical configuration (human step)").

```sh
kubectl -n aperture-egress get infisicalsecret        # aperture-egress-tailscale: READY True
kubectl -n aperture-egress get secret aperture-egress-tailscale -o jsonpath='{.metadata.ownerReferences[*].kind}{"\n"}'   # InfisicalSecret only
kubectl -n aperture-egress get pods                   # 2/2 Running
coder ssh ws1 -- curl -s -o /dev/null -w '%{http_code}\n' http://aperture-egress.aperture-egress.svc/v1/models  # 200
```

#### Cutover from sealed secrets

One-time, homekube#125 (aperture-egress Tailscale auth key from Infisical). The cutover doesn't exercise the new key, since the egress keeps its tailnet identity. Revoking the old key doesn't affect the joined device.

1. Generate a new key (step 1) and enter it in Infisical (step 2). Check in the admin console's key list that it is reusable, not ephemeral and tagged `tag:coder-workspaces`: the next join is the first time it is used.
2. Merge. The operator restarts the egress on its first reconcile and again once the Secret exists; each is a few seconds' gap for workspaces.
3. Wait until `kubectl -n aperture-egress get sealedsecret` returns nothing, then run **Verify**. If the Secret is missing, restart the operator as Verify says.
4. Revoke the old key in the admin console, and delete "Tailscale auth key (coder-workspaces egress)" from the password manager.

---

### OpenCode through the Aperture egress (human step)

`aperture-egress` (namespace `aperture-egress`) is one pod with two containers. `tailscale` joins the tailnet as `homekube-aperture-egress` in kernel mode with `--shields-up`. `nginx` serves plain HTTP on `aperture-egress.aperture-egress.svc:80` and proxies `/v1/` only (everything else is 404, so Aperture's connectors stay out of reach) to Aperture's tailnet IP `100.126.29.31` with `Host: ai.taild13083.ts.net`, unbuffered so streamed completions pass through. A NetworkPolicy admits only namespace `coder-workspaces`. Aperture sees every workspace as this one device.

The Coder template passes OpenCode its whole config in `OPENCODE_CONFIG_CONTENT`: one `openai-compatible` provider `aperture` at the egress, model `aperture/<model>` from the mutable **OpenCode model** parameter (default `qwen/qwen3.8-27b`, any Aperture model ID), `permission: allow`, no autoupdate, no sharing. Nothing is written to the home volume; the config is rebuilt on every start.

Things to know:

- Aperture's tailnet IP is pinned here (`aperture-egress/configmap.yaml`) and in Hermes's chart values; change both if it moves.
- A ConfigMap change doesn't restart the pod: `kubectl -n aperture-egress rollout restart deploy/aperture-egress`.
- The NetworkPolicy covers pods only: Cilium still admits node and hostNetwork traffic by default.
- `opencode run` exits 0 on an answer and 1 on an error (unknown model: Aperture's `no route found for model`; egress unreachable: `ECONNREFUSED` after about 11 retries).

**1. After merge.** ArgoCD syncs the egress. Check the device `homekube-aperture-egress` appears in the Tailscale admin console with `tag:coder-workspaces`. Check the template push landed ([Coder](#coder-human-step) step 3) and update the workspace (`coder update <workspace>`).

**2. Checks** (`ws1` is any workspace on the new template version):

```sh
# Answers through Aperture, non-interactively, with an exit code
coder ssh ws1 -- 'opencode run "Reply with exactly PONG."; echo exit=$?'     # PONG, exit=0
coder ssh ws1 -- 'opencode run -m aperture/nope "Reply PONG."; echo exit=$?' # error, exit=1

# The model parameter switches the model (the header line shows it).
# UI: workspace → Settings → Parameters → OpenCode model = qwen/qwen3.8-flash, then restart.
coder ssh ws1 -- 'opencode run "Reply PONG." | head -3'                       # build · qwen/qwen3.8-flash

# Only workspaces reach the egress
coder ssh ws1 -- curl -s -o /dev/null -w '%{http_code}\n' http://aperture-egress.aperture-egress.svc/v1/models  # 200
kubectl run ae-probe -n default --rm -it --restart=Never --image=curlimages/curl -- \
  curl -m 5 -s -o /dev/null -w '%{http_code}\n' http://aperture-egress.aperture-egress.svc/v1/models        # 000

# No tailnet credential in coder-workspaces
kubectl -n coder-workspaces get secrets -o name                               # no tailscale Secret
coder ssh ws1 -- "tr '\0' '\n' </proc/1/environ | grep -c '^TS_'"            # 0
```

Change the model in the UI: CLI 2.38 against server 2.39 ignored `--parameter` on `coder update`, `restart` and `start`, while the API and UI apply it. Check the pod's environment (`/proc/1/environ`), not a session's: the Coder agent adds `TS_DEBUG_TRIM_WIREGUARD=false` to every session, a networking switch, not a credential.

Renovate's `kubernetes` manager tracks both images in `aperture-egress/deployment.yaml`. `tailscale/tailscale` bumps for the egress and Hermes's sidecar arrive as one grouped PR. To check the tracking without GitHub, run Renovate locally in extract-only mode from a clone in a Docker-shared directory:

```sh
docker run --rm -e LOG_LEVEL=debug -v "$PWD":/usr/src/app renovate/renovate \
  --platform=local --dry-run=extract 2>&1 | grep -E '"depName": "(nginxinc/nginx-unprivileged|tailscale/tailscale)"'
```

---

### Agent Vault for workspaces (human step)

Task workspaces reach GitHub through the Agent Vault proxy (ADR-0012), which attaches the `homekube-agent` installation token; a workspace holds only a session token. Each repo has its own bundle, and each task workspace its own session on its repo's bundle, which Hermes creates and delivers after creating the workspace (homekube#115 (Spec: Hermes drives Coder)). Debug workspaces get no session and no GitHub.

**1. Infisical UI** (default Agent Vault project, as for [Agent Vault proxy](#agent-vault-proxy-human-step)), once per repo. For `agent-sandbox`:

- **Global variable** `GH_TOKEN_AGENT_SANDBOX`: the installation token for `agent-sandbox`. Both services reference it, so one edit updates both.
- **Access bundle** `agent-sandbox`, named exactly like the repo (sessions are minted on the bundle named by the workspace's `repo` parameter), with these services attached. A service can sit in several bundles; one the bundle lacks is passed through unlogged, so GitHub sees the placeholder and answers 401:
  - `github-git`: host `github.com`, methods `GET`, `POST`, no paths. Basic credential: username `x-access-token`, password `{{GH_TOKEN_AGENT_SANDBOX}}`.
  - `github-api`: host `api.github.com`, methods `GET`, `POST`, `PATCH`, `PUT`, `DELETE`, no paths. Bearer credential: header `Authorization`, prefix `Bearer`, value `{{GH_TOKEN_AGENT_SANDBOX}}`.
- **Grants**: none yet. As Agent Vault Admin you mint sessions on every bundle without a grant. Hermes's machine identity is granted the repo bundles with #143 (Hermes's own GitHub access).

The bundle `coder-workspaces` and its session in Infisical `coder` `/agent-vault-session` no longer reach any workspace; #142 (token minter) removes them.

**2. Check a task workspace by hand** (until `hermes-task` exists). Its startup waits five minutes for `~/.agent-vault/session-token` and fails with `no session token` if it doesn't arrive; a token delivered later is picked up only after a restart. The commands below do what Hermes will do: mint a short session as yourself and write its token over `coder ssh` stdin. They need the Infisical CLI on darth (`infisical login --domain https://192.168.86.247`, once). The project ID is that of the only Agent Vault project the open-source edition has (`GET /api/v1/projects?type=agent-vault` with `infisical user get token`); a rebuilt Infisical gets a new one. Run them line by line.

```sh
coder create ws1 --template task-workspace --parameter repo=agent-sandbox --parameter issue=1 --use-parameter-defaults --yes
export INFISICAL_DOMAIN=https://192.168.86.247
S=$(infisical agent-vault sessions create --project-id b206793a-944f-432e-a721-2cb760c09045 \
  --access-bundle agent-sandbox --ttl 1h --label check-ws1 --silent -o json)
jq -j .token <<<"$S" | coder ssh ws1 -- 'umask 077 && mkdir -p ~/.agent-vault \
  && cat >~/.agent-vault/session-token.new && mv ~/.agent-vault/session-token.new ~/.agent-vault/session-token'
SID=$(jq -r .id <<<"$S"); unset S
```

The token never becomes a Coder parameter or pod env: the template's startup builds `HTTPS_PROXY` from the file, for commands run over `coder ssh` (`BASH_ENV`) and for terminals (`.bashrc`). Shells inside the workspace do export it, so don't dump `env` into logs. Revoke the check session afterwards: `infisical agent-vault sessions revoke "$SID"`.

#### Rotation

- **GitHub token**: set `GH_TOKEN_AGENT_SANDBOX` to a token minted as in [GitHub App `homekube-agent`](#github-app-homekube-agent-and-agent-sandbox-human-step) step 5. The proxy picks it up within one poll interval (60s); workspaces are untouched.
- **Session**: one per task, revoked by Hermes when the task ends. Revoke one early on the Sessions page; that cuts its workspace off from GitHub, the kill switch.

---

### GitHub from a workspace (human step)

A workspace delivers work as a PR through the Agent Vault proxy. The Coder template sets:

- `HTTPS_PROXY` (and `https_proxy`) built from the session-token file `~/.agent-vault/session-token` ([Agent Vault for workspaces](#agent-vault-for-workspaces-human-step) step 2), the session token only. `NO_PROXY` exempts localhost, `.svc`, `.cluster.local` and coderd's access URL, so coderd and in-cluster Services (the Aperture egress, plain HTTP) are reached directly. No `HTTP_PROXY`: plain-HTTP destinations aren't proxied.
- One CA bundle (`/etc/coder-ca/bundle.crt`: system CAs, homekube-ca, Agent Vault's CA from ConfigMap `coder-workspaces/agent-vault-ca`) in every CA variable the image's tools read.
- Placeholders, no credential helper: `GH_TOKEN=agent-vault-github`, and git rewrites `https://github.com/` to carry the same placeholder (`GIT_CONFIG_*` env, so `.git/config` keeps the plain URL). Agent Vault replaces both with the installation token.
- Git identity `homekube-agent[bot]` with the bot's noreply email.

The NetworkPolicy on the proxy admits namespaces `hermes` and `coder-workspaces`.

Things to know:

- Agent Vault's CA is pinned twice, here and in Hermes's `agentVault.caCert` (`hermes.yaml`). It changes when the proxy is re-created in Infisical; update both (fetch it as in [Agent Vault proxy](#agent-vault-proxy-human-step) step 3).
- A ConfigMap or Secret change reaches a workspace only on restart; the init container builds the bundle at start.
- The installation token lasts one hour and is minted by hand until the minter of [Spec: Hermes drives Coder](https://github.com/jangroth/homekube/issues/115) lands.
- `git remote get-url` prints the rewritten URL with the placeholder; `.git/config` holds the plain one.
- The proxy doesn't log passthrough requests at info, so registry traffic shows only in its TLS issuer (`CN=Infisical Agent Vault Proxy`).
- The image has no Node.js, so npm isn't available yet; `NODE_EXTRA_CA_CERTS` and `NODE_USE_ENV_PROXY` are already set for when it is.

**1. After merge.** ArgoCD syncs the ConfigMap and NetworkPolicy. Mint a token ([GitHub App `homekube-agent`](#github-app-homekube-agent-and-agent-sandbox-human-step) step 5) and set it as `GH_TOKEN_AGENT_SANDBOX` ([Agent Vault for workspaces](#agent-vault-for-workspaces-human-step) Rotation). Check the template push landed ([Coder](#coder-human-step) step 3) and create a task workspace with a session token ([Agent Vault for workspaces](#agent-vault-for-workspaces-human-step) step 2).

**2. Checks** (`ws1` is a task workspace with a session token, as in [Agent Vault for workspaces](#agent-vault-for-workspaces-human-step) step 2):

```sh
# Clone, branch push, PR as the bot
coder ssh ws1 -- 'cd ~ && rm -rf agent-sandbox && git clone https://github.com/jangroth/agent-sandbox && cd agent-sandbox \
  && git switch -c check/agent-vault && date >check.txt && git add check.txt && git commit -qm "Agent Vault check" \
  && git push -u origin HEAD && gh pr create --fill && gh pr view --json author --jq .author.login'   # app/homekube-agent
gh pr view check/agent-vault -R jangroth/agent-sandbox --json commits --jq '.commits[].authors[].email'  # 359748373+homekube-agent[bot]@…

# Both GitHub services broker
kubectl -n agent-vault logs deploy/agent-vault-proxy --since=10m \
  | jq -r 'select(.accessBundle=="agent-sandbox" and .decision=="brokered") | .service' | sort -u  # github-api, github-git

# The default branch refuses the push
coder ssh ws1 -- 'cd ~/agent-sandbox && git push origin HEAD:main; echo exit=$?'                     # GH013 ruleset, exit=1

# Registries and release downloads through Agent Vault; in-cluster direct
coder ssh ws1 -- 'for u in https://registry.npmjs.org/left-pad https://pypi.org/simple/requests/; do
  curl -sv -o /dev/null -w "%{http_code}\n" $u 2>&1 | grep -E "issuer:|^[0-9]{3}$"; done'             # Infisical Agent Vault Proxy, 200 (each)
coder ssh ws1 -- 'curl -fsSL https://github.com/cli/cli/releases/download/v2.63.0/gh_2.63.0_checksums.txt | wc -l'  # > 0
coder ssh ws1 -- 'curl -s -o /dev/null -w "%{http_code}\n" http://aperture-egress.aperture-egress.svc/v1/models'  # 200

# No real token in the workspace (ghs_ is the installation-token prefix)
coder ssh ws1 -- "tr '\0' '\n' </proc/1/environ | grep -c ghs_; grep -rIl ghs_ ~ /tmp 2>/dev/null | wc -l"  # 0, 0
kubectl -n coder-workspaces logs -l com.coder.workspace.name=ws1 --tail=-1 | grep -c ghs_            # 0
```

Afterwards close the check PR and delete its branch: `gh pr close check/agent-vault -R jangroth/agent-sandbox --delete-branch`.

---

### Default-deny egress for workspaces (human step)

NetworkPolicy `coder-workspaces/workspaces-egress` (`coder-extras/networkpolicy-workspaces.yaml`) selects every pod in the namespace and allows egress only to:

| Destination | Pod port | For |
|-------------|----------|-----|
| `kube-system` kube-dns | 53 UDP/TCP | DNS |
| `coder` coderd | 8443 | agent download, agent connection, DERP relay for `coder ssh` and the web terminal |
| `agent-vault` proxy | 17323 | everything HTTPS outside the cluster (GitHub, registries) |
| `aperture-egress` | 8080 | OpenCode → Aperture |

Anything that skips the proxy fails, so Agent Vault is the only way out.

Things to know:

- Ports are container ports, not Service ports: Cilium's kube-proxy replacement translates Service and LB addresses before the policy check. That's also why coderd's access URL (LB VIP `192.168.86.248:443`) matches the coderd pod on 8443. If coderd's access URL or container port changes, update the policy.
- No direct peer-to-peer: STUN and direct WireGuard paths are blocked, so `coder ssh` and the web terminal always go through coderd's DERP relay.
- Tools that ignore `HTTPS_PROXY` fail at connect. That's intended: it surfaces them.
- No ingress rules: the agent dials out to coderd, so nothing has to reach a workspace.

**1. After merge.** ArgoCD syncs the policy into the `coder` Application's `coder-extras` source. It applies to running workspaces immediately, so they don't need a restart.

**2. Checks** (`ws1` is any running workspace):

```sh
# The earlier checks still pass: the Verify and Checks blocks of
# "Aperture egress Tailscale key", "OpenCode through the Aperture egress" and "GitHub from a workspace".
# Token refresh has no checks yet: it moved to the minter of homekube#115 (Hermes drives Coder).

# DNS and coder ssh (this command) work
coder ssh ws1 -- 'getent hosts github.com >/dev/null; echo dns=$?'                                     # dns=0
# UI: workspace → Terminal → `echo ok`                                                                # ok

# Direct egress fails
coder ssh ws1 -- 'curl --noproxy "*" -m 5 -s -o /dev/null -w "%{http_code}\n" https://github.com; echo exit=$?'   # 000, exit=28
coder ssh ws1 -- 'env -u HTTPS_PROXY -u https_proxy timeout 15 \
  git clone -q https://github.com/jangroth/agent-sandbox /tmp/direct; echo exit=$?'                  # exit=124
coder ssh ws1 -- 'curl -m 5 -sk -o /dev/null -w "%{http_code}\n" https://kubernetes.default.svc; echo exit=$?'  # 000, exit=28

# A debug workspace reaches Aperture but not GitHub
coder create dbg1 --template debug-workspace --use-parameter-defaults --yes
coder ssh dbg1 -- 'curl -s -o /dev/null -w "%{http_code}\n" http://aperture-egress.aperture-egress.svc/v1/models'  # 200
coder ssh dbg1 -- 'echo "HTTPS_PROXY=${HTTPS_PROXY:-unset}"; timeout 15 git ls-remote -q https://github.com/jangroth/agent-sandbox; echo exit=$?'  # unset, exit=124
coder delete dbg1 --yes
```

Revoking a session cuts a workspace off from GitHub, and with direct egress blocked there's no other way out. Each task workspace has its own session, so the check revokes only `ws1`'s: give it one as in [Agent Vault for workspaces](#agent-vault-for-workspaces-human-step) step 2, in the same shell, which leaves its ID in `$SID`.

```sh
export INFISICAL_DOMAIN=https://192.168.86.247
check() { coder ssh ws1 -- 'git ls-remote https://github.com/jangroth/agent-sandbox HEAD >/dev/null; echo exit=$?'; }
check                                                      # exit=0
infisical agent-vault sessions revoke "$SID"
check                                                      # exit=128 within one poll interval (60s)
unset -f check
```

#### Rollback

Undo homekube#89 (Spec: workspace egress) in this order, each step merged before the next, so workspaces never lose a path they still use:

1. **Egress policy**: delete `coder-extras/networkpolicy-workspaces.yaml`. Workspaces get direct egress again.
2. **Template**: drop the proxy, CA bundle, placeholders and OpenCode config from `applications/wave-03-apps/coder-template/main.tf`, merge (ArgoCD pushes it, [Coder](#coder-human-step) step 3) and `coder update` each workspace.
3. **Aperture egress and the workspace side of Agent Vault**: remove the `aperture-egress` Application, the `coder-workspaces` entry in `agent-vault/networkpolicy.yaml`, `coder-extras/agent-vault-ca-configmap.yaml` and the `agent-vault-session` InfisicalSecret in `coder-extras/infisicalsecrets.yaml`. Then delete the `coder-workspaces` bundle and session in Infisical.

---

### Renovate PAT (human step)

`.github/workflows/renovate.yml` needs a `RENOVATE_TOKEN` repo secret to open PRs — not creatable by automation.

1. GitHub → Settings → Developer settings → Fine-grained tokens → new token
2. Repository access: only this repo (`jangroth/homekube-apps`)
3. Permissions: **Contents** (read/write), **Pull requests** (read/write), **Issues** (read/write) for the Dependency Dashboard, **Workflows** (read/write) for the `github-actions` manager's updates
4. Add as repo secret `RENOVATE_TOKEN`: Settings → Secrets and variables → Actions

Trigger a run manually instead of waiting for the weekly cron (Monday 02:00 UTC; GitHub often starts it hours late):

```sh
gh workflow run renovate.yml --repo jangroth/homekube-apps
```

> Renovate's Dependency Dashboard issue is always created in this repo, not `jangroth/homekube` — Renovate has no option to target a different repo for it. Exception to the single-tracker convention: it's a bot-managed, self-rewriting status report, not a tracked task.

### Renovate automerge (human step)

`renovate.json` automerges a few low-risk updates, labelled `automerge`, through GitHub's native auto-merge. It's a repo setting `RENOVATE_TOKEN` can't change, so a repo admin turns it on:

1. Settings → General → Pull Requests → tick **Allow auto-merge**, or `gh api -X PATCH repos/jangroth/homekube-apps -F allow_auto_merge=true`
2. Check: `gh api repos/jangroth/homekube-apps --jq .allow_auto_merge` prints `true`

The `main` ruleset requires up-to-date branches, so when one run opens several automerge PRs only one merges; the rest merge after Renovate rebases them on its next run.

---

## Nightly routine

A Claude Code cloud routine ("homekube-apps - nightly todo", daily 16:00 UTC / 02:00 AEST) picks up one open tracker issue labelled `ready-for-agent` + `repo:homekube-apps` and opens a PR for review. Its config lives in the repo:

- `.claude/routines/nightly-todo.md` — the routine's instructions and settings, including the exact routine prompt, which points to this file and authorises the branch, commit, push and PR
- `.claude/routines/cloud-environment.md` — the cloud environment's settings: name, network allowlist, setup script
- `scripts/cloud/setup.sh` — the cloud environment's setup script; the environment's script only runs `bash /home/user/homekube-apps/scripts/cloud/setup.sh`

---

## Wave Structure

| Wave | Purpose |
|------|---------|
| `-1` (`wave-00-init`) | Foundation: secrets, TLS, node hygiene, load balancer, storage |
| `01` (`wave-01-apps`) | Observability: metrics, logs, dashboards |
| `02` | Identity & SSO |
| `03` (`wave-03-apps`) | Cluster dashboard; later: service mesh, backups |

---

## Adding an App

1. Create `applications/wave-NN-<name>/<app>.yaml` — ArgoCD `Application` manifest
2. Add the path to `applications/kustomization.yaml`
3. Commit and push — ArgoCD picks it up automatically
