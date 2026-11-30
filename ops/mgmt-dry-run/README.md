# Management server-side dry-run

Pull requests run an advisory job that renders the management Helm applications the same way `ops/check.rb` and Argo do, joins Cloudflare WARP, and asks the management API at `https://10.0.10.83:6443` to admit those objects with `kubectl diff --server-side` and `kubectl apply --server-side --dry-run=server`. Secret documents are removed before kubectl runs. The job does not block merges (`continue-on-error: true`). Do not add it as a required status check.

The job skips with a notice when the `mgmt-dry-run` environment is missing its secrets. Fork pull requests never receive those secrets. This repository does not create the environment or the secrets.

## Why this Kubernetes accepts the policy

ValidatingAdmissionPolicy is generally available in Kubernetes 1.30. This repo already renders with `--kube-version 1.36.5`, and [monitoring delivery](../../infrastructure/configuration/monitoring/README.md) records the live management nodes as Talos v1.14.2 / Kubernetes v1.36.5 on 2026-11-11. `operator-access` already ships `box-reader-token-binding` and `vault-provider` already ships `workload-pki-retention`. Confirm the live API before relying on the new policy:

```bash
kubectl --kubeconfig ~/.kube/config-mgmt version
kubectl --kubeconfig ~/.kube/config-mgmt api-resources | grep validatingadmissionpolicies
```

The server version must be at least 1.30 and both `validatingadmissionpolicies` and `validatingadmissionpolicybindings` must be listed.

## Identity

`ci-dry-run` is a ServiceAccount in `operator-access`. Its ClusterRole can `get`, `create`, and `patch` only the kinds the management render produces, which is what server-side dry-run authorizes. It cannot read Secrets, create tokens, exec, or delete. `ci-dry-run-only` denies any mutating request from that ServiceAccount when `request.dryRun != true`, including subresources. `ci-dry-run-token-binding` requires every token for this account to bind to the Secret `ci-dry-run-anchor` and to expire within 7 days (604800 seconds).

Seven days is the cap because this account cannot renew itself. `box-reader` uses 24 hours only because the ops box runs `renew.sh` every 6 hours. A 24 hour CI token would die in the GitHub secret with nobody to replace it. Deleting `ci-dry-run-anchor` still revokes the token immediately. The apiserver's usual maximum is a year; 7 days is inside that, and admission rejects anything longer.

Do not put a token in git. Mint it only after Argo has applied the policy.

## One-time setup

1. Merge the change and wait until Argo has synced `operator-access` from `main`. Prune and delete stay off, so a later revert does not remove these objects by itself.
2. Create the GitHub environment `mgmt-dry-run` in the repository settings before you store secrets. Allow all branches. Do not add required reviewers or a wait timer. This job is not a deployment gate. If the environment is limited to protected branches, pull requests from other branches never receive the secrets. A pull request that runs first may cause GitHub to create an empty environment; that environment is still not configured until you add the secrets below.
3. On that environment, set the variable `CLOUDFLARE_TEAM_NAME` to the same Zero Trust team name Terraform uses.
4. Add the existing `gha-warp` Access service token as environment secrets `CF_WARP_CLIENT_ID` and `CF_WARP_CLIENT_SECRET`. Do not create a new Cloudflare token. The same token must still be allowed to enroll a second device while Terraform's plan job holds one.
5. Confirm the live preconditions in the pull request, then mint a token and store it. Export the API CA the same way as the ops box. Both commands read the admin kubeconfig and write only to the environment, not to git.

```bash
umask 077
kubectl --kubeconfig ~/.kube/config-mgmt create token ci-dry-run \
  -n operator-access \
  --duration=168h \
  --bound-object-kind=Secret \
  --bound-object-name=ci-dry-run-anchor
```

```bash
kubectl --kubeconfig ~/.kube/config-mgmt config view --raw --minify \
  -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
  | base64 -d
```

6. Store the token as `MGMT_DRY_RUN_TOKEN` and the PEM as `MGMT_API_CA`. Paste the PEM with its line breaks. The token is one line.
7. Prove the fence before depending on the job. Write the token and CA under a mode `700` directory and point a throwaway kubeconfig at them (`ops/mgmt-dry-run/kubeconfig.tmpl` is the same shape). The dry-run must succeed and the live apply must be denied. `kubectl auth can-i` only shows RBAC, which allows `create`, so it does not prove the policy. If the live apply is not denied, delete `operator-access/ci-dry-run-probe` and do not store the token.

```bash
dir=$(mktemp -d)
chmod 700 "$dir"
install -m 600 /dev/stdin "$dir/token" <<'EOF'
paste-the-token-here
EOF
install -m 600 /dev/stdin "$dir/ca.crt" <<'EOF'
paste-the-ca-pem-here
EOF
sed "s#@DIR@#${dir}#g" ops/mgmt-dry-run/kubeconfig.tmpl > "$dir/config"
chmod 600 "$dir/config"
kubectl --kubeconfig "$dir/config" apply --dry-run=server -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: ci-dry-run-probe
  namespace: operator-access
data:
  probe: "1"
EOF
kubectl --kubeconfig "$dir/config" apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: ci-dry-run-probe
  namespace: operator-access
data:
  probe: "1"
EOF
rm -rf "$dir"
```

The second command must fail with `ci-dry-run-only`.

8. Re-mint within 7 days, or sooner after you delete the anchor. Update `MGMT_DRY_RUN_TOKEN` in the environment. The job reports an authentication failure when the token is expired. That failure stays advisory.

## What the job runs

Same-repo pull requests render every management Application except `crossplane-authentik`, whose source is the crossplane repository. They then enroll WARP, probe `10.0.10.83:6443`, and dry-run each chart in sync-wave order. The field manager is `argocd-controller`, and both commands pass `--force-conflicts`. Argo CD v3.5.3 sets that flag for every server-side apply, so webhook `caBundle` values and ProviderConfig headers that stay owned by their controllers do not fail the advisory run. Results go to the job summary. Each chart has a 90 second kubectl timeout. The job timeout is 10 minutes.

## Rollback

1. Revert the workflow so later pull requests stop joining WARP.
2. Delete the Secret `operator-access/ci-dry-run-anchor`. Tokens bound to it stop working. Argo may recreate an empty Secret; the new object has a new UID, so the previous token stays invalid.
3. Remove `MGMT_DRY_RUN_TOKEN`, `MGMT_API_CA`, and the WARP secrets from the `mgmt-dry-run` environment.
4. Argo prune and delete are disabled, so reverting Git leaves the ServiceAccount, ClusterRole, binding, and policies in the cluster. Delete `ci-dry-run`, `ci-dry-run-anchor`, the ClusterRole and ClusterRoleBinding of the same name, and the policies `ci-dry-run-only` and `ci-dry-run-token-binding` with their bindings.
5. If a run was cancelled, revoke the leftover device in Zero Trust → My Team → Devices.

## Live preconditions

Read these before storing the token. Do not change the cluster to satisfy them from CI.

- Kubernetes is at least 1.30 and ValidatingAdmissionPolicy is served. Repo evidence is Kubernetes v1.36.5 (`ops/check.rb` renders with that version; monitoring notes the same version on 2026-11-11). The read-only check is `kubectl version` and `kubectl api-resources`.
- The existing `gha-warp` service token can enroll a second concurrent device. Terraform plan may already hold one.
- WARP routes `10.0.10.83` through the `us-main` tunnel, the same `warp_routes` path Terraform uses for the home VLANs.
- The WARP MTU fix in ThriftyStack/ansible is still pending. Until it is applied, the tunnel can stall and this job can hit its timeout. That failure is advisory.
