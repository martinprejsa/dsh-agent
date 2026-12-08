# DSH harness on Kubernetes

A minimal, self-hosted [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)
(`dsh web`) deployment. Conversations and configuration live on a PersistentVolume;
the agent can spawn subagents out of the box, run containers through a
Docker-in-Docker sidecar, and read cluster state with a **read-only** ServiceAccount
(secrets excluded).

## Quick start (sample)

`samples/kubernetes.yaml` is a single, self-contained deployment (no Ingress):

```sh
docker build -t dsh-harness:latest .
minikube image load dsh-harness:latest          # or: kind load docker-image dsh-harness:latest
kubectl apply -f samples/kubernetes.yaml
kubectl -n harness port-forward svc/dsh 3080:80
# open http://localhost:3080 — the launch token is printed in the Pod logs
```

For a real cluster, push the image to a registry and update `image:` in the
sample, then expose it via `k8s/ingress.yaml`.

## Layout

| Path | Purpose |
|---|---|
| `Dockerfile` | DSH web image plus the `docker` and `kubectl` CLIs |
| `entrypoint.sh` | Seeds a fresh volume, then starts `dsh web` on the Pod IP |
| `profile/` | Pristine `web` profile seeded on first start |
| `k8s/` | Modular manifests: namespace, config, PVCs, Deployment, Service, Ingress |
| `samples/` | All-in-one `kubernetes.yaml` for a quick `kubectl apply` |
| `Implementation.md` | Full design and rationale |

## Build

```sh
docker build -t dsh-harness:latest .
```

Push it to your registry and set `spec.template.spec.containers[0].image` in
`k8s/deployment.yaml` accordingly.

On every push to `master`, `.github/workflows/publish.yaml` builds and pushes
`ghcr.io/<owner>/<repo>:latest` (plus `:sha-<commit>`). Point `image:` at that
reference to deploy CI-built images.

## Deploy

1. Edit `k8s/configmap.yaml` (`PUBLIC_URL`, `TRUSTED_HOST`) and `k8s/ingress.yaml`
   (`host`, TLS secret) for your domain.
2. Apply (the namespace first, then everything in it):

```sh
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/
```

3. Open `https://<your-host>/`. The first request exchanges the launch token that
   `dsh web` prints in its logs for a session cookie.

For a quick local check without Ingress:

```sh
kubectl -n harness port-forward svc/dsh 3080:80
```

## Persistence

`$DSH_HOME` (`/data/dsh`) holds sessions, workspaces, profiles, and credentials;
`/workspace` holds the files the agent edits. Both are `ReadWriteOnce` PVCs. A
restart reschedules onto the same volume and resumes where it left off.

**Keep `replicas: 1`.** DSH session storage uses a single-writer file lease, so two
Pods on one volume would race.

## Configuration

Settings changed in the Web UI (providers, models, plugins, sandbox mode) are
written under `$DSH_HOME` and survive restarts. To preconfigure a fresh install,
edit `profile/` before building, or set model keys through the `dsh-secrets`
Secret (or the UI).

## Spawning containers

The Pod runs a `docker:27-dind` sidecar. Both containers share the Pod network
namespace, so the app reaches the daemon at `tcp://127.0.0.1:2375` and the agent
just uses the `docker` CLI through its bash tool:

```sh
docker run --rm alpine:3.20 sh -c 'echo hello from $(hostname)'
docker build -t myapp . && docker run --rm myapp
```

Two properties make this safer than teaching the agent to create Kubernetes
objects:

- **The daemon only knows its own filesystem.** Container layers live on an
  `emptyDir` (`docker-storage`), not a PVC. A container the agent spawns sees
  that scratch space and the image — not `/data`, `/workspace`, or the node.
- **No write path to the cluster.** The dind sidecar has no cluster identity,
  and the `dsh` ServiceAccount used for reading (below) grants only
  `get`/`list`/`watch`, so the agent cannot create Pods/Jobs, mount PVCs, or
  read Secrets.

The tradeoff is that the sidecar is `privileged: true`, so the namespace enforces
`pod-security.kubernetes.io/enforce: privileged`. Treat the whole Pod as a
high-trust unit and keep it out of shared namespaces.

Details:

- TCP is deliberate. DSH's sandbox governs filesystem effects, so a
  `/var/run/docker.sock` mount would be denied under `workspace-write`; a TCP
  endpoint is not a filesystem object, so container spawning keeps working with
  the sandbox on.
- `DOCKER_CONFIG=/workspace/.docker` keeps the CLI's own state inside the
  writable root.
- The entrypoint waits up to 30 s for the daemon and then starts anyway, so a
  slow sidecar never blocks the GUI.
- To let spawned containers see project files, add a `workspace` volumeMount to
  the `dind` container (path `/workspace`). Leave `/data` unmounted — that is
  where credentials and sessions live.
- Local dev: `docker compose up --build` starts the same pair.

## Reading cluster state

The Pod runs with the `dsh` ServiceAccount, whose `dsh-reader` ClusterRole grants
only `get`/`list`/`watch` on non-secret resources. The entrypoint writes an
in-cluster kubeconfig (referencing the mounted token file, never copying it), so
`kubectl` works out of the box:

```sh
kubectl get pods -A
kubectl get nodes,deployments,services
kubectl describe pod <name>
```

Deliberately excluded from the role — `k8s/rbac.yaml` documents each:

- `secrets` (the requirement)
- `pods/exec`, `pods/attach`, `pods/portforward` (write/attach, not "state")
- `serviceaccounts/token` (minting tokens is escalation)
- `pods/log` (logs routinely leak secrets — opt in if you need them)

Because the agent's bash tool can read the mounted token and call the API
directly, **these verbs are the security boundary**, not any wrapper. Nothing in
the role can create, patch, or delete. Note that ConfigMaps are readable (they
are part of state, but can contain plaintext secrets) — keep sensitive values in
`Secret` objects, which the agent cannot read.

## Notes

- Subagents (`subagent`, `subagent_fork`, `workflow`) are native to DSH and need
  no extra setup.
- Multi-user is not built in; see `Implementation.md` §10 for the
  instance-per-user pattern.
