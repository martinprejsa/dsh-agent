# syntax=docker/dockerfile:1
ARG NODE_TAG=24-bookworm
FROM node:${NODE_TAG}

ARG DSH_VERSION=0.2.2-rc.5

# git/curl for the agent's common tooling; bubblewrap backs DSH's process
# sandbox; ripgrep powers fast file search.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git curl ca-certificates bubblewrap procps ripgrep \
 && rm -rf /var/lib/apt/lists/*

# Docker CLI (and compose) only. The daemon runs in a separate privileged
# sidecar and is reached over the Pod's loopback via DOCKER_HOST, so this image
# never needs the daemon package or a socket mount.
RUN install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
 && chmod a+r /etc/apt/keyrings/docker.asc \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable" \
      > /etc/apt/sources.list.d/docker.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends docker-ce-cli docker-compose-plugin \
 && rm -rf /var/lib/apt/lists/*

# pnpm is required by `dsh plugin` and profile installation.
RUN npm install -g --no-fund --no-audit \
      "@deepseek-ai/dsh@${DSH_VERSION}" pnpm \
 && npm cache clean --force

ENV DSH_HOME=/data/dsh \
    DSH_WORKSPACE_HOME=/data/dsh \
    DOCKER_HOST=tcp://127.0.0.1:2375 \
    DOCKER_CONFIG=/workspace/.docker

# The pristine web profile; the entrypoint copies it into $DSH_HOME only on a
# fresh volume.
COPY profile /opt/dsh-profile/web
RUN chown -R node:node /opt/dsh-profile

RUN mkdir -p /workspace /data \
 && chown -R node:node /workspace /data

COPY entrypoint.sh /usr/local/bin/dsh-entrypoint
RUN chmod +x /usr/local/bin/dsh-entrypoint

USER root
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/dsh-entrypoint"]
