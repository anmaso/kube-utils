# kube-utils

A collection of Kubernetes debugging utilities.

## Prerequisites

- `kubectl` configured with cluster access
- `jq` for JSON processing

## Utilities

### kube-debug.sh

Debug Kubernetes deployments by enabling shell access replacing default command and args.

- This allows to connect to the pod via `kubectl exec <pod> -- sh`
- Useful when a pod enters Crash Loop

It saves the original command and args in annotations to restore them with the `restore` parameter.

**Usage:**

```bash
./kube-debug.sh <command> <deployment> [container]
```

**Commands:**

| Command | Description |
|---------|-------------|
| `debug` | Replace container command with `sleep infinity` for inspection |
| `restore` | Restore original command/args from saved annotations |
| `connect` | Open interactive shell in a running pod |

The container argument is optional and defaults to the first container in the deployment.

**Example:**

```bash
# Put container into debug mode
./kube-debug.sh debug my-app

# Connect to inspect
./kube-debug.sh connect my-app

# Restore when done
./kube-debug.sh restore my-app
```

---

### kube-proxy.sh

Insert a transparent mitmproxy between clients and a Kubernetes service to inspect HTTP traffic.

**Usage:**

```bash
./kube-proxy.sh [-u|--undo] [-w|--web] <service>
```

**Options:**

| Option | Description |
|--------|-------------|
| `-w, --web` | Use mitmweb UI (port 8081, password: `mitm`) instead of console output |
| `-u, --undo` | Remove proxy and restore original service |

**How it works:**

1. Creates a backup service (`<service>-real`) pointing to original pods
2. Deploys a mitmproxy pod
3. Redirects the original service to route through the proxy
4. Logs all HTTP requests/responses with pretty-printed JSON

**Example:**

```bash
# Start intercepting traffic to my-api
./kube-proxy.sh my-api

# View traffic in web UI instead
./kube-proxy.sh -w my-api

# Stop and restore
./kube-proxy.sh -u my-api
```
