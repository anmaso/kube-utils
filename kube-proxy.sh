#!/bin/bash

set -e

SCRIPT_NAME=$(basename "$0")
PROXY_LABEL="kube-proxy"
PROXY_VALUE="proxy"

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [-u|--undo] [-w|--web] <service-name>

Debug Kubernetes HTTP APIs by inserting a mitmproxy between clients and the service.
Logs full request/response headers and bodies to pod logs.

Options:
    -w, --web       Use mitmweb with interactive web UI (port 8081)
    -u, --undo      Remove the proxy and restore the original service
    -h, --help      Show this help message

Examples:
    $SCRIPT_NAME my-api          # Set up proxy with console logging
    $SCRIPT_NAME -w my-api       # Set up proxy with web UI
    $SCRIPT_NAME -u my-api       # Remove proxy and restore original

Web UI access:
    kubectl port-forward <service>-proxy 8081:8081
    Then open http://localhost:8081
EOF
  exit 1
}

log() {
  echo "[kube-proxy] $*"
}

error() {
  echo "[kube-proxy] ERROR: $*" >&2
  exit 1
}

get_service_json() {
  local svc_name="$1"
  kubectl get service "$svc_name" -o json 2>/dev/null || error "Service '$svc_name' not found"
}

get_selector_labels() {
  local svc_json="$1"
  echo "$svc_json" | jq -r '.spec.selector // empty'
}

get_service_ports() {
  local svc_json="$1"
  echo "$svc_json" | jq -r '.spec.ports // empty'
}

ask_for_port() {
  read -rp "Could not detect service port. Please enter the target port: " port
  if [[ ! "$port" =~ ^[0-9]+$ ]]; then
    error "Invalid port number: $port"
  fi
  echo "$port"
}

create_mitmproxy_configmap() {
  local svc_name="$1"

  # Create a Python addon script for detailed logging
  local addon_script='
from mitmproxy import http
from mitmproxy import ctx
import json
from datetime import datetime

def request(flow: http.HTTPFlow) -> None:
    """Log incoming request with headers and body."""
    req = flow.request

    print(f"\n{"="*60}")
    print(f"REQUEST [{datetime.now().isoformat()}]")
    print(f"{"="*60}")
    print(f"Method: {req.method}")
    print(f"URL: {req.pretty_url}")
    print(f"\nHeaders:")
    for key, value in req.headers.items():
        print(f"  {key}: {value}")

    if req.content:
        print(f"\nBody ({len(req.content)} bytes):")
        try:
            # Try to pretty print JSON
            body = json.loads(req.content)
            print(json.dumps(body, indent=2))
        except (json.JSONDecodeError, UnicodeDecodeError):
            # Fall back to raw content
            try:
                print(req.content.decode("utf-8", errors="replace"))
            except:
                print(f"<binary data: {len(req.content)} bytes>")
    else:
        print("\nBody: <empty>")

    print(f"{"="*60}\n")

def response(flow: http.HTTPFlow) -> None:
    """Log response with headers and body."""
    resp = flow.response
    req = flow.request

    print(f"\n{"="*60}")
    print(f"RESPONSE [{datetime.now().isoformat()}]")
    print(f"{"="*60}")
    print(f"Status: {resp.status_code} {resp.reason}")
    print(f"For: {req.method} {req.pretty_url}")
    print(f"\nHeaders:")
    for key, value in resp.headers.items():
        print(f"  {key}: {value}")

    if resp.content:
        print(f"\nBody ({len(resp.content)} bytes):")
        try:
            # Try to pretty print JSON
            body = json.loads(resp.content)
            print(json.dumps(body, indent=2))
        except (json.JSONDecodeError, UnicodeDecodeError):
            # Fall back to raw content
            try:
                content = resp.content.decode("utf-8", errors="replace")
                # Truncate very large responses
                if len(content) > 10000:
                    print(content[:10000])
                    print(f"\n... [TRUNCATED - {len(content)} total bytes] ...")
                else:
                    print(content)
            except:
                print(f"<binary data: {len(resp.content)} bytes>")
    else:
        print("\nBody: <empty>")

    print(f"{"="*60}\n")
'

  kubectl create configmap "${svc_name}-proxy-config" \
    --from-literal=addon.py="$addon_script" \
    --dry-run=client -o yaml | kubectl apply -f -

  log "Created mitmproxy configmap: ${svc_name}-proxy-config"
}

create_proxy_pod() {
  local svc_name="$1"
  local selector_json="$2"
  local ports_json="$3"
  local web_mode="$4"
  local real_svc_name="${svc_name}-real"

  local port_count
  port_count=$(echo "$ports_json" | jq 'length')

  if [[ "$port_count" -eq 0 || -z "$ports_json" || "$ports_json" == "null" ]]; then
    local port
    port=$(ask_for_port)
    ports_json="[{\"port\": $port, \"targetPort\": $port, \"name\": \"http\"}]"
    port_count=1
  fi

  # Build containers array - one mitmproxy per port
  local containers=""

  for i in $(seq 0 $((port_count - 1))); do
    local port port_name
    port=$(echo "$ports_json" | jq -r ".[$i].port")
    port_name=$(echo "$ports_json" | jq -r ".[$i].name // \"port-$i\"")

    if [[ -n "$containers" ]]; then
      containers+=","
    fi

    if [[ "$web_mode" == "true" ]]; then
      # Use mitmweb with web UI
      containers+="
  - name: mitmproxy-${port_name}
    image: mitmproxy/mitmproxy:latest
    command:
    - mitmweb
    args:
    - '--mode'
    - 'reverse:http://${real_svc_name}:${port}'
    - '--listen-port'
    - '${port}'
    - '--web-host'
    - '0.0.0.0'
    - '--web-port'
    - '8081'
    - '--set'
    - 'flow_detail=3'
    - '--set' 
    - 'web_password=mitm'
    ports:
    - containerPort: ${port}
      name: ${port_name}
    - containerPort: 8081
      name: web-ui
    resources:
      requests:
        memory: \"128Mi\"
        cpu: \"100m\"
      limits:
        memory: \"256Mi\"
        cpu: \"200m\""
    else
      # Use mitmdump with console logging
      containers+="
  - name: mitmproxy-${port_name}
    image: mitmproxy/mitmproxy:latest
    command:
    - mitmdump
    args:
    - '--mode'
    - 'reverse:http://${real_svc_name}:${port}'
    - '--listen-port'
    - '${port}'
    - '--set'
    - 'flow_detail=3'
    - '-s'
    - '/config/addon.py'
    ports:
    - containerPort: ${port}
      name: ${port_name}
    volumeMounts:
    - name: config
      mountPath: /config
      readOnly: true
    resources:
      requests:
        memory: \"128Mi\"
        cpu: \"100m\"
      limits:
        memory: \"256Mi\"
        cpu: \"200m\""
    fi
  done

  local volumes_spec=""
  if [[ "$web_mode" != "true" ]]; then
    volumes_spec="
  volumes:
  - name: config
    configMap:
      name: ${svc_name}-proxy-config"
  fi

  cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${svc_name}-proxy
  labels:
$(echo "$selector_json" | jq -r 'to_entries | .[] | "    \(.key): \"\(.value)\""')
    ${PROXY_LABEL}: "${PROXY_VALUE}"
spec:
  containers:${containers}${volumes_spec}
EOF

  log "Created proxy pod: ${svc_name}-proxy"
  log "Waiting for pod to be ready..."
  kubectl wait --for=condition=Ready "pod/${svc_name}-proxy" --timeout=120s
}

create_real_service() {
  local svc_name="$1"
  local svc_json="$2"
  local real_svc_name="${svc_name}-real"

  echo "$svc_json" | jq --arg name "$real_svc_name" '
        .metadata.name = $name |
        del(.metadata.resourceVersion) |
        del(.metadata.uid) |
        del(.metadata.creationTimestamp) |
        del(.metadata.managedFields) |
        del(.spec.clusterIP) |
        del(.spec.clusterIPs) |
        .metadata.labels["kube-proxy-original"] = "true"
    ' | kubectl apply -f -

  log "Created real service: $real_svc_name"
}

modify_original_service() {
  local svc_name="$1"
  local svc_json="$2"

  # Store original selector as annotation for restoration
  local original_selector
  original_selector=$(echo "$svc_json" | jq -c '.spec.selector')

  kubectl annotate service "$svc_name" "kube-proxy-original-selector=$original_selector" --overwrite

  # Replace selector with proxy selector
  local new_selector
  new_selector=$(echo "$svc_json" | jq --arg label "$PROXY_LABEL" --arg value "$PROXY_VALUE" '
        .spec.selector + {($label): $value}
    ')

  kubectl patch service "$svc_name" --type=merge -p "{\"spec\":{\"selector\":$new_selector}}"

  log "Modified original service selector to include: ${PROXY_LABEL}=${PROXY_VALUE}"
}

setup_proxy() {
  local svc_name="$1"
  local web_mode="$2"

  if [[ "$web_mode" == "true" ]]; then
    log "Setting up mitmweb (with web UI) for service: $svc_name"
  else
    log "Setting up mitmproxy for service: $svc_name"
  fi

  # Check if already proxied
  if kubectl get service "${svc_name}-real" &>/dev/null; then
    error "Service '$svc_name' is already proxied. Use -u to undo first."
  fi

  local svc_json
  svc_json=$(get_service_json "$svc_name")

  local selector_json
  selector_json=$(get_selector_labels "$svc_json")

  if [[ -z "$selector_json" || "$selector_json" == "null" ]]; then
    error "Service '$svc_name' has no selector labels"
  fi

  local ports_json
  ports_json=$(get_service_ports "$svc_json")

  log "Original selector: $selector_json"
  log "Service ports: $(echo "$ports_json" | jq -c '[.[].port]')"

  # Create the real service (copy of original)
  create_real_service "$svc_name" "$svc_json"

  # Create mitmproxy configmap (only needed for console mode)
  if [[ "$web_mode" != "true" ]]; then
    create_mitmproxy_configmap "$svc_name"
  fi

  # Create proxy pod
  create_proxy_pod "$svc_name" "$selector_json" "$ports_json" "$web_mode"

  # Modify original service
  modify_original_service "$svc_name" "$svc_json"

  log ""
  log "=== Proxy setup complete ==="
  log "Original service '$svc_name' now routes through mitmproxy"
  log "Real backend service: ${svc_name}-real"
  log ""

  if [[ "$web_mode" == "true" ]]; then
    log "Access web UI:"
    log "  kubectl port-forward ${svc_name}-proxy 8081:8081"
    log "  Then open http://localhost:8081"
  else
    log "View proxy logs:"
    log "  kubectl logs -f ${svc_name}-proxy"
  fi

  log ""
  log "To remove the proxy:"
  log "  $SCRIPT_NAME -u $svc_name"
}

cleanup_proxy() {
  local svc_name="$1"

  log "Cleaning up proxy for service: $svc_name"

  # Check if proxy exists
  if ! kubectl get service "${svc_name}-real" &>/dev/null; then
    error "Service '$svc_name' does not appear to be proxied (no ${svc_name}-real service found)"
  fi

  # Restore original service selector
  local original_selector
  original_selector=$(kubectl get service "$svc_name" -o jsonpath='{.metadata.annotations.kube-proxy-original-selector}' 2>/dev/null || true)

  if [[ -n "$original_selector" && "$original_selector" != "null" ]]; then
    # Use JSON patch to fully replace selector (merge patch doesn't remove keys)
    kubectl patch service "$svc_name" --type=json \
      -p "[{\"op\": \"replace\", \"path\": \"/spec/selector\", \"value\": $original_selector}]"
    kubectl annotate service "$svc_name" "kube-proxy-original-selector-" 2>/dev/null || true
    log "Restored original service selector"
  else
    log "Warning: Could not find original selector annotation, service selector not restored"
  fi

  # Delete proxy pod
  if kubectl get pod "${svc_name}-proxy" &>/dev/null; then
    kubectl delete pod "${svc_name}-proxy" --wait=false
    log "Deleted proxy pod: ${svc_name}-proxy"
  fi

  # Delete configmap
  if kubectl get configmap "${svc_name}-proxy-config" &>/dev/null; then
    kubectl delete configmap "${svc_name}-proxy-config"
    log "Deleted configmap: ${svc_name}-proxy-config"
  fi

  # Delete real service
  kubectl delete service "${svc_name}-real"
  log "Deleted service: ${svc_name}-real"

  log ""
  log "=== Proxy cleanup complete ==="
  log "Service '$svc_name' has been restored to its original configuration"
}

# Parse arguments
UNDO=false
WEB_MODE=false
SERVICE_NAME=""

while [[ $# -gt 0 ]]; do
  case $1 in
  -u | --undo)
    UNDO=true
    shift
    ;;
  -w | --web)
    WEB_MODE=true
    shift
    ;;
  -h | --help)
    usage
    ;;
  -*)
    error "Unknown option: $1"
    ;;
  *)
    SERVICE_NAME="$1"
    shift
    ;;
  esac
done

if [[ -z "$SERVICE_NAME" ]]; then
  usage
fi

# Check dependencies
command -v kubectl >/dev/null 2>&1 || error "kubectl is required but not installed"
command -v jq >/dev/null 2>&1 || error "jq is required but not installed"

# Check kubectl connection
if ! kubectl cluster-info &>/dev/null; then
  error "Cannot connect to Kubernetes cluster. Please check your kubectl configuration."
fi

# Run appropriate action
if [[ "$UNDO" == "true" ]]; then
  cleanup_proxy "$SERVICE_NAME"
else
  setup_proxy "$SERVICE_NAME" "$WEB_MODE"
fi
