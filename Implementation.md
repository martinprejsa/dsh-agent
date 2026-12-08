# DeepSeek Harness on Kubernetes — Implementation Plan

> Target: deploy a self-hosted **DeepSeek Harness (DSH)** `web` profile into Kubernetes with
> durable conversations, persistent configuration, on-demand container spawning, and subagent
> fan-out. This document is the design/implementation plan. DSH version verified against this
> checkout: **0.2.2-rc.5** (`/usr/local/lib/node_modules/@deepseek-ai/dsh`).

---

## 1. Requirements (restated)

1. **Persist conversations** across Pod restarts/rescheduling.
2. **Be configurable, and persist config changes** (model providers, plugins, settings survive restarts).
3. **Spawn Docker containers** on demand (the agent runs containers as part of its work).
4. **Spawn subagents** (parallel/child agent sessions).
5. **Bonus**: document other capabilities the agent can be given.

The key finding from the DSH source/docs: **items 1, 2 and 4 are already native to DSH** — they
need Kubernetes plumbing, not new code. Item 3 (containers) is the only one that needs a design
decision, because DSH ships no native "docker" tool (verified: `docs/` has no docker tool; the only
hit is the unrelated `is-docker` npm dependency).

**Decision (implemented, §6):** the agent drives a Docker CLI backed by a privileged `dind`
sidecar in the same Pod — so container *execution* is bounded by the Pod, not by RBAC, and
"mount a volume" is not expressible. For *reading* cluster state it holds a strictly read-only
ServiceAccount (`get`/`list`/`watch`, secrets excluded — §7.5).

---

## 2. DSH facts that shape the design

These were verified against the installed DSH 0.2.2-rc.5 (paths below are relative to the install root).

### 2.1 Where DSH persists state (on disk)

Observed on the running install at `$DSH_HOME` (default `/home/node/.dsh`, or wherever `$DSH_HOME` points):

```
$DSH_HOME/
├── .anonymous-user-id          # anonymous local identity
├── .credentials.yaml           # stored secrets (model API keys etc.)
├── profiles/
│   └── web/
│       ├── package.json        # profile manifest: dsh.profile.bundles (ordered bundle list)
│       ├── cordis.yml          # composed tree cache
│       ├── cordis.patch.yml    # the USER'S OWN patch layer (config overrides live here)
│       └── pnpm-workspace.yaml
├── sessions/                   # append-only session event logs (JSONL backend)
│   └── --workspace--/          # keyed by the session cwd (the workspace dir)
│       └── session-<uuid>/
│           ├── session.v4.jsonl.zstd   # checksummed Zstandard-framed JSONL log
│           └── session.lock            # cross-process single-writer file lease
└── storages/                   # domain KV storage (everything that is NOT a session log)
    ├── workspace.json          # workspace registry (id, path, sessionIds, pinned/archived)
    └── session_projcache/      # derived projection cache (DISPOSABLE — do not backup)
```

Sources: `docs/subsystems/persistence.md` (JSONL backend, `session.v4.jsonl.zstd`, `session.lock`
single-writer lease), `docs/subsystems/storage.md` (storage hub + `json`/`sqlite` backends),
`docs/subsystems/workspace.md` (workspace registry over domain storage), plus the observed tree above.

**Consequences for Kubernetes:**

- Conversations = the per-session `session.v4.jsonl.zstd` files **plus** the workspace registry
  (`storages/workspace.json`) that indexes them. Both live under `$DSH_HOME`.
- Config = `profiles/web/package.json` (bundle list) + `profiles/web/cordis.patch.yml` (overrides) +
  `$DSH_HOME/cordis.patch.yml` (home patch) + `.credentials.yaml` (secrets).
- ⇒ **The single, simple persistence rule: put all of `$DSH_HOME` on one PersistentVolume.**
  Persist the workspace *directory* (where the agent's file tools and shells operate) on the same or
  a second volume.
- The projection cache (`storages/session_projcache`) is derived; safe to lose, and safe to keep on
  the same volume.
- Persistence is **file-lease / single-writer** based (`SessionAlreadyOwnedError`, `session.lock`),
  not multi-writer. ⇒ **one replica.** See §7.

### 2.2 How configuration works and persists

DSH is composed from an ordered stack of patch layers (README §Profiles):

1. each bundle patch in `dsh.profile.bundles` order,
2. the profile's `cordis.patch.yml`,
3. the home-level `$DSH_HOME/cordis.patch.yml`,
4. `--patch` overlays.

The user's own overrides live in the patch YAML files, which **survive upgrades** (the shipped
bundles are never edited in place). A plugin that changes its own config at runtime writes through
the **config editor** (`ctx.get('configEditor')` → `editor.edit(entry, …)`), which serializes with
the profile write lock; secrets go to `ctx.credentials` (→ `.credentials.yaml`), never into config.
See `references/configuration.md` in the `dsh-doc` skill and `docs/subsystems/credentials.md`.

**Consequences:** as long as `$DSH_HOME` is on a volume, any config change made in the Web UI (provider
keys, model routes, plugin installs, sandbox mode, etc.) is durably persisted and survives restarts.
Plugin *installation* additionally writes into `profiles/web/node_modules` and `package.json`
(`dsh plugin` / Plugin Manager forwards to pnpm) — also inside `$DSH_HOME`, so the volume covers it.
A heavier `node_modules` inside a PVC is fine; prefer installing plugins into the image or an
init/migration step when you want reproducible rebuilds.

### 2.3 No native Docker tool — the bash tool is the base

DSH's model-facing execution primitive is the **bash tool** (`@deepseek-ai/dsh-tool-bash`), layered as:

```
tool-bash → ctx.shell (dsh-shell) → ctx.subprocess (local provider) → [optional ctx.sandbox (bwrap/Landlock)]
```

(`docs/subsystems/shell.md`, `docs/subsystems/subprocess.md`, `docs/subsystems/sandbox.md`.)

There is **no** built-in `docker`, `kubectl`, or `container` tool. If the image has a `docker` CLI
and it can reach a daemon socket, the agent can already run `docker run …` through the bash tool.
The design work is deciding *which* container backend to expose and *how* to let the sandbox reach it.

**Critical sandbox caveat.** DSH confines bash with a file-effect policy only (`read-only` /
`workspace-write` / `danger-full-access`); it governs **filesystem** effects, not network. A
`docker` CLI talks to the daemon over `/var/run/docker.sock` — a **filesystem** object. Under
`workspace-write`, writes outside the workspace root are denied, so the socket (and the CLI's own
`~/.docker`) would be blocked by bwrap/Landlock. Options:

- run container-spawning tool calls under `danger-full-access` (the agent already requests this for
  approved wide operations), or
- grant the socket directory (and `~/.docker`) as **additional writable roots**
  (`ctx.sandboxPolicy.registerWritableRoot`, `docs/subsystems/sandbox.md` §per-call policy), or
- talk to the daemon over **TCP** (`tcp://dind:2375`) so no socket file is involved (still needs the
  network leg, which the sandbox does not restrict).

The implemented design takes the **TCP-to-a-sidecar** path (§6): a `dind` sidecar listening on
`tcp://127.0.0.1:2375`, so no socket file ever enters the sandbox policy and `workspace-write`
stays on.

### 2.4 Subagents are native

DSH has a first-class subagent subsystem (`ctx.subagents`, `docs/subsystems/subagent.md`):

- **In-process providers**: `spawn` (continuable local child with its own durable Session),
  `fork` (inherits the parent's completed-turn prefix).
- **External providers**: `acp`, `codex`, `claude-code`, `dsh-sdk` (a child runtime as a separate process).
- Model-facing tools already shipped in the `web` profile: `subagent`, `subagent_fork`, `workflow`
  (fan-out across many children), plus `list_agents` / `send_message` for steering.
- Children are **durable** (persisted Sessions, `origin: 'subagent'`, `delegationDepth`), so they
  survive restarts and can be resumed; depth caps (`maxDepth`) bound recursion.

**Consequences:** subagents need no new code — they work out of the box in `web`. The Kubernetes
plan must merely give them enough resources and the same persistent `$DSH_HOME` so child sessions
persist. (External providers like `claude-code`/`codex`/`acp` only make sense if those runtimes are
installed in the image — optional, §9.)

### 2.5 Web serving and networking

- `dsh web` serves the GUI on a **loopback** port by default (**3080**).
- It accepts `--host` (one concrete address), `--port`, `--public-url`, `--trusted-host`,
  `--tls-cert`/`--tls-key`.
- **No wildcard bind**: the unspecified address is rejected at load. For a Pod, bind the **Pod IP**
  (`hostname -i`) and let a Service route to it (`docs/subsystems/web-server.md`).
- Behind a reverse proxy/Ingress: the proxy must preserve the `Host`, strip the mount prefix,
  forward WebSocket `Upgrade`/`Connection`, rewrite cookie `Path`/`Secure`, and redirect the bare
  mount (`docs/user/guide/public-deployments.md`).

---

## 3. Architecture

```
                        ┌──────────────────────────────────────────────┐
                        │              Cluster / Namespace             │
                        │                                              │
  Browser ──HTTPS──►  Ingress ──►  Service (3080) ──►  Deployment      │
   (reverse proxy: TLS,   │              │             replicas: 1     │
    Host, path strip,     │              │             ┌─────────────┐ │
    WebSocket)            │              │             │  dsh web    │ │
                          │              │             │  --host <pod-ip> │
                          │              │             │  --public-url …  │
                          │              │             │  --trusted-host …│
                          │              │             └──────┬──────┘ │
                          │              │                    │        │
                          │         ┌────▼────────────────────▼────┐   │
                          │         │ PVC (RWO): $DSH_HOME + /workspace │
                          │         └──────────────────────────────┘   │
                          │                                              │
                          │  ┌──────────────────────┐                 │
                          │  │ dind sidecar          │◄── docker CLI    │
                          │  │ (privileged)          │    over TCP      │
                          │  └──────────────────────┘                 │
                          └──────────────────────────────────────────────┘
```

Container spawning uses a `docker:dind` **sidecar** in the same Pod (§6). The Pod carries no
ServiceAccount token, so the agent has no path to the Kubernetes API and cannot create
Pods/Jobs, mount a PVC or `hostPath`, or read Secrets.

---

## 4. Repository / project structure

Keep this as a normal Git repo (Helm chart + Dockerfile + optional plugin bundle).

```
harness/
├── Implementation.md            # this document
├── README.md                    # quickstart + how to build/deploy
├── Dockerfile                   # DSH web image + docker CLI
├── .dockerignore
├── entrypoint.sh                # seed default workspace + compute pod-ip --host, then exec dsh web
├── compose.yaml                 # local dev: harness + dind
│
├── k8s/                         # plain manifests (gitops-friendly)
│   ├── namespace.yaml           # + privileged Pod Security Standard label (dind)
│   ├── configmap.yaml           # non-secret env: public URL, trusted host, etc.
│   ├── secret.yaml              # model API keys / TLS material (kubectl seal / SOPS / ExternalSecrets)
│   ├── pvc.yaml                 # ReadWriteOnce volumes for $DSH_HOME + workspace
│   ├── deployment.yaml          # replicas:1, app + dind, probes, securityContext
│   ├── service.yaml
│   └── ingress.yaml
│
├── profile/                     # pristine `web` profile seeded on a fresh volume
└── samples/                     # all-in-one kubernetes.yaml for a quick apply
```

Implemented layout: `Dockerfile`, `entrypoint.sh` (seeds `$DSH_HOME` only when absent, waits
briefly for the sidecar, generates the in-cluster kubeconfig, binds the Pod IP), `profile/`
(pristine `web` profile), `k8s/` manifests, and `samples/kubernetes.yaml`. There is **no custom
tool plugin**: execution is the `docker` CLI talking to the sidecar, and observation is plain
`kubectl` against the read-only ServiceAccount. Seeding is idempotent — the profile and
`storages/workspace.json` are written only when missing, so restarts never overwrite
conversations or configuration.

---

## 5. Container image

Base the image on the existing prototype, trimmed to what the Web profile needs.

```dockerfile
# syntax=docker/dockerfile:1
ARG NODE_TAG=24-bookworm
FROM node:${NODE_TAG}

ARG DSH_VERSION=0.2.2-rc.5

# --- system deps -----------------------------------------------------------
# git + curl for the agent's common tooling; ca-certificates for the model APIs.
# bubblewrap is the Linux sandbox runner (read-only / workspace-write confinement).
RUN apt-get update && apt-get install -y --no-install-recommends \
      git curl ca-certificates \
      bubblewrap procps ripgrep \
    && rm -rf /var/lib/apt/lists/*

# --- docker CLI (client only) ------------------------------------------------
# The daemon lives in the dind sidecar; this image never runs or needs one.
RUN install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
 && chmod a+r /etc/apt/keyrings/docker.asc \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable" \
      > /etc/apt/sources.list.d/docker.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends docker-ce-cli docker-compose-plugin \
 && rm -rf /var/lib/apt/lists/*

# --- dsh -------------------------------------------------------------------
# pnpm because `dsh plugin` and profile init forward to it.
RUN npm install -g --no-fund --no-audit \
      "@deepseek-ai/dsh@${DSH_VERSION}" pnpm \
    && npm cache clean --force

# --- durable state -----------------------------------------------------------
# $DSH_HOME and the workspace root are mounted from PVCs at runtime.
ENV DSH_HOME=/data/dsh \
    DSH_WORKSPACE_HOME=/data/dsh \
    DOCKER_HOST=tcp://127.0.0.1:2375 \
    DOCKER_CONFIG=/workspace/.docker
RUN mkdir -p /workspace /data && chown -R node:node /workspace /data
WORKDIR /workspace

# --- entrypoint --------------------------------------------------------------
COPY entrypoint.sh /usr/local/bin/dsh-entrypoint
RUN chmod +x /usr/local/bin/dsh-entrypoint

USER root
ENTRYPOINT ["/usr/local/bin/dsh-entrypoint"]
```

`entrypoint.sh` responsibilities:

1. Seed `$DSH_HOME/profiles/web` from the image **only if** absent.
2. Seed `/workspace` as the default Workspace **only if** `$DSH_HOME/storages/workspace.json` is
   absent (idempotent — never overwrite an existing registry).
3. Create `/workspace/.docker` so the Docker CLI's own config stays inside the writable root
   (`$HOME` is outside it and `workspace-write` denies it).
4. Wait up to 30 s for the dind sidecar (`docker version`), then start anyway: a slow sidecar
   must never block the GUI.
5. Bind one concrete address, because DSH rejects the wildcard: the Pod IP from the downward API,
   else the first non-loopback IPv4.
6. `exec dsh web --host "$HOST" --port 3080 --public-url "${PUBLIC_URL}" --trusted-host "${TRUSTED_HOST}"`.

Runs as **root** (`USER root`, uid 0) so the harness can write volumes and drive the bubblewrap
sandbox without ownership friction. The namespace must therefore enforce `privileged` rather than
`baseline` or `restricted` — the dind sidecar requires it regardless (§6).

### Image size / rebuild strategy

- `@deepseek-ai/dsh` is a large tarball (~thousands of files under `lib/`, `src/`, `docs/`); bake it
  into the image for reproducible deploys.
- Install **plugins** two ways, pick one:
  - **In-image** (recommended for reproducibility): a build step that runs `dsh plugin --profile web add …`
    into `$DSH_HOME`, then copy the populated `profiles/web` into the image; OR
  - **At runtime** via the Web UI/Plugin Manager (persists into the PVC, survives restarts, but makes
    images less reproducible).

---

## 6. Spawning containers — the decision

DSH has no docker tool, so "spawn containers" reduces to "give the bash tool a container backend" or
"add a custom tool". The deciding constraint is not convenience but **what the agent can touch once
it misbehaves**: a runtime inside the Pod can only see the Pod, whereas a Kubernetes API credential
reaches everything the ServiceAccount is allowed to reference. The options:

| # | Option | How it works | K8s fit / security | Verdict |
|---|---|---|---|---|
| A | **Kubernetes-native tool** (custom plugin) | A `kube` tool calls the K8s API (in-cluster ServiceAccount) to create ephemeral Pods/Jobs with the desired image; streams logs; deletes on completion. | Most idiomatic. No privileged Pod, no Docker daemon, least-privilege RBAC on a scoped namespace. Survives on containerd/CRI-O clusters. | **Rejected** — the SA can mount PVCs; see §6.1 |
| B | **`docker:dind` sidecar** | Second container runs the Docker daemon; app talks `tcp://127.0.0.1:2375` (share the Pod network) or a socket via `emptyDir`. | Works on any cluster, but the dind container is **privileged**; often blocked by Pod Security Standards / admission. Adds a kernel-runtime dependency. | **Implemented** — needs `privileged: true` |
| C | **Mount host `/var/run/docker.sock`** | App uses the node's Docker daemon directly. | Rarely available on managed k8s (GKE/EKS/AKS use containerd/CRI-O); mounting the node socket is a huge privilege escalation. | Avoid in shared clusters |
| D | **Rootless Podman/Buildah** | Replace docker CLI with rootless container tools in the same image. | No daemon, no privileged needed for many cases; heavier image; some tooling still expects docker. | Rejected here — see §6.3 |
| E | **Kaniko / BuildKit (build only)** | Build images only (no `run`). | Great for CI-style image builds; does **not** satisfy "spawn/run containers". | Complement, not substitute |

### 6.1 Why (A) fails — the Job template *is* the permission

`create` on `jobs` is indistinguishable from `create` on `pods`, because the Job's `spec.template`
comes from the caller. With it the agent can:

- mount any PVC in the namespace (`persistentVolumeClaim`) — including the volume holding
  `.credentials.yaml` and every session log;
- mount a node path (`hostPath`), or set `hostNetwork` / `hostPID`;
- read any Secret as an environment variable (`env.valueFrom.secretKeyRef`);
- run `privileged`, or point `serviceAccountName` at a more powerful identity.

Nothing in the tool's own manifest helps. The ServiceAccount token is a file the bash tool can
read, and `curl` reaches the API server directly, so a well-behaved `kube_run` tool is not a
security boundary — **the token is the permission, not the tool.** Tightening RBAC cannot fix this,
because the verbs needed to run a Job are the verbs needed to create an arbitrary Pod. The only
sound answers are an admission policy that allow-lists the pod spec, or moving the runtime inside
the Pod. This document takes the second for *execution*, and grants the cluster a separate,
read-only identity for *observation* only (§7.5).

### 6.2 The implemented design: a dind sidecar

The Pod runs a `docker:27-dind` container beside the app. Both share the Pod network namespace, so
the app reaches the daemon at `tcp://127.0.0.1:2375` and the agent drives plain `docker run`,
`docker build`, and `docker compose` through its bash tool.

The containment argument is that the daemon's filesystem **is** the boundary: `docker run -v /data:/x`
resolves `/data` inside the `dind` container, which mounts nothing but its own `emptyDir`. The PVCs,
`$DSH_HOME`, and the node are not in its view. That is a stronger guarantee against volume mounting
than admission policy, because there is no spec field left to police.

```yaml
# k8s/deployment.yaml (excerpt)
      serviceAccountName: dsh                   # read-only; see §7.5
      containers:
        - name: app
          env:
            - { name: DOCKER_HOST,   value: "tcp://127.0.0.1:2375" }
            - { name: DOCKER_CONFIG, value: "/workspace/.docker" }
            - { name: KUBECONFIG,    value: "/workspace/.kube/config" }
        - name: dind
          image: docker:27-dind
          args: ["--host=tcp://127.0.0.1:2375", "--tls=false"]
          securityContext: { privileged: true, seccompProfile: { type: Unconfined } }
          env: [{ name: DOCKER_TLS_CERTDIR, value: "" }]
          volumeMounts: [{ name: docker-storage, mountPath: /var/lib/docker }]
      volumes:
        - { name: docker-storage, emptyDir: { sizeLimit: 20Gi } }
```

Rules that come with it:

- `privileged: true` is mandatory for dind, so the namespace enforces
  `pod-security.kubernetes.io/enforce: privileged`. Keep this Pod out of shared namespaces.
- `dind` overrides the Pod-level `RuntimeDefault` seccomp profile with `Unconfined`: the default
  profile blocks syscalls a nested runtime needs, and the container is already privileged, so
  nothing is lost.
- `/var/lib/docker` is an `emptyDir` with a size cap, never a PVC: image layers are disposable, and
  a spawned container must not be able to leave state on a volume.
- Do **not** mount `/data` into `dind`. Mounting `workspace` is optional, only if spawned
  containers must read project files.
- TCP rather than a socket keeps the CLI working under `workspace-write` (§2.3).

### 6.3 Residual risk, and the one upgrade worth having

The honest downside: `privileged` puts a Docker daemon next to an LLM with shell access, so a
container escape is a node compromise. Two things bound it — the Pod is single-tenant, and the only
cluster identity it holds is the read-only observer from §7.5, so a compromised agent can still not
write anything cluster-side. If the daemon itself
must be untrusted, run the same two containers under a hardened runtime class:

```yaml
spec:
  runtimeClassName: sysbox-runc   # or gvisor / kata
```

Sysbox is purpose-built for "dockerd inside a Pod without `privileged`"; gVisor and Kata achieve
comparable isolation. That removes `privileged: true` from the sidecar and turns an escape into a
crash of an isolated sandbox. It requires installing the runtime on every node, so it is a platform
ask rather than a manifest change.

Also rejected: rootless Podman in the app image (no daemon, but it needs an unconfined seccomp
profile, `vfs` storage or `/dev/fuse`, host user-namespace support, and a switch to uid 1000 with
`fsGroup` on both PVCs), and mounting the node's `/var/run/docker.sock` (rarely available on managed
clusters, and a far larger privilege escalation).

---

## 7. Kubernetes manifests (the important parts)

### 7.1 Single replica, why

DSH persistence is single-writer (`session.lock` file lease, `SessionAlreadyOwnedError` on a second
`open(id,'write')`). Two replicas mounting the same PVC would race on session writes. **Set
`replicas: 1`.** Scale *up* later only by moving to an out-of-tree `SessionPersistence` backend
(e.g., Postgres/S3) — out of scope for v1. For availability, rely on `restartPolicy` + a fast
reschedule (a lone replica is fine for a self-hosted assistant; it is not a multi-tenant HA service).

### 7.2 Deployment

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: { name: dsh, namespace: harness }
spec:
  replicas: 1
  strategy: { type: Recreate }              # single writer: never two processes on one PVC
  selector: { matchLabels: { app: dsh } }
  template:
    metadata: { labels: { app: dsh } }
    spec:
      serviceAccountName: dsh                 # read-only observation (§7.5)
      securityContext: { runAsUser: 0, runAsGroup: 0, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: app
          image: registry.example.com/dsh-harness:0.2.2
          env:
            - { name: DOCKER_HOST,   value: "tcp://127.0.0.1:2375" }
            - { name: DOCKER_CONFIG, value: "/workspace/.docker" }
            - { name: KUBECONFIG,    value: "/workspace/.kube/config" }
          ports: [{ name: http, containerPort: 3080 }]
          # TCP probes: there is no confirmed dedicated health route yet (§14).
          readinessProbe: { tcpSocket: { port: 3080 }, initialDelaySeconds: 10, periodSeconds: 10 }
          livenessProbe:  { tcpSocket: { port: 3080 }, initialDelaySeconds: 30, periodSeconds: 20 }
          resources:
            requests: { cpu: "250m", memory: "512Mi" }
            limits:   { cpu: "2",     memory: "4Gi" }   # model/token heavy; tune per workload
          volumeMounts:
            - { name: data, mountPath: /data }          # $DSH_HOME
            - { name: workspace, mountPath: /workspace }
        - name: dind
          image: docker:27-dind
          args: ["--host=tcp://127.0.0.1:2375", "--tls=false"]
          securityContext: { privileged: true, seccompProfile: { type: Unconfined } }   # required by dind
          env: [{ name: DOCKER_TLS_CERTDIR, value: "" }]
          resources:
            requests: { cpu: "250m", memory: "512Mi" }
            limits:   { cpu: "2",     memory: "4Gi" }
          volumeMounts: [{ name: docker-storage, mountPath: /var/lib/docker }]
      volumes:
        - { name: data, persistentVolumeClaim: { claimName: dsh-data } }
        - { name: workspace, persistentVolumeClaim: { claimName: dsh-workspace } }
        - { name: docker-storage, emptyDir: { sizeLimit: 20Gi } }
```

The full file is `k8s/deployment.yaml`; `k8s/namespace.yaml` carries the `privileged` Pod Security
Standard label that the sidecar requires.

### 7.3 Persistence (PVCs)

Two PVCs (or one PVC with two subdirectories). Both `ReadWriteOnce`; single replica makes RWO
correct.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: dsh-data, namespace: harness }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: standard            # pick your block storage class
  resources: { requests: { storage: 20Gi } }   # sessions + profiles + node_modules
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: dsh-workspace, namespace: harness }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: standard
  resources: { requests: { storage: 50Gi } }   # the project files the agent edits
```

Backup: the only things that matter are `$DSH_HOME/sessions/**`,
`$DSH_HOME/storages/workspace.json`, `$DSH_HOME/profiles/**`,
`$DSH_HOME/cordis.patch.yml`, `$DSH_HOME/.credentials.yaml`, and the workspace directory. The
`storages/session_projcache` is disposable. Schedule a volume snapshot (CSI) or an
`rsync`/`restic` job.

### 7.4 Service + Ingress

```yaml
apiVersion: v1
kind: Service
metadata: { name: dsh, namespace: harness }
spec:
  selector: { app: dsh }
  ports: [{ name: http, port: 80, targetPort: 3080 }]
```

Ingress must satisfy the proxy contract from §2.5: preserve `Host`, forward WebSocket upgrades, and
(if mounted under a prefix) strip it and rewrite cookies. TLS terminates at the Ingress; set
`PUBLIC_URL` to the external `https://…` root and `TRUSTED_HOST` to the browser-visible authority.

### 7.5 RBAC: read-only observation

The Pod runs with a `dsh` ServiceAccount bound to the cluster-scoped `dsh-reader` ClusterRole
(`k8s/rbac.yaml`). The role grants only `get`, `list`, and `watch`, and only on non-secret
resources: pods, nodes, namespaces, workloads, services, ingresses, events, PVs/PVCs, configmaps,
RBAC objects, CRDs, and so on.

Excluded on purpose, each noted in `k8s/rbac.yaml`:

- `secrets` — the requirement;
- `pods/exec`, `pods/attach`, `pods/portforward` — write/attach, not "state";
- `serviceaccounts/token` — minting tokens is escalation;
- `pods/log` — logs routinely leak secrets (opt in if you accept that).

Because the bash tool can read the mounted token and call the API directly, **these verbs are the
security boundary** — there is no wrapper tool, just `kubectl` (installed in the image) pointing at
the kubeconfig the entrypoint writes from the mounted token file. Nothing in the role can create,
patch, or delete. Two honest caveats: ConfigMaps are readable and may hold plaintext secrets, and
cluster-wide read means the agent can enumerate node IPs, pod specs, and RBAC bindings. Keep
sensitive values in `Secret` objects, and namespace-scope the role if you only need one namespace.

Do not regress toward §6.1: adding `create` on Jobs or Pods re-opens the volume-mount hole no
matter how small the rest of the grant is. If a feature ever needs to write, keep the write path in
the dind sidecar, not in this ServiceAccount.

---

## 8. Configuration & secrets

- **Static, non-secret config** → `ConfigMap` (`PUBLIC_URL`, `TRUSTED_HOST`, optional sandbox default,
  model route IDs).
- **Secrets** (LLM API keys, TLS cert/key if the app terminates TLS itself) → `Secret`, mounted as
  env or files. Better: External Secrets Operator / sealed-secrets for git-committed manifests.
- **Everything the user changes in the UI** (providers, models, plugins, settings) lands under
  `$DSH_HOME` (§2.2) and is therefore persisted by the PVC automatically — no extra work.
- To make an image preconfigured, write an initial `profiles/web/cordis.patch.yml` and a
  `$DSH_HOME/cordis.patch.yml` during the build (or via a one-shot init Job) — but keep the
  entrypoint seed **non-destructive** (only seed absent files), exactly like the existing prototype.

---

## 9. Subagents & other capabilities the agent can have

### 9.1 Subagents (requirement 4)

Native, no code needed. Enabled by default in `web`. To make them useful on k8s:

- Ensure the image has whatever **external providers** you want (`claude-code`, `codex`, `acp`) if you
  want those backends, or just use the in-process `spawn`/`fork` + `workflow` fan-out that ship with DSH.
- Subagent children are persisted Sessions; they live in the same `$DSH_HOME/sessions` and resume
  after restart. Depth caps and `outputSchema` are available for structured fan-out.
- Resource limits on the Deployment bound how many concurrent subagents can run (each in-process
  child consumes memory/CPU/tokens in the same Pod).

### 9.2 Other capabilities (brainstormed, with DSH source pointers)

| Capability | Mechanism | Notes |
|---|---|---|
| Arbitrary shell/scripts | `bash` tool → `ctx.shell`/`ctx.subprocess` | Base primitive for everything below |
| File read/write/edit/search | filesystem tools; `ripgrep`; `docs/subsystems/filesystem.md` | Operates in `/workspace` |
| Web search & fetch | `web_search` / `web_fetch` tools | External data — treat as untrusted |
| Multi-model routing / providers | provider config in the UI | `docs/user/guide/providers.md` |
| Long-running goals | `goal` subsystem (`docs/subsystems/goal.md`) | Persisted objective with auto-continuation |
| Scheduled / recurring tasks | `schedule` subsystem (`docs/subsystems/schedule.md`) | Cron-like; durable |
| MCP servers | MCP bundle / connections (`references/mcp-bundle.md`) | e.g., memory, GitHub |
| Skills (reusable instructions) | skill catalog | `docs/subsystems/skills.md` |
| Terminal (PTY) sessions | terminal subsystem | `docs/subsystems/terminal.md` |
| LSP-aware editing | LSP subsystem | `docs/subsystems/lsp.md` |
| Approval/permission gates | `ctx.approval` + sandbox modes | `docs/subsystems/approval.md` |
| GitHub review webhooks | optional overlay `config/examples` | `docs/user/guide/github-review.md` |
| DeepSeek chat import/export | `ctx.deepseekChatImport` | `docs/subsystems/persistence.md` |
| Custom tools | write a tool plugin | `references/tool-design.md`, `docs/cookbook/adding-a-tool.md` |

---

## 10. Multi-user support

**Short answer:** the shipped `web` profile is **single-owner** — there is no turn-key multi-user
account system (no per-user login/registration, no per-user credential or workspace isolation). But
DSH has a native **access-control seam** for non-owner principals, an **experimental** session-share
package, and several well-supported deployment patterns for real multi-user. Choose by how much
*isolation* you need.

### 10.1 The identity model (verified)

- A caller identity is a `Principal` = `{ displayName?, providerId, subjectId, tenantId }`
  (OIDC-shaped). See `docs/subsystems/typert.md` and `docs/api-gateway.md`.
- There is exactly one **owner** per Host process (the launch-token session cookie /
  `anonymous-user-id`). Non-owner peers are authorized separately.
- **`@deepseek-ai/dsh-api-remote-access`** (`ctx.remoteAccess`, **shipped**, not experimental)
  is the method-level, role-based, resource-scoped decision layer: a non-owner call is allowed only
  when the policy for its principal kind binds a role listing the endpoint action on every resource
  it touches. The API Gateway enforces `ctx.remoteAccess.decide()` *before* any lookup or Agent
  activation (`docs/api-gateway.md` §Runtime invocation).
- **`liveshare` is experimental** (`packages/experimental/liveshare`): a `share-viewer` principal
  (`ShareViewerPrincipal` = `actor` + `shareId`) for sharing a session to an external actor. This is
  **view/share-oriented**, not N fully-isolated users, and it is not in the shipped package table.
- **`deepseek-account` is not self-hosted auth.** `@deepseek-ai/dsh-deepseek-account` +
  `dsh-llm-deepseek-account` sign into the *DeepSeek platform* (their hosted models/billing), not
  into your deployment (`docs/subsystems/credentials.md` §deepseek-account).

### 10.2 Deployment patterns (recommended first)

| # | Pattern | Isolation | Credentials per user | Effort | Best for |
|---|---|---|---|---|---|
| A | **Instance-per-user** — auth proxy (oauth2-proxy/Keycloak) routes each user to their own DSH Pod + PVC | Total (separate `$DSH_HOME`, workspace, blast radius) | Yes | Medium (small controller or per-user Helm/StatefulSet) | Real multi-tenant; matches single-writer/single-owner |
| B | **Shared instance behind an auth proxy** — N people reach the *same* owner instance | None (one owner, one workspace) | No (shared) | Low | Small trusted team on a shared workspace |
| C | **Build on the access-control seam** — register non-owner principal policies (`ctx.remoteAccess.registerPolicy`) fed by an OIDC proxy → `providerId/subjectId/tenantId` | Scoped (resource-level roles); shares one process/state | No (shared model keys) | High (you own identity + policy) | Shared workspace with scoped viewers/roles |
| D | **Embed DSH as a backend** — run `acp`/`sdk`/`headless` profiles behind your own multi-tenant app | Total, controlled by your app | Yes | Highest | Productized, app-managed users |

**Recommendation.** For "real" multi-user with per-user isolation → **(A) instance-per-user** (or
**(D)** if you already have an application layer). For a handful of trusted collaborators → **(B)**.
For sharing specific sessions read-only with named viewers → **(C)** (note `liveshare` is
experimental). The single-writer/single-owner persistence model (§7.1) makes **A** the natural fit:
each user gets their own `ReadWriteOnce` PVC and their own `replicas:1` Pod, so there is no
contention and no cross-user leakage.

Instance-per-user can be orchestrated cheaply: an authenticating Ingress that maps
`user-id → upstream Service`, and one Deployment+PVC per user created by a small operator/controller
(or `helmfile`/Argo CD `ApplicationSet` keyed on the user list). Because DSH stores *everything*
under `$DSH_HOME` (§2.1), per-user isolation is just "give each Pod a distinct PVC and home".

---

## 11. Security posture (this matters — the agent can execute code)

An LLM with shell access inside a cluster is a serious privilege surface. Baseline:

1. **Read-only ServiceAccount** — `get`/`list`/`watch` only, `secrets` and the exec/attach/portforward/
   token/log subresources excluded (§7.5). The agent has no way to create, patch, or delete, so a
   compromised session cannot mount a PVC, mint a token, or read Secrets.
2. **Dedicated namespace** + `NetworkPolicy` default-deny (egress only to the model API and
   container registries; ingress only from the Ingress).
3. **Exactly one privileged container** — the dind sidecar — with an `emptyDir` docker store and no
   PVC mounted into it. Nothing else in the Pod is privileged.
4. **Keep DSH's process sandbox on** (`workspace-write` default). It confines file effects to the
   workspace; escalate to `danger-full-access` only via the approval flow. Container spawning does
   not need an escalation, because the daemon is reached over TCP (§2.3).
5. **Resource limits** on the Deployment *and* on the dind sidecar, so a runaway build cannot starve
   the harness.
6. **Secrets** out of the image/config; use a secret manager; never bake API keys.
7. **Pod Security Standard** `privileged` at the namespace level, required by dind. The app container
   still declares `allowPrivilegeEscalation: false` and `RuntimeDefault` seccomp; a
   `ValidatingAdmissionPolicy` can enforce that only `dind` is allowed to be privileged.
8. **Auth for the Web UI** — DSH's launch-token + session-cookie model is single-user-ish; front it
   with an authenticating proxy (e.g., oauth2-proxy) for anything multi-user or internet-facing.

---

## 12. Observability

- **Logs**: DSH writes to stdout/stderr — ship via your normal log stack (Fluent Bit/Promtail).
- **Probes**: TCP readiness/liveness on 3080 (matches `k8s/deployment.yaml`). There is no confirmed
  dedicated health route, so the manifests do not probe `/` (§14).
- **Metrics**: Prometheus `ServiceMonitor` if/when the app exposes metrics; otherwise rely on
  Pod CPU/mem + PVC usage alarms.
- **Sessions**: monitor PVC free space (session logs grow monotonically); add a compaction/retention
  policy if needed (`docs/subsystems/compaction.md`).

---

## 13. Implementation phases

1. **Image** — trim the prototype Dockerfile, add the non-destructive entrypoint (seed + `--host`),
   build and smoke-test locally with `compose.yaml`.
2. **PVC + single-replica Deployment + Service + Ingress** — get `dsh web` reachable and verify a
   conversation survives `kubectl delete pod` (reschedule onto the same PVC).
3. **Config persistence** — change a provider/setting in the UI, restart the Pod, verify it sticks.
4. **Container spawning** — the dind sidecar + Docker CLI (§6). Verify the agent can `docker run`,
   build an image, and that a container it spawns cannot see `/data` or `/workspace`.
4b. **Cluster read** — confirm `kubectl get pods -A` works and that `kubectl get secrets` and
   `kubectl exec` are denied.
5. **Subagents** — exercise `subagent`/`workflow` fan-out and confirm child sessions persist/restart.
6. **Security hardening** — NetworkPolicy, secret manager, authenticating proxy, and (if available) a
   `sysbox`/`gvisor` runtime class so dind no longer needs `privileged` (§6.3).
7. **Backups** — volume snapshot schedule + a restore test.

---

## 14. Open decisions to confirm

1. **Multi-user model** — pick from §10: instance-per-user (A, recommended for isolation),
   shared instance + auth proxy (B), the access-control seam (C), or embed via `acp`/`sdk` (D).
2. **Where plugins are installed**: baked into the image (reproducible) vs runtime-installed into the
   PVC (flexible).
3. **Health endpoint**: confirm the exact readiness route rather than TCP-on-3080.
4. **Retention**: how long to keep session logs / whether to enable compaction.
5. **Hardened runtime class** for the dind sidecar (`sysbox`/`gvisor`/`kata`) — needs a platform
   install on every node; until then the sidecar stays `privileged` (§6.3).

Settled: container execution is Docker-in-Docker inside the Pod (§6), and cluster observation is a
read-only `get`/`list`/`watch` ServiceAccount with `secrets` excluded (§7.5).

---

## 15. Key DSH source references (verified against 0.2.2-rc.5)

- `docs/subsystems/persistence.md` — session JSONL backend, `SessionHandle`, `session.lock` lease, crash recovery.
- `docs/subsystems/storage.md` — `ctx.storage` hub, `json`/`sqlite` backends, domain KV (`workspace.json`).
- `docs/subsystems/workspace.md` — workspace registry, session membership, archive/pin.
- `docs/subsystems/subagent.md` — `ctx.subagents`, providers (spawn/fork/acp/codex/claude-code/dsh-sdk), durable children.
- `docs/subsystems/shell.md`, `subprocess.md`, `sandbox.md` — bash tool stack, subprocess seam, sandbox modes.
- `docs/api-gateway.md`, `docs/subsystems/typert.md` — Gateway + `ctx.remoteAccess` role-based access control for non-owner `Principal`s.
- `docs/subsystems/credentials.md` (§deepseek-account) — DeepSeek *platform* sign-in (not self-hosted auth); `packages/experimental/liveshare` — experimental `share-viewer` session sharing.
- `docs/user/guide/public-deployments.md`, `docs/subsystems/web-server.md` — reverse-proxy contract, `--host`/`--public-url`/`--trusted-host`, wildcard-bind rejection.
- `docs/user/guide/providers.md` — model providers/config.
- Skill `references/configuration.md`, `references/practices.md`, `references/tool-design.md`, `references/compositions.md` — plugin config persistence, tool/preset authoring.
