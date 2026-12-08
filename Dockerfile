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

# pnpm is required by `dsh plugin` and profile installation.
RUN npm install -g --no-fund --no-audit \
      "@deepseek-ai/dsh@${DSH_VERSION}" pnpm \
 && npm cache clean --force

ENV DSH_HOME=/data/dsh \
    DSH_WORKSPACE_HOME=/data/dsh

# The pristine web profile ships the kube_run tool. The entrypoint copies it
# into $DSH_HOME only on a fresh volume.
COPY profile /opt/dsh-profile/web
COPY plugins/kube-tool /opt/kube-tool
RUN cd /opt/dsh-profile/web \
 && pnpm install --prod \
 && chown -R node:node /opt/dsh-profile

RUN mkdir -p /workspace /data \
 && chown -R node:node /workspace /data

COPY entrypoint.sh /usr/local/bin/dsh-entrypoint
RUN chmod +x /usr/local/bin/dsh-entrypoint

USER node
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/dsh-entrypoint"]
