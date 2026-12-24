# Clio on the GEWIS cluster

This directory holds the Kubernetes manifests for running the Docker image
([WillSmiff/clio](https://github.com/WillSmiff/clio), `docker/`) in the
namespace `clio-prod` of the GEWIS Talos cluster. Flux deploys it from
`GEWIS/k8s-apps` (`CBC/clio/`).

| File | What it is |
| --- | --- |
| `deployment.yaml` | One Teams for Linux pod with Clio as its call hook |
| `pvc.yaml` | The Longhorn volume holding the Teams sign-in session |
| `novnc.yaml` | noVNC at `clio.gewis.nl`, behind a Keycloak login |
| `secret.template.yaml` | The secret to fill in and seal; never committed filled in |
| `sealed-secret.yaml` | The sealed secret; you generate this, see below |
| `kustomization.yaml` | Bundles the above |

## 1. Publish the image

`.github/workflows/image.yml` builds `docker/Dockerfile` and pushes it to
`ghcr.io/willsmiff/clio`. A push to `main` publishes `main` and `sha-<commit>`;
a version tag publishes the version, which is what the cluster runs:

```sh
git tag v0.1.0
git push origin v0.1.0
```

Then, once, make the package public on GitHub (your profile → Packages →
`clio` → Package settings → Change visibility), so the cluster can pull it
without a pull secret.

To release a new version later: tag it, then change the `image:` tag in
`deployment.yaml` to match. Flux rolls it out within a minute of that commit.

## 2. Seal the secrets

Requires `kubeseal`. It only needs the cluster's public certificate, not
cluster access.

```sh
cp secret.template.yaml secret.yaml       # gitignored
# fill in aurora_api_key (vnc_password is unused while VNC_NO_PASSWORD=1)
export SEALED_SECRETS_CERT="https://sealed-secrets.gewis.nl/v1/cert.pem"
kubeseal -n clio-prod -f secret.yaml -o yaml > sealed-secret.yaml
rm secret.yaml
```

Commit `sealed-secret.yaml`. It is bound to the namespace `clio-prod` and the
name `clio-secrets`, and only the cluster can decrypt it. Re-run this to
change either value.

## Flux wiring

`GEWIS/k8s-apps` (`CBC/clio/`) points a Flux `GitRepository` at
`GEWIS/cbc-deployments` and a Flux `Kustomization` at `./clio`, with
`targetNamespace: clio-prod`. The `app-namespace` component adds the
ServiceAccount, RBAC, quota and limit range.

## Signing in to Teams, once

Open <https://clio.gewis.nl>, log in with your GEWIS account, and sign in to
Teams in the window that opens, including MFA. The bare address redirects to
the noVNC viewer, which connects by itself. The session lives on the
`teams-session` volume, so it survives pod restarts and new image versions.
`clio.gewis.nl` points at router02, which only answers from inside TU/e.

The Keycloak login is noVNC's only lock: `deployment.yaml` sets
`VNC_NO_PASSWORD=1`, so there is no separate VNC password. It only lets in the
groups listed under `AssertClaims` in `novnc.yaml`; change that list to change
who can reach the Teams window. The NetworkPolicy in the same file admits only
Traefik to port 6080, so no other pod in the cluster can skip the login.

### What `novnc.yaml` needs from GEWIS/infra

The route uses its own Keycloak client, `clio-prod`, which only exists once
`GEWIS/infra` declares it and the CBC has run `tofu apply`. Add to
`forward_auth_clients` in `terraform/50_keycloak-config/locals.tf`:

```hcl
clio-prod = {
  namespace     = "clio-prod"
  redirect_uris = ["https://clio.gewis.nl/oidc/callback"]
}
```

Until then `oidc-secret` stays empty, and `clio.gewis.nl` answers with an error
instead of a login page. Teams and Clio themselves are unaffected.

Without the route, a cluster admin can still reach noVNC directly:

```sh
kubectl -n clio-prod port-forward deploy/clio 6080:6080
```

and open <http://localhost:6080/vnc.html>. This needs no password either, so
keep port-forward rights to cluster admins.

## Checking it

```sh
kubectl -n clio-prod get pods
kubectl -n clio-prod exec deploy/clio -- tail -f /var/log/clio/calls.log /var/log/clio/clio.log
```

`clio.log` warns once at each call that the key file is group-readable. That
comes from `fsGroup`, which the volume needs; the group is clio's own, so it
is harmless.

A signed-out pod looks exactly like one nobody calls. Check the noVNC view now
and then and sign in again when Teams asks.
