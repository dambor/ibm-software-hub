#!/bin/bash

set -euo pipefail

# Configuration
OPERATORS_NS="cpd-operators"
INSTANCE_NS="cpd-instance"

echo "Minimal IBM Software Hub Installation"
echo "====================================="

# Get IBM entitlement key
if [[ -z "${IBM_ENTITLEMENT_KEY:-}" ]]; then
    echo "Enter your IBM Entitlement Key:"
    read -s IBM_ENTITLEMENT_KEY
    echo
fi

# Clean up
echo "Cleaning up existing resources..."
oc delete namespace "$OPERATORS_NS" "$INSTANCE_NS" ibm-common-services --ignore-not-found=true

# Wait for cleanup
echo "Waiting for cleanup..."
sleep 30

# Update pull secret
echo "Updating pull secret..."
docker_config=$(echo -n "cp:$IBM_ENTITLEMENT_KEY" | base64 -w 0 2>/dev/null || echo -n "cp:$IBM_ENTITLEMENT_KEY" | base64)
oc get secret/pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/current-pull-secret.json
jq --arg server "cp.icr.io" --arg auth "$docker_config" --arg email "cp" '.auths[$server] = {"auth": $auth, "email": $email}' /tmp/current-pull-secret.json > /tmp/new-pull-secret.json
oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson=/tmp/new-pull-secret.json

# Create namespaces
echo "Creating namespaces..."
oc create namespace "$OPERATORS_NS"
oc create namespace "$INSTANCE_NS"

# Install operator
echo "Installing IBM Software Hub operator..."
cat << EOY | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cpd-operator-group
  namespace: $OPERATORS_NS
spec:
  targetNamespaces:
  - $OPERATORS_NS
  - $INSTANCE_NS
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: namespace-scope
  namespace: $OPERATORS_NS
data:
  namespaces: "$INSTANCE_NS"
  watchNamespaces: "$OPERATORS_NS,$INSTANCE_NS"
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cpd-platform-operator
  namespace: $OPERATORS_NS
spec:
  channel: v6.1
  installPlanApproval: Automatic
  name: cpd-platform-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOY

echo "Installation started. Check status with:"
echo "oc get csv -n $OPERATORS_NS"
echo "oc get pods -n $OPERATORS_NS"
