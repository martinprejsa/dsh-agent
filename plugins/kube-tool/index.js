/**
 * kube_run — run a container image as an ephemeral Kubernetes Job.
 *
 * Registered as a raw JSON-Schema tool, so this bundle has no runtime
 * dependencies beyond Node built-ins. A Job is created in the Pod's own
 * namespace with the Pod's ServiceAccount, waited on, its logs returned,
 * and the Job deleted.
 */

import { readFileSync } from 'node:fs'
import https from 'node:https'

export const name = 'kube-tool'
export const inject = ['tools']

const SA_DIR = '/var/run/secrets/kubernetes.io/serviceaccount'
const LOG_CAP = 100_000

function cluster() {
  const host = process.env.KUBERNETES_SERVICE_HOST
  const port = process.env.KUBERNETES_SERVICE_PORT
  if (!host || !port) {
    throw new Error('kube_run: not running in a Kubernetes cluster (KUBERNETES_SERVICE_HOST is unset)')
  }
  return {
    host,
    port,
    token: readFileSync(`${SA_DIR}/token`, 'utf8').trim(),
    ca: readFileSync(`${SA_DIR}/ca.crt`),
    namespace: process.env.POD_NAMESPACE || readFileSync(`${SA_DIR}/namespace`, 'utf8').trim(),
  }
}

function parse(text) {
  try {
    return text === '' ? undefined : JSON.parse(text)
  } catch {
    return text
  }
}

function api(method, path, body, signal) {
  const { host, port, token, ca } = cluster()
  return new Promise((resolve, reject) => {
    const req = https.request({
      host,
      port,
      path,
      method,
      ca,
      signal,
      headers: {
        Authorization: `Bearer ${token}`,
        Accept: 'application/json',
        ...(body === undefined ? {} : { 'Content-Type': 'application/json' }),
      },
    }, (res) => {
      let data = ''
      res.setEncoding('utf8')
      res.on('data', (chunk) => { data += chunk })
      res.on('end', () => {
        const value = parse(data)
        if (res.statusCode >= 200 && res.statusCode < 300) {
          resolve(value)
        } else {
          const detail = typeof value === 'string' ? value : value?.message ?? JSON.stringify(value)
          reject(new Error(`kube_run: ${method} ${path} -> ${res.statusCode}: ${detail}`))
        }
      })
    })
    req.on('error', reject)
    if (body !== undefined) req.write(JSON.stringify(body))
    req.end()
  })
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function jobName() {
  return `dsh-run-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 6)}`
}

function manifest(name, args) {
  const container = {
    name: 'run',
    image: args.image,
    resources: {
      requests: { cpu: '100m', memory: '128Mi' },
      limits: { cpu: '1', memory: '1Gi' },
    },
    securityContext: {
      // Job images commonly default to root; keep the container unprivileged
      // rather than forcing a user most images do not have.
      allowPrivilegeEscalation: false,
      capabilities: { drop: ['ALL'] },
      seccompProfile: { type: 'RuntimeDefault' },
    },
  }
  if (args.command !== undefined) container.command = args.command
  if (args.args !== undefined) container.args = args.args
  return {
    apiVersion: 'batch/v1',
    kind: 'Job',
    metadata: { name, labels: { app: 'dsh-kube-run' } },
    spec: {
      backoffLimit: 0,
      ttlSecondsAfterFinished: 300,
      template: {
        metadata: { labels: { app: 'dsh-kube-run' } },
        spec: {
          restartPolicy: 'Never',
          // The spawned container has no reason to reach the API server, and
          // should not inherit any ServiceAccount token this tool holds.
          automountServiceAccountToken: false,
          containers: [container],
        },
      },
    },
  }
}

async function run(args, signal) {
  const { namespace } = cluster()
  const timeout = Number.isFinite(args.timeoutSeconds) && args.timeoutSeconds > 0 ? args.timeoutSeconds : 300
  const name = jobName()
  const base = `/apis/batch/v1/namespaces/${namespace}/jobs`
  await api('POST', base, manifest(name, args), signal)
  try {
    const deadline = Date.now() + timeout * 1000
    let job
    while (true) {
      job = await api('GET', `${base}/${name}`, undefined, signal)
      if ((job?.status?.succeeded ?? 0) > 0 || (job?.status?.failed ?? 0) > 0) break
      if (Date.now() >= deadline) {
        throw new Error(`kube_run: job ${name} did not finish within ${timeout}s`)
      }
      await sleep(1000)
    }
    const pods = await api('GET', `/api/v1/namespaces/${namespace}/pods?labelSelector=job-name%3D${name}`, undefined, signal)
    const pod = pods?.items?.[0]
    const state = pod?.status?.containerStatuses?.[0]?.state
    let exitCode = (job.status.succeeded ?? 0) > 0 ? 0 : 1
    if (typeof state?.terminated?.exitCode === 'number') exitCode = state.terminated.exitCode
    const raw = pod
      ? String(await api('GET', `/api/v1/namespaces/${namespace}/pods/${pod.metadata.name}/log?container=run`, undefined, signal) ?? '')
      : ''
    const reason = state?.waiting?.reason ?? state?.terminated?.reason
    const detail = [reason, state?.terminated?.message].filter(Boolean).join(': ').slice(0, 500) || undefined
    return {
      job: name,
      exitCode,
      logs: raw.length > LOG_CAP ? `... (truncated)\n${raw.slice(-LOG_CAP)}` : raw,
      ...(detail ? { detail } : {}),
    }
  } finally {
    await api('DELETE', `${base}/${name}?propagationPolicy=Background`, undefined, undefined).catch(() => {})
  }
}

export function apply(ctx) {
  ctx.tools.register({
    name: 'kube_run',
    description: 'Run a container image as an ephemeral Kubernetes Job in this namespace, wait for it to finish, and return its logs and exit code. The Job is deleted afterwards. Use for isolated or short-lived tasks; not for interactive or long-running services.',
    parameters: {
      type: 'object',
      additionalProperties: false,
      required: ['image'],
      properties: {
        image: { type: 'string', description: 'Container image to run, for example "alpine:3.20".' },
        command: { type: 'array', items: { type: 'string' }, description: 'Override the image ENTRYPOINT (Kubernetes command).' },
        args: { type: 'array', items: { type: 'string' }, description: 'Arguments passed to the command (Kubernetes args).' },
        timeoutSeconds: { type: 'number', description: 'Maximum runtime before the Job is deleted. Default 300.' },
      },
    },
    output: {
      schema: {
        type: 'object',
        additionalProperties: false,
        required: ['job', 'exitCode', 'logs'],
        properties: {
          job: { type: 'string' },
          exitCode: { type: 'number' },
          logs: { type: 'string' },
          detail: { type: 'string' },
        },
      },
      render: (_args, value) => [{
        type: 'text',
        text: `job ${value.job} exited ${value.exitCode}${value.detail ? ` (${value.detail})` : ''}\n\n${value.logs || '(no output)'}`,
      }],
    },
    isConcurrencySafe: () => true,
    async execute(args, exec) {
      if (!args || typeof args.image !== 'string' || args.image.trim() === '') {
        throw new Error('kube_run: image must be a non-empty string')
      }
      return run(args, exec.signal)
    },
  })
}
