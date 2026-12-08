#!/bin/sh
# Bootstrap a fresh DSH home, then start the web server bound to the Pod IP.
#
# Seeding is non-destructive: the pristine profile and the default workspace
# are written only when absent, so restarts with a populated volume never
# overwrite conversations or configuration.
set -e

DSH_HOME="${DSH_HOME:-/data/dsh}"

# 1. Fresh volume: seed the profile that ships with the image.
if [ ! -d "$DSH_HOME/profiles/web" ]; then
	mkdir -p "$DSH_HOME/profiles"
	cp -R /opt/dsh-profile/web "$DSH_HOME/profiles/web"
fi

# 2. Fresh volume: register /workspace as the default Workspace.
registry="$DSH_HOME/storages/workspace.json"
if [ ! -f "$registry" ]; then
	(
		# A bare specifier resolves against the working directory, so ask the
		# installed dsh where its packages live.
		cd "$(npm root -g)/@deepseek-ai/dsh"
		DSH_WORKSPACE_HOME="$DSH_HOME" node --input-type=module <<'SEED'
		import { mkdirSync, renameSync, writeFileSync } from "node:fs";
		import { join } from "node:path";
		import { workspaceDomainSpec } from "@deepseek-ai/dsh-workspace";

		// One durable identity, so the Web app reopens the same Workspace on restart.
		const id = "0f5a5c4e-6b1f-4a2e-9f3d-2c7b8a1d4e60";
		const path = "/workspace";
		const now = new Date().toISOString();

		const document = {
			unit: { name: workspaceDomainSpec.name, version: workspaceDomainSpec.version },
			global: {
				initialized: true,
				defaultWorkspaceId: id,
				workspaceIds: [id],
				archivedSessionIds: [],
				pinnedSessionIds: [],
			},
			tables: {
				workspaces: {
					[id]: {
						path,
						title: "workspace",
						sessionIds: [],
						createdAt: now,
						updatedAt: now,
					},
				},
			},
		};

		const storages = join(process.env.DSH_WORKSPACE_HOME, "storages");
		mkdirSync(storages, { recursive: true });
		const target = join(storages, "workspace.json");
		const partial = `${target}.partial`;
		writeFileSync(partial, `${JSON.stringify(document, null, 2)}\n`, { mode: 0o600 });
		renameSync(partial, target);
SEED
	) || printf '%s\n' \
		"dsh-entrypoint: could not seed the default /workspace Workspace; starting without it" >&2
fi

# 3. Give the Docker CLI a writable config directory. $HOME is outside the
#    workspace root, which DSH's sandbox denies under workspace-write.
mkdir -p /workspace/.docker 2>/dev/null || true

# 4. The dind sidecar may still be coming up. Wait briefly for it, then start
#    regardless: conversations and subagents work without container spawning.
if [ -n "${DOCKER_HOST:-}" ] && command -v docker >/dev/null 2>&1; then
	i=0
	until docker version >/dev/null 2>&1 || [ "$i" -ge 30 ]; do
		i=$((i + 1))
		sleep 1
	done
	if [ "$i" -ge 30 ]; then
		echo "dsh-entrypoint: no Docker daemon at $DOCKER_HOST; container spawning unavailable" >&2
	fi
fi

# 5. Generate an in-cluster kubeconfig so `kubectl` works with no flags. The
#    token file is referenced (not copied), and this only runs when the pod has
#    a mounted ServiceAccount, so local compose stays unaffected.
if [ -r /var/run/secrets/kubernetes.io/serviceaccount/token ]; then
	mkdir -p /workspace/.kube
	cat > /workspace/.kube/config <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
- cluster:
    server: https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}
    certificate-authority: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
  name: in-cluster
contexts:
- context:
    cluster: in-cluster
    user: dsh
  name: in-cluster
current-context: in-cluster
users:
- user:
    tokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
  name: dsh
KUBECONFIG
fi

# 6. DSH rejects the wildcard bind address, so bind one concrete address:
#    the Pod IP when the downward API supplies it, otherwise the first
#    non-loopback IPv4 (Docker's bridge address).
HOST="${POD_IP:-}"
if [ -z "$HOST" ]; then
	HOST="$(node -e 'const os=require("os");for(const l of Object.values(os.networkInterfaces()))for(const a of l||[])if(a.family==="IPv4"&&!a.internal){console.log(a.address);process.exit(0)}')"
fi
HOST="${HOST:-127.0.0.1}"
set -- dsh web --host "$HOST" --port "${DSH_PORT:-3080}" --no-open
if [ -n "${PUBLIC_URL:-}" ]; then
	set -- "$@" --public-url "$PUBLIC_URL"
fi
if [ -n "${TRUSTED_HOST:-}" ]; then
	set -- "$@" --trusted-host "$TRUSTED_HOST"
fi
exec "$@"
