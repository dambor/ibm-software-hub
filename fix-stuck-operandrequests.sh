#!/bin/bash

# Fix Stuck OperandRequests Script
# This script specifically targets the operandrequests blocking namespace deletion

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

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

# Function to fix operandrequests in a namespace
fix_operandrequests() {
    local namespace=$1
    
    log "Checking for OperandRequests in namespace: $namespace"
    
    # Get all operandrequests
    local operandrequests=$(oc get operandrequests -n "$namespace" -o name 2>/dev/null || true)
    
    if [[ -z "$operandrequests" ]]; then
        log "No OperandRequests found in namespace: $namespace"
        return 0
    fi
    
    log "Found OperandRequests in $namespace:"
    oc get operandrequests -n "$namespace" 2>/dev/null || true
    
    # Remove finalizers from each OperandRequest
    for request in $operandrequests; do
        log "Removing finalizers from: $request"
        
        # Remove the specific finalizer that's blocking
        oc patch "$request" -n "$namespace" --type='json' -p='[{"op": "remove", "path": "/metadata/finalizers"}]' 2>/dev/null || {
            log_warning "Failed to remove finalizers array, trying individual finalizer removal"
            oc patch "$request" -n "$namespace" --type='json' -p='[{"op": "remove", "path": "/metadata/finalizers/0"}]' 2>/dev/null || true
        }
        
        # Alternative method - set finalizers to empty array
        oc patch "$request" -n "$namespace" --type='merge' -p='{"metadata":{"finalizers":[]}}' 2>/dev/null || true
        
        log_success "Processed: $request"
    done
    
    # Force delete any remaining operandrequests
    log "Force deleting any remaining OperandRequests..."
    for request in $operandrequests; do
        oc delete "$request" -n "$namespace" --force --grace-period=0 2>/dev/null || true
    done
    
    # Wait a moment for changes to propagate
    sleep 5
    
    # Check if any operandrequests remain
    local remaining=$(oc get operandrequests -n "$namespace" -o name 2>/dev/null || true)
    if [[ -n "$remaining" ]]; then
        log_warning "Some OperandRequests still remain:"
        oc get operandrequests -n "$namespace" 2>/dev/null || true
        return 1
    else
        log_success "All OperandRequests cleared from namespace: $namespace"
        return 0
    fi
}

# Function to fix all stuck namespaces
fix_all_stuck_namespaces() {
    local stuck_namespaces=("cpd-instance" "cpd-operators" "ibm-common-services")
    
    log "Fixing OperandRequests in all stuck namespaces..."
    
    for namespace in "${stuck_namespaces[@]}"; do
        if oc get namespace "$namespace" &>/dev/null; then
            fix_operandrequests "$namespace"
        else
            log "Namespace $namespace does not exist, skipping..."
        fi
    done
}

# Function to manually force namespace deletion after fixing operandrequests
force_namespace_deletion() {
    local namespace=$1
    
    log "Attempting to force delete namespace: $namespace"
    
    # Remove kubernetes finalizer from namespace
    oc patch namespace "$namespace" --type='json' -p='[{"op": "remove", "path": "/spec/finalizers"}]' 2>/dev/null || true
    oc patch namespace "$namespace" --type='merge' -p='{"spec":{"finalizers":[]}}' 2>/dev/null || true
    
    # Try to finalize the namespace
    oc get namespace "$namespace" -o json | jq '.spec.finalizers = []' | oc replace --raw "/api/v1/namespaces/$namespace/finalize" -f - 2>/dev/null || true
    
    log "Namespace deletion command sent for: $namespace"
}

# Function to check namespace status
check_namespace_status() {
    local namespace=$1
    
    if ! oc get namespace "$namespace" &>/dev/null; then
        log_success "Namespace $namespace has been deleted"
        return 0
    fi
    
    log "Current status of namespace $namespace:"
    oc get namespace "$namespace" -o yaml | grep -A 10 "status:" || true
    
    # Check for remaining resources
    log "Checking for remaining resources blocking deletion..."
    local remaining_resources=$(oc api-resources --verbs=list --namespaced -o name 2>/dev/null | xargs -I {} oc get {} -n "$namespace" 2>/dev/null | grep -v "No resources found" || true)
    
    if [[ -n "$remaining_resources" ]]; then
        log_warning "Resources still remaining in namespace $namespace:"
        echo "$remaining_resources"
    else
        log "No resources found in namespace $namespace"
    fi
    
    return 1
}

# Main execution
main() {
    log "Starting fix for stuck OperandRequests..."
    
    # Check if we're connected to OpenShift
    if ! oc whoami &>/dev/null; then
        log_error "Not connected to OpenShift cluster"
        exit 1
    fi
    
    log "Connected to OpenShift as: $(oc whoami)"
    
    # Fix operandrequests in all namespaces
    fix_all_stuck_namespaces
    
    # Wait a bit for changes to propagate
    sleep 10
    
    # Check status of each namespace
    local namespaces=("cpd-instance" "cpd-operators" "ibm-common-services")
    local remaining_namespaces=()
    
    for namespace in "${namespaces[@]}"; do
        if ! check_namespace_status "$namespace"; then
            remaining_namespaces+=("$namespace")
        fi
    done
    
    # If namespaces are still stuck, try force deletion
    if [[ ${#remaining_namespaces[@]} -gt 0 ]]; then
        log_warning "Some namespaces are still stuck, attempting force deletion..."
        
        for namespace in "${remaining_namespaces[@]}"; do
            force_namespace_deletion "$namespace"
        done
        
        # Final check after 30 seconds
        log "Waiting 30 seconds for namespace deletion to complete..."
        sleep 30
        
        local final_check_failed=false
        for namespace in "${remaining_namespaces[@]}"; do
            if oc get namespace "$namespace" &>/dev/null; then
                log_error "Namespace $namespace is still present"
                final_check_failed=true
            else
                log_success "Namespace $namespace has been deleted"
            fi
        done
        
        if [[ "$final_check_failed" == "true" ]]; then
            log_error "Some namespaces could not be deleted. Manual intervention may be required."
            exit 1
        fi
    fi
    
    log_success "All target namespaces have been successfully processed!"
}

# Run the main function
main "$@"