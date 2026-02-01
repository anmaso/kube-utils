#!/bin/bash

# Usage: ./kube-debug.sh [debug|restore|connect] [deployment-name] [container-name]
ACTION=$1
DEPLOY_NAME=$2
CONTAINER_NAME=$3

if [[ -z "$ACTION" || -z "$DEPLOY_NAME" ]]; then
  echo "Usage: $0 [debug|restore|connect] [deployment-name] [container-name]"
  echo "  container-name is optional; defaults to first container"
  exit 1
fi

# Find container index by name, or default to 0
if [[ -n "$CONTAINER_NAME" ]]; then
  CONTAINER_INDEX=$(kubectl get deployment "$DEPLOY_NAME" -o jsonpath="{range .spec.template.spec.containers[*]}{.name}{'\n'}{end}" | grep -n "^${CONTAINER_NAME}$" | cut -d: -f1)
  if [[ -z "$CONTAINER_INDEX" ]]; then
    echo "Error: Container '$CONTAINER_NAME' not found in deployment '$DEPLOY_NAME'"
    echo "Available containers:"
    kubectl get deployment "$DEPLOY_NAME" -o jsonpath="{range .spec.template.spec.containers[*]}  - {.name}{'\n'}{end}"
    exit 1
  fi
  CONTAINER_INDEX=$((CONTAINER_INDEX - 1))
  echo "Found container '$CONTAINER_NAME' at index $CONTAINER_INDEX"
else
  CONTAINER_INDEX=0
  CONTAINER_NAME=$(kubectl get deployment "$DEPLOY_NAME" -o jsonpath="{.spec.template.spec.containers[0].name}")
  echo "Using first container: '$CONTAINER_NAME' (index 0)"
fi

# Fetch the container's current config
ORIG_JSON=$(kubectl get deployment "$DEPLOY_NAME" -o jsonpath="{.spec.template.spec.containers[$CONTAINER_INDEX]}")
ORIG_COMMAND=$(echo "$ORIG_JSON" | jq -c '.command // []')
ORIG_ARGS=$(echo "$ORIG_JSON" | jq -c '.args // []')

ANNOTATION_PREFIX="debug.orig.${CONTAINER_NAME}"

if [[ "$ACTION" == "debug" ]]; then
  echo "Entering debug mode for container '$CONTAINER_NAME' in deployment '$DEPLOY_NAME'..."
  echo ""
  echo "Current configuration:"
  echo "  command: $ORIG_COMMAND"
  echo "  args:    $ORIG_ARGS"
  echo ""
  echo "New configuration:"
  echo "  command: [\"/bin/sh\"]"
  echo "  args:    [\"-c\", \"sleep infinity\"]"
  echo ""

  # Save original command/args to annotations
  echo "Saving original config to annotations:"
  echo "  ${ANNOTATION_PREFIX}.command=$ORIG_COMMAND"
  echo "  ${ANNOTATION_PREFIX}.args=$ORIG_ARGS"
  kubectl annotate deployment "$DEPLOY_NAME" \
    "${ANNOTATION_PREFIX}.command=$ORIG_COMMAND" \
    "${ANNOTATION_PREFIX}.args=$ORIG_ARGS" --overwrite

  # Patch to keep running but do nothing
  echo ""
  echo "Applying patch to container at index $CONTAINER_INDEX..."
  kubectl patch deployment "$DEPLOY_NAME" --type='json' -p="[
        {\"op\": \"replace\", \"path\": \"/spec/template/spec/containers/$CONTAINER_INDEX/command\", \"value\": [\"/bin/sh\"]},
        {\"op\": \"replace\", \"path\": \"/spec/template/spec/containers/$CONTAINER_INDEX/args\", \"value\": [\"-c\", \"sleep infinity\"]}
    ]"
  echo ""
  echo "Done. Container '$CONTAINER_NAME' is now in debug mode with 'sleep infinity'."

elif [[ "$ACTION" == "restore" ]]; then
  echo "Restoring container '$CONTAINER_NAME' in deployment '$DEPLOY_NAME'..."
  echo ""

  # Retrieve from annotations
  RESTORE_CMD=$(kubectl get deployment "$DEPLOY_NAME" -o jsonpath="{.metadata.annotations.${ANNOTATION_PREFIX}\.command}")
  RESTORE_ARGS=$(kubectl get deployment "$DEPLOY_NAME" -o jsonpath="{.metadata.annotations.${ANNOTATION_PREFIX}\.args}")

  if [[ -z "$RESTORE_CMD" ]]; then
    echo "Error: No original command found in annotation '${ANNOTATION_PREFIX}.command'."
    echo "Was this container put in debug mode with 'debug' action first?"
    exit 1
  fi

  echo "Restoring from annotations:"
  echo "  command: $RESTORE_CMD"
  echo "  args:    $RESTORE_ARGS"
  echo ""

  # Patch back to original state
  echo "Applying patch to container at index $CONTAINER_INDEX..."
  kubectl patch deployment "$DEPLOY_NAME" --type='json' -p="[
        {\"op\": \"replace\", \"path\": \"/spec/template/spec/containers/$CONTAINER_INDEX/command\", \"value\": $RESTORE_CMD},
        {\"op\": \"replace\", \"path\": \"/spec/template/spec/containers/$CONTAINER_INDEX/args\", \"value\": $RESTORE_ARGS}
    ]"
  echo ""
  echo "Done. Container '$CONTAINER_NAME' has been restored to its original configuration."

elif [[ "$ACTION" == "connect" ]]; then
  echo "Connecting to container '$CONTAINER_NAME' in deployment '$DEPLOY_NAME'..."
  echo ""

  # Find a running pod from the deployment
  POD_NAME=$(kubectl get pods -l app="$DEPLOY_NAME" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

  if [[ -z "$POD_NAME" ]]; then
    # Try using the deployment's selector
    SELECTOR=$(kubectl get deployment "$DEPLOY_NAME" -o jsonpath='{.spec.selector.matchLabels}' | jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
    POD_NAME=$(kubectl get pods -l "$SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  fi

  if [[ -z "$POD_NAME" ]]; then
    echo "Error: No pods found for deployment '$DEPLOY_NAME'"
    exit 1
  fi

  echo "Found pod: $POD_NAME"
  echo "Executing shell in container '$CONTAINER_NAME'..."
  echo ""

  kubectl exec -ti "$POD_NAME" -c "$CONTAINER_NAME" -- sh

else
  echo "Error: Unknown action '$ACTION'. Use 'debug', 'restore', or 'connect'."
  exit 1
fi
