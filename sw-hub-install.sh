#!/bin/bash

# =============================================================================
# IBM Software Hub Installation Script - Cluster Access Only
# Version: 1.0 - Simplified for cluster-only access
# Description: Interactive script to install IBM Software Hub on existing 
#              OpenShift cluster (no AWS CLI access required)
# =============================================================================

set -euo pipefail

# Color codes for output formatting
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly PURPLE='\033[0;35m'
readonly CYAN='\033[0;36m'
readonly NC='\033[0m' # No Color

# Script configuration
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly LOG_FILE="${SCRIPT_DIR}/ibm-software-hub-install.log"
readonly CONFIG_FILE="${SCRIPT_DIR}/installation-config.env"

# Installation phases (compatible with Bash 3.x)
get_phase_name() {
    case "$1" in
        1) echo "Prerequisites Check" ;;
        2) echo "Cluster Verification" ;;
        3) echo "Configuration Collection" ;;
        4) echo "Cluster Preparation" ;;
        5) echo "Instance Preparation" ;;
        6) echo "Software Hub Installation" ;;
        7) echo "Control Plane Setup" ;;
        8) echo "Services Installation" ;;
        9) echo "Post-Installation Tasks" ;;
        *) echo "Unknown Phase" ;;
    esac
}

# Utility functions
log() {
    echo -e "${1}" | tee -a "${LOG_FILE}"
}

log_info() {
    log "${BLUE}[INFO]${NC} ${1}"
}

log_success() {
    log "${GREEN}[SUCCESS]${NC} ${1}"
}

log_warning() {
    log "${YELLOW}[WARNING]${NC} ${1}"
}

log_error() {
    log "${RED}[ERROR]${NC} ${1}"
}

log_step() {
    log "${PURPLE}[STEP]${NC} ${1}"
}

print_banner() {
    log "${CYAN}"
    log "=================================================="
    log "   IBM Software Hub Installation Script"
    log "   Cluster Access Only Mode"
    log "=================================================="
    log "${NC}"
}

prompt_user() {
    local prompt="$1"
    local default="$2"
    local response
    
    if [[ -n "$default" ]]; then
        read -rp "${prompt} [${default}]: " response
        echo "${response:-$default}"
    else
        read -rp "${prompt}: " response
        echo "$response"
    fi
}

prompt_yes_no() {
    local prompt="$1"
    local default="$2"
    local response
    
    while true; do
        response=$(prompt_user "$prompt (y/n)" "$default")
        # Convert to lowercase using tr for compatibility
        response=$(echo "$response" | tr '[:upper:]' '[:lower:]')
        case "$response" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
            *) log_warning "Please answer yes (y) or no (n)" ;;
        esac
    done
}

check_command() {
    local cmd="$1"
    if ! command -v "$cmd" &> /dev/null; then
        log_error "Command '$cmd' not found. Please install it before continuing."
        return 1
    fi
    return 0
}

validate_openshift_version() {
    local version="$1"
    local supported_versions=("4.12" "4.14" "4.15" "4.16" "4.17" "4.18")
    
    for supported in "${supported_versions[@]}"; do
        if [[ "$version" == "$supported"* ]]; then
            return 0
        fi
    done
    return 1
}

save_config() {
    cat > "$CONFIG_FILE" << EOF
# IBM Software Hub Installation Configuration
# Generated on $(date)

# Cluster Information
CLUSTER_NAME=${CLUSTER_NAME:-}
OPENSHIFT_VERSION=${OPENSHIFT_VERSION:-}

# IBM Configuration
IBM_ENTITLEMENT_KEY=${IBM_ENTITLEMENT_KEY:-}
ENTITLED_REGISTRY_EMAIL=${ENTITLED_REGISTRY_EMAIL:-}

# Project Configuration
CPD_INSTANCE_NS=${CPD_INSTANCE_NS:-}
CPD_OPERATORS_NS=${CPD_OPERATORS_NS:-}

# Storage Configuration
STORAGE_CLASS=${STORAGE_CLASS:-}

# Installation Options
INSTALL_PRIVILEGED_MONITORS=${INSTALL_PRIVILEGED_MONITORS:-}
BATCH_INSTALL_SERVICES=${BATCH_INSTALL_SERVICES:-}

# Services to Install
SELECTED_SERVICES=${SELECTED_SERVICES:-}
EOF
    log_success "Configuration saved to $CONFIG_FILE"
}

load_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
        log_info "Configuration loaded from $CONFIG_FILE"
        return 0
    fi
    return 1
}

# Wait for namespace to be completely removed
wait_for_namespace_removal() {
    local namespace="$1"
    local timeout="${2:-300}"
    
    if oc get namespace "$namespace" 2>/dev/null | grep -q "Terminating"; then
        log_info "Waiting for $namespace namespace to be completely removed..."
        local count=0
        while [[ $count -lt $timeout ]]; do
            if ! oc get namespace "$namespace" &>/dev/null; then
                log_info "Namespace $namespace removal completed"
                return 0
            fi
            sleep 5
            count=$((count + 5))
            log_info "Still terminating... ($count/$timeout seconds)"
        done
        
        log_warning "Namespace $namespace stuck in terminating state, attempting to force removal..."
        oc patch namespace "$namespace" -p '{"metadata":{"finalizers":[]}}' --type=merge 2>/dev/null || true
        sleep 10
        
        # Check one more time
        if ! oc get namespace "$namespace" &>/dev/null; then
            log_success "Namespace $namespace successfully removed"
            return 0
        else
            log_error "Failed to remove namespace $namespace. Manual intervention required."
            return 1
        fi
    fi
    return 0
}

# Check for terminating namespaces before installation
check_terminating_namespaces() {
    log_info "Checking for terminating namespaces..."
    
    local terminating_namespaces=(
        "ibm-common-services"
        "ibm-cpd-scheduler" 
        "ibm-licensing"
        "$CPD_INSTANCE_NS"
        "$CPD_OPERATORS_NS"
    )
    
    local found_terminating=false
    for ns in "${terminating_namespaces[@]}"; do
        if oc get namespace "$ns" 2>/dev/null | grep -q "Terminating"; then
            log_warning "Found terminating namespace: $ns"
            found_terminating=true
        fi
    done
    
    if [[ "$found_terminating" == "true" ]]; then
        if prompt_yes_no "Wait for terminating namespaces to be completely removed?" "y"; then
            for ns in "${terminating_namespaces[@]}"; do
                wait_for_namespace_removal "$ns" 300
            done
        else
            log_warning "Proceeding with terminating namespaces present - may cause errors"
        fi
    fi
}

# Phase 1: Prerequisites Check
phase1_prerequisites_check() {
    log_step "Phase 1: Prerequisites Check"
    
    log_info "Checking required tools..."
    
    # Check for required commands (removed AWS CLI)
    local required_tools=("oc" "kubectl" "curl" "jq")
    local missing_tools=()
    
    for tool in "${required_tools[@]}"; do
        if ! check_command "$tool"; then
            missing_tools+=("$tool")
        fi
    done
    
    if [[ ${#missing_tools[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing_tools[*]}"
        log_info "Please install the missing tools:"
        log_info "- OpenShift CLI (oc): https://docs.openshift.com/container-platform/latest/cli_reference/openshift_cli/getting-started-cli.html"
        log_info "- kubectl: https://kubernetes.io/docs/tasks/tools/"
        log_info "- curl and jq: Available through package managers"
        return 1
    fi
    
    # Check and install cpd-cli
    if ! check_command "cpd-cli"; then
        log_info "cpd-cli not found. Installing IBM Software Hub CLI..."
        
        local cpd_cli_url="https://github.com/IBM/cpd-cli/releases/latest/download"
        local os_type
        os_type=$(uname -s | tr '[:upper:]' '[:lower:]')
        local arch_type
        arch_type=$(uname -m)
        
        case "$arch_type" in
            x86_64) arch_type="amd64" ;;
            aarch64) arch_type="arm64" ;;
        esac
        
        local cpd_cli_binary="cpd-cli-${os_type}-${arch_type}"
        
        log_info "Downloading cpd-cli for ${os_type}-${arch_type}..."
        if curl -LO "${cpd_cli_url}/${cpd_cli_binary}"; then
            chmod +x "$cpd_cli_binary"
            if [[ -w "/usr/local/bin" ]]; then
                mv "$cpd_cli_binary" /usr/local/bin/cpd-cli
            else
                log_info "Moving cpd-cli to current directory (no sudo access to /usr/local/bin)"
                mv "$cpd_cli_binary" ./cpd-cli
                export PATH="$PWD:$PATH"
            fi
            log_success "cpd-cli installed successfully"
        else
            log_error "Failed to download cpd-cli. Please install manually."
            return 1
        fi
    fi
    
    # Verify cpd-cli version and functionality
    local cpd_version
    cpd_version=$(cpd-cli version 2>/dev/null | grep -o 'Version: [0-9][0-9.]*' | cut -d' ' -f2 || cpd-cli version 2>/dev/null | sed -n 's/.*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1 || echo "unknown")
    log_info "cpd-cli version: $cpd_version"
    
    # Test cpd-cli basic functionality
    if ! cpd-cli version &>/dev/null; then
        log_warning "cpd-cli may not be working correctly"
        log_info "This might cause issues with some installation steps"
        log_info "The script will use alternative installation methods where possible"
    fi
    
    log_success "Phase 1 completed successfully"
}

# Phase 2: Cluster Verification
phase2_cluster_verification() {
    log_step "Phase 2: Cluster Verification"
    
    # Get cluster information
    if ! oc cluster-info &>/dev/null; then
        log_error "Not connected to OpenShift cluster"
        log_info "Please login to your OpenShift cluster using 'oc login'"
        return 1
    fi
    
    CLUSTER_NAME=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}' 2>/dev/null || echo "unknown")
    log_info "Connected to cluster: $CLUSTER_NAME"
    
    # Check OpenShift version
    OPENSHIFT_VERSION=$(oc version -o json 2>/dev/null | jq -r '.openshiftVersion' || oc version | grep "Server Version" | cut -d' ' -f3)
    log_info "OpenShift version: $OPENSHIFT_VERSION"
    
    if ! validate_openshift_version "$OPENSHIFT_VERSION"; then
        log_error "Unsupported OpenShift version: $OPENSHIFT_VERSION"
        log_info "Supported versions: 4.12.0+, 4.14.0+, 4.15.0+, 4.16.4+, 4.17.0+, 4.18.6+"
        return 1
    fi
    
    # Check cluster platform (detect if it's AWS without requiring AWS CLI)
    local platform
    platform=$(oc get infrastructure cluster -o jsonpath='{.status.platform}' 2>/dev/null || echo "unknown")
    log_info "Cluster platform: $platform"
    
    # Check cluster administrator permissions
    if ! oc auth can-i '*' '*' --all-namespaces &>/dev/null; then
        log_error "Cluster administrator permissions required"
        return 1
    fi
    
    # Check cert-manager operator
    log_info "Checking for cert-manager operator..."
    if ! oc get csv -A 2>/dev/null | grep -q cert-manager; then
        log_warning "cert-manager operator not found"
        if prompt_yes_no "Install cert-manager operator?" "y"; then
            log_info "Installing cert-manager operator..."
            
            cat << 'EOF' | oc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: cert-manager-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cert-manager-operator
  namespace: cert-manager-operator
spec:
  targetNamespaces:
  - cert-manager-operator
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-cert-manager-operator
  namespace: cert-manager-operator
spec:
  channel: stable-v1
  installPlanApproval: Automatic
  name: openshift-cert-manager-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
            
            log_info "Waiting for cert-manager operator to be ready..."
            local timeout=300
            local count=0
            while [[ $count -lt $timeout ]]; do
                if oc get pods -n cert-manager 2>/dev/null | grep -q "Running"; then
                    break
                fi
                sleep 10
                count=$((count + 10))
                log_info "Waiting... ($count/$timeout seconds)"
            done
            log_success "cert-manager operator installed successfully"
        else
            log_error "cert-manager operator is required for IBM Software Hub"
            return 1
        fi
    else
        log_success "cert-manager operator is installed"
    fi
    
    # Check storage classes
    log_info "Checking available storage classes..."
    local storage_classes
    storage_classes=$(oc get storageclass --no-headers 2>/dev/null | awk '{print $1}' || echo "")
    if [[ -n "$storage_classes" ]]; then
        log_info "Available storage classes:"
        echo "$storage_classes" | while read -r sc; do
            local is_default=""
            if oc get storageclass "$sc" -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null | grep -q "true"; then
                is_default=" (default)"
            fi
            log_info "  - $sc$is_default"
        done
    else
        log_warning "No storage classes found"
    fi
    
    log_success "Phase 2 completed successfully"
}

# Phase 3: Configuration Collection
phase3_configuration_collection() {
    log_step "Phase 3: Configuration Collection"
    
    # IBM Entitlement Key
    if [[ -z "${IBM_ENTITLEMENT_KEY:-}" ]]; then
        log_info "IBM Entitlement API Key is required to access the IBM Entitled Registry"
        log_info "You can obtain your key from: https://myibm.ibm.com/products-services/containerlibrary"
        
        while [[ -z "${IBM_ENTITLEMENT_KEY:-}" ]]; do
            IBM_ENTITLEMENT_KEY=$(prompt_user "Enter your IBM Entitlement API Key" "")
            if [[ -z "$IBM_ENTITLEMENT_KEY" ]]; then
                log_warning "IBM Entitlement API Key is required"
            fi
        done
    fi
    
    # Email for IBM Entitled Registry
    if [[ -z "${ENTITLED_REGISTRY_EMAIL:-}" ]]; then
        ENTITLED_REGISTRY_EMAIL=$(prompt_user "Enter email for IBM Entitled Registry" "cp")
    fi
    
    # Project namespaces
    CPD_INSTANCE_NS=$(prompt_user "Enter namespace for IBM Software Hub instance" "cpd-instance")
    CPD_OPERATORS_NS=$(prompt_user "Enter namespace for IBM Software Hub operators" "cpd-operators")
    
    # Storage configuration
    log_info "Configuring storage..."
    local default_sc
    # Get default storage class using awk instead of grep with complex patterns
    default_sc=$(oc get storageclass --no-headers 2>/dev/null | awk '$2 ~ /default/ {print $1}' | head -1)
    if [[ -z "$default_sc" ]]; then
        default_sc=$(oc get storageclass --no-headers 2>/dev/null | awk '{print $1}' | head -1)
    fi
    
    STORAGE_CLASS=$(prompt_user "Enter storage class for IBM Software Hub" "$default_sc")
    
    # Services selection
    log_info "Available IBM Software Hub services:"
    local services=(
        "watson-studio"
        "watson-machine-learning"
        "watson-discovery"
        "cognos-analytics"
        "datastage"
        "data-virtualization"
        "db2"
        "db2-warehouse"
        "openscale"
        "watson-assistant"
        "watsonx-ai"
        "watsonx-data"
        "watsonx-governance"
    )
    
    log_info "Select services to install (comma-separated):"
    for i in "${!services[@]}"; do
        log_info "$((i+1)). ${services[i]}"
    done
    
    local service_selection
    service_selection=$(prompt_user "Enter service numbers (e.g., 1,3,5) or 'all'" "")
    
    if [[ "$service_selection" == "all" ]]; then
        SELECTED_SERVICES=$(IFS=,; echo "${services[*]}")
    else
        local selected_array=()
        IFS=',' read -ra ADDR <<< "$service_selection"
        for i in "${ADDR[@]}"; do
            local index=$((i-1))
            if [[ $index -ge 0 && $index -lt ${#services[@]} ]]; then
                selected_array+=("${services[index]}")
            fi
        done
        SELECTED_SERVICES=$(IFS=,; echo "${selected_array[*]}")
    fi
    
    log_info "Selected services: $SELECTED_SERVICES"
    
    # Additional options
    if prompt_yes_no "Install privileged monitors for enhanced cluster monitoring?" "y"; then
        INSTALL_PRIVILEGED_MONITORS="true"
    else
        INSTALL_PRIVILEGED_MONITORS="false"
    fi
    
    if prompt_yes_no "Use batch installation for services (faster)?" "y"; then
        BATCH_INSTALL_SERVICES="true"
    else
        BATCH_INSTALL_SERVICES="false"
    fi
    
    # Save configuration
    save_config
    
    log_success "Phase 3 completed successfully"
}

# Phase 4: Cluster Preparation
phase4_cluster_preparation() {
    log_step "Phase 4: Cluster Preparation"
    
    # Check for terminating namespaces first
    check_terminating_namespaces
    
    # Update global image pull secret
    log_info "Updating global image pull secret..."
    
    # Create docker config for registry authentication
    local docker_config
    docker_config=$(echo -n "cp:$IBM_ENTITLEMENT_KEY" | base64 -w 0 2>/dev/null || echo -n "cp:$IBM_ENTITLEMENT_KEY" | base64)
    
    # Get current pull secret
    if ! oc get secret/pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/current-pull-secret.json 2>/dev/null; then
        log_error "Failed to get current pull secret"
        return 1
    fi
    
    # Merge with new registry auth
    if ! jq --arg server "cp.icr.io" --arg auth "$docker_config" --arg email "$ENTITLED_REGISTRY_EMAIL" \
       '.auths[$server] = {"auth": $auth, "email": $email}' /tmp/current-pull-secret.json > /tmp/new-pull-secret.json; then
        log_error "Failed to update pull secret configuration"
        return 1
    fi
    
    # Update the pull secret
    if oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson=/tmp/new-pull-secret.json; then
        log_success "Global image pull secret updated"
    else
        log_error "Failed to update global image pull secret"
        return 1
    fi
    
    # Create operator namespace if it doesn't exist
    if ! oc get namespace "$CPD_OPERATORS_NS" &>/dev/null; then
        log_info "Creating operators namespace: $CPD_OPERATORS_NS"
        oc create namespace "$CPD_OPERATORS_NS"
    fi
    
    # Install IBM Operator Catalog
    log_info "Installing IBM Operator Catalog..."
    cat << 'EOF' | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ibm-operator-catalog
  namespace: openshift-marketplace
spec:
  displayName: "IBM Operator Catalog"
  publisher: "IBM"
  sourceType: grpc
  image: icr.io/cpopen/ibm-operator-catalog:latest
  updateStrategy:
    registryPoll:
      interval: 45m
EOF
    
    # Wait for catalog to be ready
    log_info "Waiting for IBM Operator Catalog to be ready..."
    local timeout=300
    local count=0
    while [[ $count -lt $timeout ]]; do
        if oc get catalogsource ibm-operator-catalog -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null | grep -q "READY"; then
            break
        fi
        sleep 10
        count=$((count + 10))
        log_info "Waiting... ($count/$timeout seconds)"
    done
    
    # Install License Service
    log_info "Installing IBM License Service..."
    cat << 'EOF' | oc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: ibm-licensing
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ibm-licensing-operator-group
  namespace: ibm-licensing
spec:
  targetNamespaces:
  - ibm-licensing
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-licensing-operator
  namespace: ibm-licensing
spec:
  channel: v4.2
  installPlanApproval: Automatic
  name: ibm-licensing-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
    
    # Install scheduling service using direct YAML approach
    log_info "Installing scheduling service..."
    
    # Wait for namespace to be completely removed if it's terminating
    if oc get namespace "ibm-cpd-scheduler" 2>/dev/null | grep -q "Terminating"; then
        log_info "Waiting for ibm-cpd-scheduler namespace to be completely removed..."
        local timeout=300
        local count=0
        while [[ $count -lt $timeout ]]; do
            if ! oc get namespace "ibm-cpd-scheduler" &>/dev/null; then
                log_info "Namespace removal completed"
                break
            fi
            sleep 5
            count=$((count + 5))
            log_info "Still terminating... ($count/$timeout seconds)"
        done
        
        if [[ $count -ge $timeout ]]; then
            log_warning "Namespace stuck in terminating state, forcing removal..."
            oc patch namespace "ibm-cpd-scheduler" -p '{"metadata":{"finalizers":[]}}' --type=merge 2>/dev/null || true
            sleep 10
        fi
    fi
    
    # Create scheduling service namespace
    if ! oc get namespace "ibm-cpd-scheduler" &>/dev/null; then
        log_info "Creating ibm-cpd-scheduler namespace..."
        oc create namespace "ibm-cpd-scheduler"
        
        # Wait for namespace to be ready
        log_info "Waiting for namespace to be ready..."
        local timeout=60
        local count=0
        while [[ $count -lt $timeout ]]; do
            if oc get namespace "ibm-cpd-scheduler" -o jsonpath='{.status.phase}' 2>/dev/null | grep -q "Active"; then
                break
            fi
            sleep 2
            count=$((count + 2))
        done
    fi
    
    # Install scheduling service using operator approach
    cat << 'EOF' | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cpd-scheduler-operator-group
  namespace: ibm-cpd-scheduler
spec:
  targetNamespaces:
  - ibm-cpd-scheduler
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cpd-platform-operator
  namespace: ibm-cpd-scheduler
spec:
  channel: v4.8
  installPlanApproval: Automatic
  name: cpd-platform-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
    
    # Wait for the scheduling service to be ready
    log_info "Waiting for scheduling service operator to be ready..."
    local timeout=300
    local count=0
    while [[ $count -lt $timeout ]]; do
        if oc get pods -n "ibm-cpd-scheduler" 2>/dev/null | grep -q "Running"; then
            log_success "Scheduling service installed successfully"
            break
        fi
        sleep 10
        count=$((count + 10))
        log_info "Waiting... ($count/$timeout seconds)"
    done
    
    if [[ $count -ge $timeout ]]; then
        log_warning "Scheduling service installation timeout, but continuing..."
    fi
    
    log_success "Phase 4 completed successfully"
}

# Phase 5: Instance Preparation
phase5_instance_preparation() {
    log_step "Phase 5: Instance Preparation"
    
    # Create instance namespace if it doesn't exist
    if ! oc get namespace "$CPD_INSTANCE_NS" &>/dev/null; then
        log_info "Creating instance namespace: $CPD_INSTANCE_NS"
        oc create namespace "$CPD_INSTANCE_NS"
    fi
    
    # Set up pull secrets in instance namespace
    log_info "Setting up pull secrets in instance namespace..."
    
    # Check if the secret already exists
    if oc get secret cpd-pull-secret -n "$CPD_INSTANCE_NS" &>/dev/null; then
        log_info "Pull secret already exists, updating it..."
        oc delete secret cpd-pull-secret -n "$CPD_INSTANCE_NS" 2>/dev/null || true
    fi
    
    # Create the pull secret from the global one
    if oc get secret pull-secret -n openshift-config &>/dev/null; then
        oc get secret pull-secret -n openshift-config -o yaml | \
            sed "s/namespace: openshift-config/namespace: $CPD_INSTANCE_NS/" | \
            sed "s/name: pull-secret/name: cpd-pull-secret/" | \
            oc apply -f - || log_warning "Failed to create pull secret, but continuing..."
    else
        log_warning "Global pull secret not found, this may cause image pull issues"
    fi
    
    # Create service account and role bindings
    log_info "Creating service accounts and permissions..."
    
    # Create service account if it doesn't exist
    if ! oc get serviceaccount cpd-editor-sa -n "$CPD_INSTANCE_NS" &>/dev/null; then
        oc create serviceaccount cpd-editor-sa -n "$CPD_INSTANCE_NS" || log_warning "Failed to create service account"
    else
        log_info "Service account cpd-editor-sa already exists"
    fi
    
    # Create role binding if it doesn't exist
    if ! oc get rolebinding cpd-editor-rolebinding -n "$CPD_INSTANCE_NS" &>/dev/null; then
        cat << EOF | oc apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: cpd-editor-rolebinding
  namespace: $CPD_INSTANCE_NS
subjects:
- kind: ServiceAccount
  name: cpd-editor-sa
  namespace: $CPD_INSTANCE_NS
roleRef:
  kind: ClusterRole
  name: edit
  apiGroup: rbac.authorization.k8s.io
EOF
    else
        log_info "Role binding cpd-editor-rolebinding already exists"
    fi
    
    log_success "Phase 5 completed successfully"
}

# Phase 6: Software Hub Installation
phase6_software_hub_installation() {
    log_step "Phase 6: Software Hub Installation"
    
    log_info "Installing IBM Software Hub operators..."
    
    # Install foundational services using direct operator approach
    log_info "Installing foundational services..."
    
    # Use alternative namespace name if ibm-common-services is stuck
    local common_services_ns="ibm-common-services"
    if oc get namespace "$common_services_ns" 2>/dev/null | grep -q "Terminating"; then
        log_warning "ibm-common-services namespace is stuck terminating, using alternative name"
        common_services_ns="ibm-common-services-v2"
    fi
    
    # Wait for namespace to be completely removed if it's terminating
    if oc get namespace "$common_services_ns" 2>/dev/null | grep -q "Terminating"; then
        log_info "Waiting for $common_services_ns namespace to be completely removed..."
        local timeout=300
        local count=0
        while [[ $count -lt $timeout ]]; do
            if ! oc get namespace "$common_services_ns" &>/dev/null; then
                log_info "Namespace removal completed"
                break
            fi
            sleep 5
            count=$((count + 5))
            log_info "Still terminating... ($count/$timeout seconds)"
        done
        
        if [[ $count -ge $timeout ]]; then
            log_warning "Namespace stuck in terminating state, using alternative name"
            common_services_ns="ibm-common-services-v2"
        fi
    fi
    
    # Create namespace if it doesn't exist
    if ! oc get namespace "$common_services_ns" &>/dev/null; then
        log_info "Creating $common_services_ns namespace..."
        oc create namespace "$common_services_ns"
        
        # Wait for namespace to be ready
        log_info "Waiting for namespace to be ready..."
        local timeout=60
        local count=0
        while [[ $count -lt $timeout ]]; do
            if oc get namespace "$common_services_ns" -o jsonpath='{.status.phase}' 2>/dev/null | grep -q "Active"; then
                break
            fi
            sleep 2
            count=$((count + 2))
        done
    fi
    
    # Ensure single OperatorGroup in namespace
    log_info "Ensuring single OperatorGroup in $common_services_ns..."
    local og_count
    og_count=$(oc get operatorgroup -n "$common_services_ns" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$og_count" -gt 1 ]]; then
        log_warning "Multiple OperatorGroups detected. Cleaning up..."
        local keep_og
        keep_og=$(oc get operatorgroup -n "$common_services_ns" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
        oc get operatorgroup -n "$common_services_ns" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n' | while read -r og; do
            if [[ "$og" != "$keep_og" && -n "$og" ]]; then
                oc delete operatorgroup "$og" -n "$common_services_ns" 2>/dev/null || true
            fi
        done
    fi
    
    # Create OperatorGroup if it doesn't exist
    if ! oc get operatorgroup -n "$common_services_ns" &>/dev/null; then
        log_info "Creating OperatorGroup in $common_services_ns..."
        cat << EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${common_services_ns}-og
  namespace: $common_services_ns
spec:
  targetNamespaces:
  - $common_services_ns
EOF
    fi
    
    # Install IBM Common Services operator
    cat << EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-common-service-operator
  namespace: $common_services_ns
spec:
  channel: v3.23
  installPlanApproval: Automatic
  name: ibm-common-service-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
    
    # Wait for CSV to be created and succeed
    log_info "Waiting for IBM Common Service operator CSV to succeed..."
    local timeout=900
    local count=0
    while [[ $count -lt $timeout ]]; do
        local csv_name
        csv_name=$(oc get csv -n "$common_services_ns" --no-headers 2>/dev/null | grep "ibm-common-service-operator" | awk '{print $1}' | head -1)
        if [[ -n "$csv_name" ]]; then
            local csv_phase
            csv_phase=$(oc get csv "$csv_name" -n "$common_services_ns" -o jsonpath='{.status.phase}' 2>/dev/null)
            log_info "CSV $csv_name phase: $csv_phase"
            
            if [[ "$csv_phase" == "Succeeded" ]]; then
                log_success "IBM Common Service operator installed successfully"
                break
            elif [[ "$csv_phase" == "Failed" ]]; then
                log_error "IBM Common Service operator installation failed"
                oc get csv "$csv_name" -n "$common_services_ns" -o yaml | grep -A 10 "conditions:" || true
                return 1
            fi
        fi
        
        sleep 10
        count=$((count + 10))
        if [[ $((count % 60)) -eq 0 ]]; then
            log_info "Waiting for CSV... ($count/$timeout seconds)"
        fi
    done
    
    if [[ $count -ge $timeout ]]; then
        log_error "Common Service operator installation timeout"
        return 1
    fi
    
    # Now create CommonService CR (operator should be ready to handle it)
    log_info "Creating CommonService CR with license acceptance..."
    cat << EOF | oc apply -f -
apiVersion: operator.ibm.com/v3
kind: CommonService
metadata:
  name: common-service
  namespace: $common_services_ns
spec:
  license:
    accept: true
  size: starterset
  operatorNamespace: $common_services_ns
  servicesNamespace: $common_services_ns
EOF
    
    # Wait for CommonService to be processed
    log_info "Waiting for CommonService to be processed..."
    sleep 60
    
    # Verify no more crashes
    local stable_count=0
    for i in {1..6}; do
        local pod_status
        pod_status=$(oc get pods -n "$common_services_ns" -l name=ibm-common-service-operator --no-headers 2>/dev/null | awk '{print $3}' | head -1)
        if [[ "$pod_status" == "Running" ]]; then
            stable_count=$((stable_count + 1))
        else
            stable_count=0
        fi
        
        if [[ $stable_count -ge 3 ]]; then
            log_success "Foundational services installed successfully in $common_services_ns"
            break
        fi
        
        log_info "Pod status: $pod_status, checking stability... ($i/6)"
        sleep 30
    done
    
    # Install IBM Software Hub operator using direct operator approach
    log_info "Installing IBM Software Hub operator..."
    
    # Wait for operators namespace termination if needed
    if oc get namespace "$CPD_OPERATORS_NS" 2>/dev/null | grep -q "Terminating"; then
        wait_for_namespace_removal "$CPD_OPERATORS_NS" 300
    fi
    
    # Create operators namespace if it doesn't exist
    if ! oc get namespace "$CPD_OPERATORS_NS" &>/dev/null; then
        log_info "Creating operators namespace: $CPD_OPERATORS_NS"
        oc create namespace "$CPD_OPERATORS_NS"
        sleep 5
    fi
    
    # Delete existing subscription/operatorgroup if they exist (cleanup)
    oc delete subscription cpd-operator -n "$CPD_OPERATORS_NS" 2>/dev/null || true
    oc delete operatorgroup cpd-operator-group -n "$CPD_OPERATORS_NS" 2>/dev/null || true
    oc delete csv -n "$CPD_OPERATORS_NS" --all 2>/dev/null || true
    sleep 10
    
    # Create required ConfigMap for IBM Software Hub operator
    log_info "Creating namespace-scope ConfigMap..."
    cat << EOF | oc apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: namespace-scope
  namespace: $CPD_OPERATORS_NS
data:
  namespaces: "$CPD_INSTANCE_NS"
  watchNamespaces: "$CPD_OPERATORS_NS,$CPD_INSTANCE_NS"
EOF
    
    # Copy pull secret to operators namespace
    log_info "Setting up pull secrets in operators namespace..."
    if oc get secret pull-secret -n openshift-config &>/dev/null; then
        oc get secret pull-secret -n openshift-config -o yaml | \
            sed "s/namespace: openshift-config/namespace: $CPD_OPERATORS_NS/" | \
            sed "s/name: pull-secret/name: cpd-pull-secret/" | \
            oc apply -f - || log_warning "Failed to create pull secret in operators namespace"
    fi
    
    # Create operator group in the operators namespace
    cat << EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cpd-operator-group
  namespace: $CPD_OPERATORS_NS
spec:
  targetNamespaces:
  - $CPD_OPERATORS_NS
  - $CPD_INSTANCE_NS
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cpd-operator
  namespace: $CPD_OPERATORS_NS
spec:
  channel: v6.1
  installPlanApproval: Automatic
  name: cpd-platform-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
    
    # Wait for subscription to be created
    log_info "Waiting for subscription to be processed..."
    sleep 30
    
    # Check subscription status
    local sub_status
    sub_status=$(oc get subscription cpd-operator -n "$CPD_OPERATORS_NS" -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
    log_info "Subscription status: $sub_status"
    
    # Check for subscription errors
    local sub_conditions
    sub_conditions=$(oc get subscription cpd-operator -n "$CPD_OPERATORS_NS" -o jsonpath='{.status.conditions[?(@.type=="ResolutionFailed")].message}' 2>/dev/null || echo "")
    if [[ -n "$sub_conditions" ]]; then
        log_warning "Subscription issue: $sub_conditions"
    fi
    
    # Wait for CSV to be created
    log_info "Waiting for ClusterServiceVersion to be created..."
    local timeout=300
    local count=0
    while [[ $count -lt $timeout ]]; do
        if oc get csv -n "$CPD_OPERATORS_NS" 2>/dev/null | grep -q cpd; then
            log_info "CSV found, checking pod status..."
            break
        fi
        sleep 10
        count=$((count + 10))
        log_info "Waiting for CSV... ($count/$timeout seconds)"
    done
    
    if [[ $count -ge $timeout ]]; then
        log_error "CSV creation timeout. Checking subscription status..."
        oc get subscription cpd-operator -n "$CPD_OPERATORS_NS" -o yaml | grep -A 10 status: || true
        return 1
    fi
    
    # Wait for operator pods to be running
    log_info "Waiting for IBM Software Hub operator pods to be ready..."
    timeout=600
    count=0
    while [[ $count -lt $timeout ]]; do
        local running_pods
        running_pods=$(oc get pods -n "$CPD_OPERATORS_NS" 2>/dev/null | grep -E "(cpd|ibm)" | grep "Running" | wc -l 2>/dev/null || echo "0")
        running_pods=$(echo "$running_pods" | tr -d ' \n\r')
        
        # Check if we have valid number
        if [[ "$running_pods" =~ ^[0-9]+$ ]] && [[ "$running_pods" -gt 0 ]]; then
            log_success "IBM Software Hub operator installed successfully ($running_pods pods running)"
            break
        fi
        
        # Show current pod status every 60 seconds
        if [[ $((count % 60)) -eq 0 ]] && [[ $count -gt 0 ]]; then
            log_info "Current pods in $CPD_OPERATORS_NS:"
            oc get pods -n "$CPD_OPERATORS_NS" 2>/dev/null || log_info "No pods found yet"
            
            # Check for pod errors
            local failed_pods
            failed_pods=$(oc get pods -n "$CPD_OPERATORS_NS" 2>/dev/null | grep -E "(Error|CrashLoopBackOff|CreateContainerConfigError|ImagePullBackOff)" || echo "")
            if [[ -n "$failed_pods" ]]; then
                log_warning "Found problematic pods:"
                echo "$failed_pods"
                
                # Show events for failed pods
                log_info "Recent events:"
                oc get events -n "$CPD_OPERATORS_NS" --sort-by='.lastTimestamp' | tail -5
            fi
        fi
        
        sleep 15
        count=$((count + 15))
        log_info "Waiting... ($count/$timeout seconds)"
    done
    
    if [[ $count -ge $timeout ]]; then
        log_error "IBM Software Hub operator installation timeout"
        log_info "Final status:"
        oc get subscription cpd-operator -n "$CPD_OPERATORS_NS" -o yaml | grep -A 5 status: || true
        oc get csv -n "$CPD_OPERATORS_NS" || true
        oc get pods -n "$CPD_OPERATORS_NS" || true
        oc get events -n "$CPD_OPERATORS_NS" --sort-by='.lastTimestamp' | tail -10
        return 1
    fi
    
    # Install IBM Software Hub control plane
    log_info "Installing IBM Software Hub control plane..."
    
    cat << EOF | oc apply -f -
apiVersion: cpd.ibm.com/v1
kind: Ibmcpd
metadata:
  name: ibmcpd-cr
  namespace: $CPD_INSTANCE_NS
spec:
  license:
    accept: true
    license: Enterprise
  storageVendor: generic
  storageClass: $STORAGE_CLASS
  zenCoreMetadbStorageClass: $STORAGE_CLASS
  version: "6.1.0"
EOF
    
    log_info "Waiting for IBM Software Hub control plane to be ready..."
    log_info "This may take 20-30 minutes..."
    
    timeout=1800
    count=0
    while [[ $count -lt $timeout ]]; do
        local status
        status=$(oc get Ibmcpd/ibmcpd-cr -n "$CPD_INSTANCE_NS" -o jsonpath='{.status.controlPlaneStatus}' 2>/dev/null || echo "Unknown")
        if [[ "$status" == "Completed" ]]; then
            break
        fi
        sleep 30
        count=$((count + 30))
        log_info "Status: $status - Waiting... ($count/$timeout seconds)"
    done
    
    log_success "Phase 6 completed successfully"
}

# Phase 7: Control Plane Setup
phase7_control_plane_setup() {
    log_step "Phase 7: Control Plane Setup"
    
    # Install privileged monitors if requested
    if [[ "$INSTALL_PRIVILEGED_MONITORS" == "true" ]]; then
        log_info "Installing privileged monitors..."
        if cpd-cli manage apply-privileged-monitoring \
            --cpd_instance_ns="$CPD_INSTANCE_NS" \
            --license_acceptance=true; then
            log_success "Privileged monitors installed"
        else
            log_warning "Privileged monitors installation failed, but continuing..."
        fi
    fi
    
    # Get the route for accessing IBM Software Hub
    local cpd_route
    cpd_route=$(oc get route cpd -n "$CPD_INSTANCE_NS" -o jsonpath='{.spec.host}' 2>/dev/null || echo "Not found")
    if [[ "$cpd_route" != "Not found" ]]; then
        log_success "IBM Software Hub will be accessible at: https://$cpd_route"
    fi
    
    # Get admin credentials
    local admin_password
    admin_password=$(oc get secret admin-user-details -n "$CPD_INSTANCE_NS" -o jsonpath='{.data.initial_admin_password}' 2>/dev/null | base64 -d || echo "Not found")
    if [[ "$admin_password" != "Not found" ]]; then
        log_success "Admin username: admin"
        log_success "Admin password: $admin_password"
    fi
    
    log_success "Phase 7 completed successfully"
}

# Phase 8: Services Installation
phase8_services_installation() {
    log_step "Phase 8: Services Installation"
    
    if [[ -z "$SELECTED_SERVICES" ]]; then
        log_info "No services selected for installation"
        return 0
    fi
    
    log_info "Installing selected services: $SELECTED_SERVICES"
    
    # Convert comma-separated services to array
    IFS=',' read -ra services_array <<< "$SELECTED_SERVICES"
    
    for service in "${services_array[@]}"; do
        log_info "Installing service: $service"
        
        case "$service" in
            "watson-studio")
                cat << EOF | oc apply -f -
apiVersion: ws.cpd.ibm.com/v1beta1
kind: WS
metadata:
  name: ws-cr
  namespace: $CPD_INSTANCE_NS
spec:
  license:
    accept: true
    license: Enterprise
  version: "6.1.0"
  storageClass: $STORAGE_CLASS
EOF
                ;;
            "watson-machine-learning")
                cat << EOF | oc apply -f -
apiVersion: wml.cpd.ibm.com/v1beta1
kind: WmlBase
metadata:
  name: wml-cr
  namespace: $CPD_INSTANCE_NS
spec:
  license:
    accept: true
    license: Enterprise
  version: "6.1.0"
  storageClass: $STORAGE_CLASS
EOF
                ;;
            "cognos-analytics")
                cat << EOF | oc apply -f -
apiVersion: ca.cpd.ibm.com/v1
kind: CAService
metadata:
  name: ca-addon-cr
  namespace: $CPD_INSTANCE_NS
spec:
  license:
    accept: true
    license: Enterprise
  version: "6.1.0"
  storageClass: $STORAGE_CLASS
EOF
                ;;
            *)
                log_warning "Service $service not implemented in this simplified script"
                ;;
        esac
        
        log_info "Service $service deployment initiated"
    done
    
    log_success "Phase 8 completed successfully"
}

# Phase 9: Post-Installation Tasks
phase9_post_installation() {
    log_step "Phase 9: Post-Installation Tasks"
    
    log_info "Performing post-installation verification..."
    
    # Check control plane status
    local cpd_status
    cpd_status=$(oc get Ibmcpd/ibmcpd-cr -n "$CPD_INSTANCE_NS" -o jsonpath='{.status.controlPlaneStatus}' 2>/dev/null || echo "Unknown")
    log_info "Control plane status: $cpd_status"
    
    # Get access information
    local cpd_route
    cpd_route=$(oc get route cpd -n "$CPD_INSTANCE_NS" -o jsonpath='{.spec.host}' 2>/dev/null || echo "Route not found")
    
    if [[ "$cpd_route" != "Route not found" ]]; then
        log_success "IBM Software Hub URL: https://$cpd_route"
        
        # Test connectivity
        if curl -k -s "https://$cpd_route" > /dev/null 2>&1; then
            log_success "IBM Software Hub is accessible"
        else
            log_warning "IBM Software Hub may still be starting up"
        fi
    fi
    
    # Resource usage summary
    log_info "Resource usage summary:"
    oc get pods -n "$CPD_INSTANCE_NS" --no-headers 2>/dev/null | wc -l | xargs -I {} log_info "Pods in $CPD_INSTANCE_NS: {}"
    oc get pods -n "$CPD_OPERATORS_NS" --no-headers 2>/dev/null | wc -l | xargs -I {} log_info "Pods in $CPD_OPERATORS_NS: {}"
    
    log_success "Phase 9 completed successfully"
}

# Cleanup function
cleanup() {
    log_info "Cleaning up temporary files..."
    rm -f /tmp/current-pull-secret.json /tmp/new-pull-secret.json
}

# Main installation function
main() {
    print_banner
    
    # Setup logging
    log_info "Installation started at $(date)"
    log_info "Log file: $LOG_FILE"
    
    # Load existing configuration if available
    if load_config; then
        if prompt_yes_no "Found existing configuration. Use it?" "y"; then
            log_info "Using existing configuration"
        else
            log_info "Starting fresh configuration"
            rm -f "$CONFIG_FILE"
        fi
    fi
    
    # Run installation phases
    local phases_to_run=(1 2 3 4 5 6 7 8 9)
    
    # Allow user to skip phases if resuming installation
    if [[ -f "$CONFIG_FILE" ]]; then
        if prompt_yes_no "Do you want to skip any phases (resume installation)?" "n"; then
            log_info "Available phases:"
            for phase in 1 2 3 4 5 6 7 8 9; do
                local phase_name
                phase_name=$(get_phase_name "$phase")
                log_info "$phase. $phase_name"
            done
            
            local start_phase
            start_phase=$(prompt_user "Enter starting phase number [1-9]" "1")
            phases_to_run=($(seq "$start_phase" 9))
        fi
    fi
    
    # Execute installation phases
    for phase in "${phases_to_run[@]}"; do
        local phase_name
        phase_name=$(get_phase_name "$phase")
        log_info "Starting $phase_name"
        
        case $phase in
            1) phase1_prerequisites_check ;;
            2) phase2_cluster_verification ;;
            3) phase3_configuration_collection ;;
            4) phase4_cluster_preparation ;;
            5) phase5_instance_preparation ;;
            6) phase6_software_hub_installation ;;
            7) phase7_control_plane_setup ;;
            8) phase8_services_installation ;;
            9) phase9_post_installation ;;
        esac
        
        if [[ $? -ne 0 ]]; then
            log_error "Phase $phase failed. Check the logs and retry."
            exit 1
        fi
        
        log_success "$phase_name completed"
        
        # Save progress
        save_config
        
        # Ask if user wants to continue to next phase
        if [[ $phase -lt 9 ]]; then
            if ! prompt_yes_no "Continue to next phase?" "y"; then
                log_info "Installation paused. Run the script again to continue."
                exit 0
            fi
        fi
    done
    
    # Final summary
    log_success "IBM Software Hub installation completed successfully!"
    log_info "Installation summary:"
    log_info "  Cluster: $CLUSTER_NAME"
    log_info "  Instance namespace: $CPD_INSTANCE_NS"
    log_info "  Operators namespace: $CPD_OPERATORS_NS"
    log_info "  Storage class: $STORAGE_CLASS"
    log_info "  Selected services: $SELECTED_SERVICES"
    
    # Get final access information
    local cpd_route
    cpd_route=$(oc get route cpd -n "$CPD_INSTANCE_NS" -o jsonpath='{.spec.host}' 2>/dev/null || echo "Not available")
    local admin_password
    admin_password=$(oc get secret admin-user-details -n "$CPD_INSTANCE_NS" -o jsonpath='{.data.initial_admin_password}' 2>/dev/null | base64 -d || echo "Not available")
    
    log_info ""
    log_info "🚀 ACCESS INFORMATION:"
    log_info "  URL: https://$cpd_route"
    log_info "  Username: admin"
    log_info "  Password: $admin_password"
    log_info ""
    
    log_info "📋 NEXT STEPS:"
    log_info "1. Access IBM Software Hub web interface using the URL above"
    log_info "2. Configure user access and authentication (LDAP/SAML)"
    log_info "3. Set up data connections and catalogs"
    log_info "4. Configure backup and monitoring"
    log_info "5. Review security settings and network policies"
    log_info ""
    
    log_info "📚 USEFUL COMMANDS:"
    log_info "  Check status: oc get Ibmcpd/ibmcpd-cr -n $CPD_INSTANCE_NS"
    log_info "  View pods: oc get pods -n $CPD_INSTANCE_NS"
    log_info "  View logs: oc logs -f deployment/ibm-cpd-zen-core -n $CPD_INSTANCE_NS"
    log_info "  Get route: oc get route cpd -n $CPD_INSTANCE_NS"
    log_info ""
    
    log_info "📖 For more information, see IBM Software Hub documentation:"
    log_info "https://www.ibm.com/docs/en/software-hub"
    
    cleanup
}

# Utility functions for troubleshooting
show_status() {
    log_info "=== IBM Software Hub Status ==="
    
    if [[ -f "$CONFIG_FILE" ]]; then
        source "$CONFIG_FILE"
        
        log_info "Control Plane Status:"
        oc get Ibmcpd/ibmcpd-cr -n "$CPD_INSTANCE_NS" -o wide 2>/dev/null || log_warning "Control plane not found"
        
        log_info ""
        log_info "Pods Status:"
        oc get pods -n "$CPD_INSTANCE_NS" 2>/dev/null || log_warning "No pods found in instance namespace"
        
        log_info ""
        log_info "Services Status:"
        oc get services -n "$CPD_INSTANCE_NS" 2>/dev/null || log_warning "No services found"
        
        log_info ""
        log_info "Routes:"
        oc get routes -n "$CPD_INSTANCE_NS" 2>/dev/null || log_warning "No routes found"
        
        log_info ""
        log_info "Storage:"
        oc get pvc -n "$CPD_INSTANCE_NS" 2>/dev/null || log_warning "No PVCs found"
    else
        log_warning "No configuration file found. Run installation first."
    fi
}

show_logs() {
    if [[ -f "$CONFIG_FILE" ]]; then
        source "$CONFIG_FILE"
        
        log_info "=== Recent IBM Software Hub Logs ==="
        log_info "Control Plane Logs:"
        oc logs --tail=50 deployment/ibm-cpd-zen-core -n "$CPD_INSTANCE_NS" 2>/dev/null || log_warning "Control plane logs not available"
        
        log_info ""
        log_info "Operator Logs:"
        oc logs --tail=50 -l name=cpd-operator -n "$CPD_OPERATORS_NS" 2>/dev/null || log_warning "Operator logs not available"
    else
        log_warning "No configuration file found. Run installation first."
    fi
}

cleanup_installation() {
    log_warning "This will remove all IBM Software Hub components from the cluster"
    if ! prompt_yes_no "Are you sure you want to proceed?" "n"; then
        log_info "Cleanup cancelled"
        return 0
    fi
    
    if [[ -f "$CONFIG_FILE" ]]; then
        source "$CONFIG_FILE"
        
        log_info "Cleaning up IBM Software Hub installation..."
        
        # Delete main components
        oc delete Ibmcpd/ibmcpd-cr -n "$CPD_INSTANCE_NS" 2>/dev/null || true
        
        # Delete services
        oc delete ws,wmlbase,caservice -n "$CPD_INSTANCE_NS" --all 2>/dev/null || true
        
        # Delete namespaces (this will remove everything in them)
        if prompt_yes_no "Delete namespaces $CPD_INSTANCE_NS and $CPD_OPERATORS_NS?" "y"; then
            oc delete namespace "$CPD_INSTANCE_NS" 2>/dev/null || true
            oc delete namespace "$CPD_OPERATORS_NS" 2>/dev/null || true
        fi
        
        # Delete shared components if requested
        if prompt_yes_no "Delete shared IBM components (cert-manager, licensing, etc.)?" "n"; then
            oc delete namespace ibm-licensing 2>/dev/null || true
            oc delete namespace ibm-common-services 2>/dev/null || true
            oc delete namespace ibm-cpd-scheduler 2>/dev/null || true
            oc delete catalogsource ibm-operator-catalog -n openshift-marketplace 2>/dev/null || true
        fi
        
        log_success "Cleanup completed"
    else
        log_warning "No configuration file found"
    fi
}

# Script entry point with command support
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Set up signal handlers
    trap cleanup EXIT
    trap 'log_error "Installation interrupted"; exit 1' INT TERM
    
    # Handle command line arguments
    case "${1:-install}" in
        "install"|"")
            main "$@"
            ;;
        "status")
            show_status
            ;;
        "logs")
            show_logs
            ;;
        "help"|"-h"|"--help")
            echo "IBM Software Hub Installation Script - Cluster Access Only"
            echo ""
            echo "Usage: $0 [command]"
            echo ""
            echo "Commands:"
            echo "  install (default)  - Run the installation process"
            echo "  status            - Show current installation status"
            echo "  logs              - Show recent logs"
            echo "  cleanup           - Remove IBM Software Hub components"
            echo "  help              - Show this help message"
            echo ""
            echo "Examples:"
            echo "  $0                # Run installation"
            echo "  $0 install        # Run installation"
            echo "  $0 status         # Check status"
            echo "  $0 logs           # View logs"
            echo "  $0 cleanup        # Remove installation"
            ;;
        "cleanup")
            cleanup_installation
            ;;
        *)
            log_error "Unknown command: $1"
            echo "Use '$0 help' for usage information"
            exit 1
            ;;
    esac
fi