#!/bin/bash

# IBM Software Hub Complete Cleanup Script
# This script performs a thorough cleanup of IBM Software Hub installation

set -e

# Configuration
OPERATORS_NAMESPACE="cpd-operators"
INSTANCE_NAMESPACE="cpd-instance"
COMMON_SERVICES_NAMESPACE="ibm-common-services"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Logging functions
log() {
    echo -e "${CYAN}[INFO]${NC} $*"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $*"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*"
}

# Function to wait for namespace deletion
wait_for_namespace_deletion() {
    local namespace=$1
    local max_wait=300  # 5 minutes
    local wait_time=0
    
    log "Waiting for namespace '$namespace' to be deleted..."
    
    while [[ $wait_time -lt $max_wait ]]; do
        if ! oc get namespace "$namespace" &>/dev/null; then
            log_success "Namespace '$namespace' deleted successfully"
            return 0
        fi
        sleep 10
        wait_time=$((wait_time + 10))
        log "Still waiting for namespace '$namespace'... (${wait_time}s elapsed)"
    done
    
    log_warning "Namespace '$namespace' deletion timed out after ${max_wait}s"
    return 1
}

# Function to force delete resources with finalizers
force_delete_resources() {
    local namespace=$1
    
    log "Force deleting resources with finalizers in namespace: $namespace"
    
    # Remove finalizers from common problematic resources
    local resource_types=("ibmcpd" "operandrequest" "operandregistry" "commonservice" "operandbindinfo")
    
    for resource_type in "${resource_types[@]}"; do
        log "Checking for $resource_type resources..."
        local resources=$(oc get "$resource_type" -n "$namespace" -o name 2>/dev/null || true)
        
        for resource in $resources; do
            log "Removing finalizers from $resource"
            oc patch "$resource" -n "$namespace" --type='merge' -p='{"metadata":{"finalizers":[]}}' 2>/dev/null || true
        done
    done
}

# Function to delete all resources in namespace
delete_all_namespace_resources() {
    local namespace=$1
    
    if ! oc get namespace "$namespace" &>/dev/null; then
        log "Namespace '$namespace' does not exist, skipping..."
        return 0
    fi
    
    log "Deleting all resources in namespace: $namespace"
    
    # Delete IBM Software Hub custom resources first
    log "Deleting IBM Software Hub CRs..."
    oc delete ibmcpd --all -n "$namespace" --ignore-not-found=true --timeout=60s &
    
    # Delete OperandRequests
    log "Deleting OperandRequests..."
    oc delete operandrequest --all -n "$namespace" --ignore-not-found=true --timeout=60s &
    
    # Delete OperandRegistry
    log "Deleting OperandRegistry..."
    oc delete operandregistry --all -n "$namespace" --ignore-not-found=true --timeout=60s &
    
    # Delete CommonService
    log "Deleting CommonService..."
    oc delete commonservice --all -n "$namespace" --ignore-not-found=true --timeout=60s &
    
    # Wait for background deletions
    wait
    
    # Force delete resources with finalizers
    force_delete_resources "$namespace"
    
    # Delete operators
    log "Deleting subscriptions..."
    oc delete subscription --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    
    log "Deleting CSVs..."
    oc delete csv --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    
    # Delete remaining resources
    log "Deleting remaining resources..."
    oc delete all --all -n "$namespace" --ignore-not-found=true --timeout=120s || true
    oc delete pvc --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    oc delete configmap --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    oc delete secret --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    oc delete serviceaccount --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    oc delete role --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
    oc delete rolebinding --all -n "$namespace" --ignore-not-found=true --timeout=60s || true
}

# Function to force delete namespace
force_delete_namespace() {
    local namespace=$1
    
    log "Force deleting namespace: $namespace"
    
    # Delete all resources first
    delete_all_namespace_resources "$namespace"
    
    # Try normal deletion first
    log "Attempting normal namespace deletion..."
    oc delete namespace "$namespace" --ignore-not-found=true --timeout=120s &
    local delete_pid=$!
    
    # Wait a bit for normal deletion
    sleep 30
    
    # Check if namespace still exists
    if oc get namespace "$namespace" &>/dev/null; then
        log_warning "Normal deletion taking too long, attempting force delete..."
        
        # Kill the background delete if it's still running
        kill $delete_pid 2>/dev/null || true
        
        # Remove finalizers from namespace
        log "Removing finalizers from namespace..."
        oc patch namespace "$namespace" --type='merge' -p='{"metadata":{"finalizers":[]}}' 2>/dev/null || true
        oc patch namespace "$namespace" --type='merge' -p='{"spec":{"finalizers":[]}}' 2>/dev/null || true
        
        # Force delete namespace using API
        log "Force deleting namespace via API..."
        oc get namespace "$namespace" -o json | jq '.spec.finalizers = []' | oc replace --raw "/api/v1/namespaces/$namespace/finalize" -f - 2>/dev/null || true
    fi
    
    # Wait for deletion to complete
    wait_for_namespace_deletion "$namespace"
}

# Function to cleanup cluster-wide resources
cleanup_cluster_resources() {
    log "Cleaning up cluster-wide resources..."
    
    # Delete RBAC resources
    log "Deleting RBAC resources..."
    oc delete clusterrolebinding cpd-platform-rbac --ignore-not-found=true || true
    oc delete clusterrole cpd-platform-rbac --ignore-not-found=true || true
    
    # Delete webhooks that might be hanging
    log "Deleting webhooks..."
    oc delete validatingwebhookconfiguration --ignore-not-found=true -l app.kubernetes.io/name=ibm-common-services || true
    oc delete mutatingwebhookconfiguration --ignore-not-found=true -l app.kubernetes.io/name=ibm-common-services || true
    
    # Delete custom resource definitions that might be blocking
    log "Checking for blocking CRDs..."
    local crds=("ibmcpds.cpd.ibm.com" "operandrequests.operator.ibm.com" "operandregistries.operator.ibm.com" "commonservices.operator.ibm.com")
    
    for crd in "${crds[@]}"; do
        if oc get crd "$crd" &>/dev/null; then
            log "Cleaning up CRD finalizers: $crd"
            # Remove finalizers from all instances
            oc get "$crd" --all-namespaces -o name | while read resource; do
                oc patch "$resource" --type='merge' -p='{"metadata":{"finalizers":[]}}' 2>/dev/null || true
            done
        fi
    done
}

# Function to check for stuck resources
check_stuck_resources() {
    local namespace=$1
    
    if ! oc get namespace "$namespace" &>/dev/null; then
        return 0
    fi
    
    log "Checking for stuck resources in namespace: $namespace"
    
    # Check for resources in Terminating state
    local terminating_pods=$(oc get pods -n "$namespace" --field-selector=status.phase=Failed,status.phase=Unknown -o name 2>/dev/null || true)
    
    for pod in $terminating_pods; do
        log_warning "Found stuck pod: $pod"
        oc delete "$pod" -n "$namespace" --force --grace-period=0 2>/dev/null || true
    done
    
    # Check for PVCs that might be stuck
    local pvcs=$(oc get pvc -n "$namespace" -o name 2>/dev/null || true)
    for pvc in $pvcs; do
        log "Force deleting PVC: $pvc"
        oc patch "$pvc" -n "$namespace" --type='merge' -p='{"metadata":{"finalizers":[]}}' 2>/dev/null || true
        oc delete "$pvc" -n "$namespace" --force --grace-period=0 2>/dev/null || true
    done
}

# Main cleanup function
cleanup_hub() {
    log "Starting complete IBM Software Hub cleanup..."
    
    # Cleanup in order: instance -> operators -> common-services
    local namespaces=("$INSTANCE_NAMESPACE" "$OPERATORS_NAMESPACE" "$COMMON_SERVICES_NAMESPACE")
    
    for namespace in "${namespaces[@]}"; do
        if oc get namespace "$namespace" &>/dev/null; then
            log "Processing namespace: $namespace"
            
            # Check for stuck resources first
            check_stuck_resources "$namespace"
            
            # Force delete the namespace
            force_delete_namespace "$namespace"
        else
            log "Namespace '$namespace' does not exist, skipping..."
        fi
    done
    
    # Cleanup cluster-wide resources
    cleanup_cluster_resources
    
    # Final verification
    log "Final verification..."
    local remaining_namespaces=""
    for namespace in "${namespaces[@]}"; do
        if oc get namespace "$namespace" &>/dev/null; then
            remaining_namespaces="$remaining_namespaces $namespace"
        fi
    done
    
    if [[ -n "$remaining_namespaces" ]]; then
        log_warning "Some namespaces still exist:$remaining_namespaces"
        log "You may need to check for resources preventing deletion"
        
        # Show what's left
        for namespace in $remaining_namespaces; do
            log "Resources remaining in $namespace:"
            oc api-resources --verbs=list --namespaced -o name | xargs -n 1 oc get --show-kind --ignore-not-found -n "$namespace" 2>/dev/null || true
        done
        
        return 1
    else
        log_success "All IBM Software Hub namespaces have been successfully deleted!"
        return 0
    fi
}

# Interactive confirmation
confirm_cleanup() {
    echo ""
    log_warning "This will completely remove IBM Software Hub installation including:"
    echo "  - Namespace: $INSTANCE_NAMESPACE"
    echo "  - Namespace: $OPERATORS_NAMESPACE" 
    echo "  - Namespace: $COMMON_SERVICES_NAMESPACE"
    echo "  - All associated resources and data"
    echo ""
    
    read -p "Are you sure you want to proceed? (yes/no): " confirm
    case $confirm in
        [Yy][Ee][Ss])
            return 0
            ;;
        *)
            log "Cleanup cancelled"
            return 1
            ;;
    esac
}

# Help function
show_help() {
    cat << EOF
IBM Software Hub Complete Cleanup Script

This script performs a thorough cleanup of IBM Software Hub installation,
including force deletion of stuck namespaces.

USAGE:
    $0 [OPTIONS]

OPTIONS:
    --force         Skip confirmation prompt
    --help          Show this help message

WHAT IT DOES:
    ✅ Removes finalizers from stuck resources
    ✅ Force deletes all IBM Software Hub custom resources
    ✅ Deletes operators and subscriptions
    ✅ Cleans up cluster-wide RBAC and webhooks
    ✅ Force deletes namespaces if needed
    ✅ Verifies complete cleanup

EOF
}

# Main function
main() {
    local force_mode=false
    
    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case $1 in
            --force)
                force_mode=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
    
    # Validate OpenShift connection
    if ! oc whoami &>/dev/null; then
        log_error "Not logged into OpenShift cluster"
        exit 1
    fi
    
    log "Connected to OpenShift as: $(oc whoami)"
    
    # Confirm cleanup unless force mode
    if [[ "$force_mode" != "true" ]]; then
        confirm_cleanup || exit 1
    fi
    
    # Perform cleanup
    if cleanup_hub; then
        log_success "IBM Software Hub cleanup completed successfully!"
        exit 0
    else
        log_error "IBM Software Hub cleanup completed with warnings"
        exit 1
    fi
}

# Run main function
main "$@"