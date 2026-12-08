# DSH harness on Kubernetes

A minimal, self-hosted [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)
(`dsh web`) deployment. Conversations and configuration live on a PersistentVolume;
the agent can spawn subagents out of the box and run container images as ephemeral
Kubernetes Jobs via the included `kube_run` tool.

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
| `Dockerfile` | DSH web image plus the `kube_run` bundle |
| `entrypoint.sh` | Seeds a fresh volume, then starts `dsh web` on the Pod IP |
| `profile/` | Pristine `web` profile seeded on first start |
| `plugins/kube-tool/` | `kube_run` tool (no runtime dependencies) |
| `k8s/` | Modular manifests: namespace, config, PVCs, RBAC, Deployment, Service, Ingress |
| `samples/` | All-in-one `kubernetes.yaml` for a quick `kubectl apply` |
| `Implementation.md` | Full design and rationale |

## Build

```sh
docker build -t dsh-harness:latest .
```

Push it to your registry and set `spec.template.spec.containers[0].image` in
`k8s/deployment.yaml` accordingly.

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

## Spawning containers: `kube_run`

The `kube_run` tool creates a Kubernetes Job from any image in the `harness`
namespace, waits for it, returns its logs and exit code, then deletes it:

```
kube_run(image="alpine:3.20", command=["sh","-c","echo hello from $(hostname)"])
```

It is backed by the `dsh` ServiceAccount's scoped Role in `k8s/rbac.yaml`
(create/watch/delete Jobs, read Pod logs). No Docker daemon, no privileged Pod.

## Notes

- Subagents (`subagent`, `subagent_fork`, `workflow`) are native to DSH and need
  no extra setup.
- Multi-user is not built in; see `Implementation.md` §10 for the
  instance-per-user pattern.
