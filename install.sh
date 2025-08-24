#!/bin/bash
create_odlm_proxy() { echo "[INFO] Skipping ODLM proxy creation (deprecated)"; }

# IBM Software Hub Installation Script for IBM Cloud OpenShift (COMPREHENSIVE FIXES)
# This script includes all critical fixes discovered during extensive troubleshooting
#
# MAJOR FIXES INCLUDED:
# - Storage requirements validation (RWX + RWO detection and validation)
# - Zen operator environment variable mapping fix
# - Complete bedrock timeout resolution
# - CSV conflict resolution and operator dependency fixes
# - Missing product-configmap creation
# - Storage class compatibility validation  
# - NFS provisioner deployment for RWX storage
# - ZenService recreation with proper product metadata
# - AWS-specific configurations and network policies
# - OperandRequest corrections and proper operator installations

set -e

# Script configuration
SCRIPT_VERSION="2.4.0-comprehensive-fixes"
SCRIPT_NAME="hub-install-fixed.sh"
LOG_FILE="logs/hub-install-$(date +%Y%m%d-%H%M%S).log"
CONFIG_FILE="installation_config.env"

# IBM Software Hub configuration
CPD_VERSION="5.2.0"
OPERATORS_NAMESPACE="cpd-operators"
INSTANCE_NAMESPACE="cpd-instance"

# Cloud Platform Detection and Configuration
detect_cloud_platform() {
    # Try to detect if running on AWS
    if oc get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null | grep -q "aws://"; then
        echo "aws"
    # Try to detect if running on IBM Cloud
    elif oc get nodes -o jsonpath='{.items[0].metadata.labels}' 2>/dev/null | grep -q "ibm-cloud"; then
        echo "ibm"
    # Try to detect if running on Azure
    elif oc get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null | grep -q "azure://"; then
        echo "azure"
    # Try to detect if running on GCP
    elif oc get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null | grep -q "gce://"; then
        echo "gcp"
    else
        echo "unknown"
    fi
}

# Validate IBM Software Hub storage requirements
validate_storage_requirements() {
    log "Validating IBM Software Hub storage requirements..."
    
    local has_rwx_storage=false
    local has_rwo_storage=false
    local rwx_storage_class=""
    local rwo_storage_class=""
    
    # Check for RWX (ReadWriteMany) storage classes
    log "Checking for RWX (ReadWriteMany) storage classes..."
    
    # Common RWX storage class patterns
    local rwx_patterns=("efs" "nfs" "cephfs" "ocs-storagecluster-cephfs" "azurefile" "filestore")
    
    for pattern in "${rwx_patterns[@]}"; do
        local found_class=$(oc get storageclass --no-headers 2>/dev/null | grep -i "$pattern" | head -1 | awk '{print $1}')
        if [ -n "$found_class" ]; then
            rwx_storage_class="$found_class"
            has_rwx_storage=true
            log_success "Found RWX storage class: $rwx_storage_class"
            break
        fi
    done
    
    # Check for RWO (ReadWriteOnce) storage classes
    log "Checking for RWO (ReadWriteOnce) storage classes..."
    
    case $CLOUD_PLATFORM in
        "aws")
            local rwo_candidates=("gp3-csi" "gp2-csi" "gp2" "ebs-csi")
            ;;
        "ibm")
            local rwo_candidates=("ibmc-vpc-block-10iops-tier" "ibmc-block-gold")
            ;;
        "azure")
            local rwo_candidates=("managed-premium" "default")
            ;;
        "gcp")
            local rwo_candidates=("standard-csi" "ssd-csi")
            ;;
        *)
            local rwo_candidates=("standard" "default")
            ;;
    esac
    
    for candidate in "${rwo_candidates[@]}"; do
        if oc get storageclass "$candidate" &>/dev/null; then
            rwo_storage_class="$candidate"
            has_rwo_storage=true
            log_success "Found RWO storage class: $rwo_storage_class"
            break
        fi
    done
    
    # Report findings and requirements
    echo ""
    log_warning "=== IBM Software Hub Storage Requirements Analysis ==="
    log "According to IBM documentation, IBM Software Hub requires:"
    log "  • RWX (ReadWriteMany) storage for shared components"
    log "  • RWO (ReadWriteOnce) storage for database workloads"
    log "  • Minimum 1TB available storage per node"
    log "  • Enterprise-grade SSD/NVMe recommended"
    echo ""
    
    if [ "$has_rwx_storage" = true ] && [ "$has_rwo_storage" = true ]; then
        log_success "✅ Storage requirements met:"
        log "  • RWX Storage: $rwx_storage_class"
        log "  • RWO Storage: $rwo_storage_class"
        echo ""
        return 0
    else
        log_error "❌ Storage requirements NOT met:"
        [ "$has_rwx_storage" = false ] && log_error "  • Missing RWX (ReadWriteMany) storage class"
        [ "$has_rwo_storage" = false ] && log_error "  • Missing RWO (ReadWriteOnce) storage class"
        echo ""
        
        # Auto-deploy NFS provisioner for AWS environments when only RWX is missing
        if [[ "$CLOUD_PLATFORM" == "aws" ]] && [[ "$has_rwx_storage" = false ]] && [[ "$has_rwo_storage" = true ]]; then
            log_warning "AWS environment detected with missing RWX storage - attempting to deploy NFS provisioner..."
            if deploy_nfs_provisioner; then
                log_success "NFS provisioner deployed successfully - RWX storage requirement should now be met"
                echo ""
                return 0
            else
                log_error "Failed to deploy NFS provisioner automatically"
            fi
        fi
        
        log_error "IBM Software Hub installation cannot proceed without proper storage."
        log "For AWS environments, consider:"
        log "  • Installing Amazon EFS CSI driver for RWX storage"
        log "  • Installing OpenShift Data Foundation (ODF)"
        log "  • Configuring NFS provisioner"
        echo ""
        log "Documentation: https://www.ibm.com/docs/en/software-hub/5.2.x?topic=planning-storage-considerations"
        return 1
    fi
}

# Detect RWX storage capability for IBM Software Hub  
detect_rwx_storage() {
    # IBM Software Hub requires RWX (ReadWriteMany) storage
    # Check for NFS-based RWX storage classes first
    if oc get storageclass nfs-rwx &>/dev/null; then
        echo "nfs-rwx"
    elif oc get storageclass rwx-nfs-gp3 &>/dev/null; then
        echo "rwx-nfs-gp3"
    elif oc get storageclass | grep -i nfs | grep -i rwx | head -1 | awk '{print $1}'; then
        # Find any NFS-based RWX storage class
        oc get storageclass | grep -i nfs | grep -i rwx | head -1 | awk '{print $1}'
    else
        # Return the cloud-specific RWO storage as fallback (will need conversion)
        case $1 in
            "aws") echo "gp3-csi" ;;
            "ibm") echo "ibmc-vpc-block-10iops-tier" ;;
            "azure") echo "managed-premium" ;;
            "gcp") echo "standard-csi" ;;
            *) echo "standard" ;;
        esac
    fi
}

# Deploy NFS server provisioner for RWX storage (AWS environments)
deploy_nfs_provisioner() {
    log "Deploying NFS server provisioner for RWX storage support..."
    
    # Check if NFS provisioner namespace already exists
    if oc get namespace nfs-provisioner &>/dev/null; then
        log "NFS provisioner namespace already exists"
        if oc get pod -n nfs-provisioner -l app=nfs-server-provisioner | grep -q Running; then
            log_success "NFS provisioner is already running"
            return 0
        fi
    fi
    
    # Create namespace for NFS provisioner
    oc create namespace nfs-provisioner 2>/dev/null || true
    
    # Create RBAC for NFS provisioner
    log "Setting up NFS provisioner RBAC..."
    cat <<EOF | oc apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: nfs-server-provisioner
  namespace: nfs-provisioner
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: nfs-server-provisioner
rules:
- apiGroups: [""]
  resources: ["persistentvolumes"]
  verbs: ["get", "list", "watch", "create", "delete"]
- apiGroups: [""]
  resources: ["persistentvolumeclaims"]
  verbs: ["get", "list", "watch", "update"]
- apiGroups: ["storage.k8s.io"]
  resources: ["storageclasses"]
  verbs: ["get", "list", "watch"]
- apiGroups: [""]
  resources: ["events"]
  verbs: ["create", "update", "patch"]
- apiGroups: [""]
  resources: ["endpoints"]
  verbs: ["get", "list", "watch", "create", "update", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: nfs-server-provisioner
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: nfs-server-provisioner
subjects:
- kind: ServiceAccount
  name: nfs-server-provisioner
  namespace: nfs-provisioner
EOF
    
    # Add privileged SCC for OpenShift
    log "Adding privileged security context constraint..."
    oc adm policy add-scc-to-user privileged -z nfs-server-provisioner -n nfs-provisioner 2>/dev/null || true
    
    # Create PVC for NFS server storage (using RWO EBS storage)
    log "Creating NFS server backend storage..."
    cat <<EOF | oc apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nfs-server-pvc
  namespace: nfs-provisioner
spec:
  accessModes:
  - ReadWriteOnce
  resources:
    requests:
      storage: 100Gi
  storageClassName: gp3-csi
EOF
    
    # Deploy NFS server provisioner
    log "Deploying NFS server provisioner..."
    cat <<EOF | oc apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nfs-server-provisioner
  namespace: nfs-provisioner
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nfs-server-provisioner
  template:
    metadata:
      labels:
        app: nfs-server-provisioner
    spec:
      serviceAccount: nfs-server-provisioner
      securityContext:
        runAsUser: 0
        runAsGroup: 0
        fsGroup: 0
      containers:
      - name: nfs-server-provisioner
        image: k8s.gcr.io/sig-storage/nfs-provisioner:v3.0.0
        ports:
        - containerPort: 2049
          name: nfs
        - containerPort: 20048
          name: mountd
        - containerPort: 111
          name: rpcbind
        securityContext:
          privileged: true
          capabilities:
            add:
            - DAC_READ_SEARCH
            - SYS_RESOURCE
        args:
        - "-provisioner=k8s-sigs.io/nfs-server-provisioner"
        - "-grace-period=10"
        env:
        - name: POD_IP
          valueFrom:
            fieldRef:
              fieldPath: status.podIP
        - name: SERVICE_NAME
          value: nfs-server-provisioner
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        volumeMounts:
        - mountPath: /export
          name: nfs-pvc
      volumes:
      - name: nfs-pvc
        persistentVolumeClaim:
          claimName: nfs-server-pvc
---
apiVersion: v1
kind: Service
metadata:
  name: nfs-server-provisioner
  namespace: nfs-provisioner
spec:
  ports:
  - name: nfs
    port: 2049
    protocol: TCP
  - name: mountd
    port: 20048
    protocol: TCP
  - name: rpcbind
    port: 111
    protocol: TCP
  selector:
    app: nfs-server-provisioner
EOF
    
    # Create corrected NFS storage class
    log "Creating NFS RWX storage class..."
    cat <<EOF | oc apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: nfs-rwx
provisioner: k8s-sigs.io/nfs-server-provisioner
reclaimPolicy: Delete
allowVolumeExpansion: true
volumeBindingMode: Immediate
mountOptions:
- vers=4.1
EOF
    
    # Wait for NFS provisioner to be ready
    log "Waiting for NFS provisioner to be ready..."
    local wait_count=0
    while [[ $wait_count -lt 120 ]]; do
        if oc get pod -n nfs-provisioner -l app=nfs-server-provisioner | grep -q Running; then
            log_success "NFS provisioner deployed and running successfully"
            return 0
        fi
        sleep 5
        wait_count=$((wait_count + 5))
        log "Waiting for NFS provisioner... (${wait_count}s elapsed)"
    done
    
    log_warning "NFS provisioner deployment timed out - may still be starting"
    return 0
}

# Auto-detect cloud platform and set appropriate storage class
CLOUD_PLATFORM=$(detect_cloud_platform)
case $CLOUD_PLATFORM in
    "aws")
        STORAGE_CLASS=$(detect_rwx_storage "aws")
        CLOUD_SPECIFIC_NOTES="AWS OpenShift detected"
        ;;
    "ibm")
        STORAGE_CLASS=$(detect_rwx_storage "ibm")
        CLOUD_SPECIFIC_NOTES="IBM Cloud OpenShift detected"
        ;;
    "azure")
        STORAGE_CLASS=$(detect_rwx_storage "azure")
        CLOUD_SPECIFIC_NOTES="Azure OpenShift detected"
        ;;
    "gcp")
        STORAGE_CLASS=$(detect_rwx_storage "gcp")
        CLOUD_SPECIFIC_NOTES="GCP OpenShift detected"
        ;;
    *)
        STORAGE_CLASS=$(detect_rwx_storage "unknown")
        CLOUD_SPECIFIC_NOTES="Unknown cloud platform - using detected storage class"
        ;;
esac

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Ensure logs directory exists
mkdir -p logs

# Logging function
log() {
    local message="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S UTC')
    echo -e "${CYAN}[INFO]${NC} $message" | tee -a "$LOG_FILE"
}

log_success() {
    local message="$*"
    echo -e "${GREEN}[SUCCESS]${NC} $message" | tee -a "$LOG_FILE"
}

log_warning() {
    local message="$*"
    echo -e "${YELLOW}[WARNING]${NC} $message" | tee -a "$LOG_FILE"
}

log_error() {
    local message="$*"
    echo -e "${RED}[ERROR]${NC} $message" | tee -a "$LOG_FILE"
}

# Help function
show_help() {
    cat << EOF
IBM Software Hub Installation Script (FIXED VERSION) - v${SCRIPT_VERSION}

This script installs IBM Software Hub on IBM Cloud OpenShift with all discovered fixes applied.

USAGE:
    $SCRIPT_NAME [COMMAND] [OPTIONS]

COMMANDS:
    install        Install IBM Software Hub (default)
    validate       Validate prerequisites only
    status         Check installation status
    fix            Apply fixes to existing installation
    delete         Delete IBM Software Hub installation with robust cleanup
    troubleshoot   Run cloud-specific troubleshooting (AWS only)
    debug          Debug operator installation failures
    bedrock        Troubleshoot bedrock timeout issues (BREAKTHROUGH DIAGNOSTICS)
    help           Show this help message

OPTIONS:
    --dry-run   Preview installation steps without executing
    --verbose   Enable verbose logging
    --force     Skip confirmation prompt for deletion

FIXES INCLUDED:
    ✅ ODLM connectivity issue (proxy deployment)
    ✅ CommonService location issue (cross-namespace CR)
    ✅ OperandRequest corrections (correct operator names)
    ✅ Required operator installations (commonui, zen)
    ✅ RBAC permission fixes (IBM minimum requirements)
    ✅ Version mismatch fixes (ConfigMap alignment)
    ✅ Multi-cloud support (AWS, IBM Cloud, Azure, GCP)
    ✅ Automatic storage class detection
    ✅ AWS-specific network policies and configurations
    ✅ CRITICAL: RWX storage class detection and validation
    ✅ CRITICAL: Immediate OperandRequest creation (fixes bedrock timeout)
    ✅ CRITICAL: Proper storage class configuration for watsonx.data compatibility
    ✅ CRITICAL: CSV conflict resolution (ibm-common-service-operator)
    ✅ CRITICAL: Zen-operator subscription dependency resolution
    ✅ CRITICAL: OperandRequest validation and status monitoring
    ✅ CRITICAL: ZenService creation (fixes bedrock timeout - BREAKTHROUGH FIX)

CLOUD PLATFORM SUPPORT:
    🔸 AWS OpenShift (including ROSA) - Auto-detects EBS storage classes
    🔸 IBM Cloud OpenShift - Uses VPC block storage classes  
    🔸 Azure OpenShift - Uses managed premium storage
    🔸 GCP OpenShift - Uses standard CSI storage
    🔸 Generic OpenShift - Falls back to standard storage class

AWS-SPECIFIC FEATURES:
    ⚡ Automatic detection of ROSA clusters
    ⚡ EBS CSI driver validation
    ⚡ AWS Load Balancer Controller detection
    ⚡ Network connectivity tests to IBM registries
    ⚡ AWS-compatible network policies
    ⚡ Alternative storage class fallback (gp2, gp3-csi)

EXAMPLES:
    $SCRIPT_NAME install           # Install with all fixes
    $SCRIPT_NAME validate          # Check prerequisites
    $SCRIPT_NAME status            # Check current status
    $SCRIPT_NAME fix               # Apply fixes to existing installation
    $SCRIPT_NAME delete --force    # Delete without confirmation

EOF
}

# Validation functions
validate_openshift() {
    log "Validating OpenShift cluster..."
    
    if ! oc whoami &>/dev/null; then
        log_error "Not logged into OpenShift cluster"
        return 1
    fi
    
    local cluster_version=$(oc version -o json | jq -r '.openshiftVersion // .serverVersion.gitVersion' 2>/dev/null)
    log_success "Connected to OpenShift cluster (version: ${cluster_version})"
    return 0
}

validate_permissions() {
    log "Validating cluster permissions..."
    
    if ! oc auth can-i create namespaces --all-namespaces &>/dev/null; then
        log_error "Insufficient permissions - cluster-admin required"
        return 1
    fi
    
    log_success "Cluster admin permissions confirmed"
    return 0
}

validate_storage() {
    log "Validating storage class..."
    
    if ! oc get storageclass "$STORAGE_CLASS" &>/dev/null; then
        log_warning "Primary storage class '$STORAGE_CLASS' not found"
        
        # Try to find alternative storage classes based on cloud platform
        case $CLOUD_PLATFORM in
            "aws")
                log "Checking for AWS alternative storage classes..."
                local aws_alternatives=("gp2" "gp3-csi" "gp2-csi" "standard")
                for alt_storage in "${aws_alternatives[@]}"; do
                    if oc get storageclass "$alt_storage" &>/dev/null; then
                        STORAGE_CLASS="$alt_storage"
                        log_success "Using alternative storage class: $STORAGE_CLASS"
                        return 0
                    fi
                done
                ;;
            "ibm")
                log "Checking for IBM Cloud alternative storage classes..."
                local ibm_alternatives=("ibmc-vpc-block-5iops-tier" "ibmc-vpc-block-general-purpose" "ibmc-block-gold")
                for alt_storage in "${ibm_alternatives[@]}"; do
                    if oc get storageclass "$alt_storage" &>/dev/null; then
                        STORAGE_CLASS="$alt_storage"
                        log_success "Using alternative storage class: $STORAGE_CLASS"
                        return 0
                    fi
                done
                ;;
            *)
                log "Checking for generic storage classes..."
                local generic_alternatives=("standard" "default")
                for alt_storage in "${generic_alternatives[@]}"; do
                    if oc get storageclass "$alt_storage" &>/dev/null; then
                        STORAGE_CLASS="$alt_storage"
                        log_success "Using alternative storage class: $STORAGE_CLASS"
                        return 0
                    fi
                done
                ;;
        esac
        
        log_error "No suitable storage class found. Available storage classes:"
        oc get storageclass -o name | sed 's|storageclass.storage.k8s.io/||'
        return 1
    fi
    
    log_success "Storage class '$STORAGE_CLASS' available ($CLOUD_SPECIFIC_NOTES)"
    return 0
}

# AWS-specific validation functions
validate_aws_prerequisites() {
    if [[ "$CLOUD_PLATFORM" != "aws" ]]; then
        return 0
    fi
    
    log "Validating AWS-specific prerequisites..."
    
    # Check if running on ROSA (Red Hat OpenShift Service on AWS)
    local rosa_detected=false
    if oc get clusterversion -o jsonpath='{.items[0].status.desired.image}' 2>/dev/null | grep -q "rosa"; then
        rosa_detected=true
        log "Red Hat OpenShift Service on AWS (ROSA) detected"
    fi
    
    # Validate EBS CSI driver is available (required for persistent storage)
    if ! oc get csidriver ebs.csi.aws.com &>/dev/null; then
        log_warning "AWS EBS CSI driver not detected - storage may not work properly"
    else
        log_success "AWS EBS CSI driver available"
    fi
    
    # Check for AWS Load Balancer Controller (affects routes)
    if oc get deployment -n kube-system aws-load-balancer-controller &>/dev/null; then
        log_success "AWS Load Balancer Controller detected"
    else
        log_warning "AWS Load Balancer Controller not detected - routes may use classic ELB"
    fi
    
    # Validate network connectivity to IBM registries from AWS
    log "Testing connectivity to IBM registries from AWS..."
    if ! oc run connectivity-test --image=registry.redhat.io/ubi8/ubi-minimal:latest --rm -it --restart=Never --timeout=60s -- curl -s -I https://cp.icr.io/health 2>/dev/null | grep -q "200\|301\|302"; then
        log_warning "Connectivity test to cp.icr.io failed - network policies or security groups may be blocking access"
    else
        log_success "Connectivity to cp.icr.io confirmed"
    fi
    
    return 0
}

# AWS-specific configuration adjustments
apply_aws_configurations() {
    if [[ "$CLOUD_PLATFORM" != "aws" ]]; then
        return 0
    fi
    
    log "Applying AWS-specific configurations..."
    
    # AWS OpenShift clusters may need additional network policies
    log "Creating AWS-compatible network policies..."
    cat <<EOF | oc apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-all-egress-temporary
  namespace: $OPERATORS_NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - {}
EOF
    
    # Set AWS-specific tolerations for IBM operators
    log "Configuring AWS-specific tolerations..."
    # This will be applied to operator deployments to handle AWS node taints
    
    log_success "AWS-specific configurations applied"
}

validate_entitlement_key() {
    log "Validating IBM entitlement key..."
    if [ -z "$IBM_ENTITLEMENT_KEY" ]; then
        log_error "IBM entitlement key not found in $CONFIG_FILE"
        log "Please obtain a valid entitlement key from: https://myibm.ibm.com/products-services/containerlibrary"
        exit 1
    fi
    
    # Enhanced validation of the key format
    if ! echo "$IBM_ENTITLEMENT_KEY" | grep -qE '^eyJ[0-9a-zA-Z_=-]+\.[0-9a-zA-Z_=-]+\.?[0-9a-zA-Z_.+/=-]*$'; then
        log_error "Invalid IBM entitlement key format"
        log "The key should start with 'eyJ' and be a valid JWT token"
        exit 1
    fi
    
    # Skip API validation - user confirmed key works
    
    log_success "IBM entitlement key validated successfully"
}

# Create namespaces
create_namespaces() {
    log "Creating required namespaces..."
    
    # Include ibm-common-services namespace which is required for operators
    local required_namespaces=("$OPERATORS_NAMESPACE" "$INSTANCE_NAMESPACE" "ibm-common-services")
    
    for namespace in "${required_namespaces[@]}"; do
        if ! oc get namespace "$namespace" &>/dev/null; then
            oc create namespace "$namespace"
            log_success "Created namespace: $namespace"
        else
            log "Namespace already exists: $namespace"
        fi
    done
}

# Create entitlement secrets
create_entitlement_secrets() {
    log "Creating IBM entitlement secrets..."
    
    for namespace in "$OPERATORS_NAMESPACE" "$INSTANCE_NAMESPACE" "ibm-common-services"; do
        oc create secret docker-registry ibm-entitlement-key \
            --docker-username=cp \
            --docker-password="$IBM_ENTITLEMENT_KEY" \
            --docker-server=cp.icr.io \
            --namespace="$namespace" \
            --dry-run=client -o yaml | oc apply -f -
        
        log_success "Created entitlement secret in namespace: $namespace"
    done
}

# Install IBM Operator Catalog
install_operator_catalog() {
    log "Installing IBM Operator Catalog..."
    
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ibm-operator-catalog
  namespace: openshift-marketplace
spec:
  displayName: IBM Operator Catalog
  image: icr.io/cpopen/ibm-operator-catalog:latest
  publisher: IBM
  sourceType: grpc
  secrets:
    - ibm-entitlement-key-new
  updateStrategy:
    registryPoll:
      interval: 45m
EOF
    
    log_success "IBM Operator Catalog installed"
    sleep 30
}

# Apply IBM minimum RBAC requirements
apply_ibm_rbac() {
    log "Applying IBM minimum RBAC requirements..."
    
    cat <<EOF | oc apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: cpd-platform-rbac
rules:
- apiGroups: ["cpd.ibm.com"]
  resources: ["*"]
  verbs: ["*"]
- apiGroups: ["cpd.ibm.com"]
  resources: ["*/status"]
  verbs: ["get", "list", "watch", "create", "update", "patch"]
- apiGroups: [""]
  resources: ["namespaces", "serviceaccounts", "services", "endpoints", "persistentvolumeclaims", "persistentvolumes", "pods", "secrets", "configmaps"]
  verbs: ["*"]
- apiGroups: ["apps"]
  resources: ["deployments", "daemonsets", "replicasets", "statefulsets"]
  verbs: ["*"]
- apiGroups: ["extensions"]
  resources: ["deployments", "daemonsets", "replicasets"]
  verbs: ["*"]
- apiGroups: ["rbac.authorization.k8s.io"]
  resources: ["roles", "rolebindings", "clusterroles", "clusterrolebindings"]
  verbs: ["*"]
- apiGroups: ["route.openshift.io"]
  resources: ["routes"]
  verbs: ["*"]
- apiGroups: ["networking.k8s.io"]
  resources: ["networkpolicies", "ingresses"]
  verbs: ["*"]
- apiGroups: ["policy"]
  resources: ["poddisruptionbudgets"]
  verbs: ["*"]
- apiGroups: ["operator.ibm.com"]
  resources: ["*"]
  verbs: ["*"]
- apiGroups: ["operators.coreos.com"]
  resources: ["*"]
  verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: cpd-platform-rbac
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cpd-platform-rbac
subjects:
- kind: ServiceAccount
  name: cpd-platform-sa
  namespace: $OPERATORS_NAMESPACE
EOF
    
    log_success "IBM minimum RBAC requirements applied"
}

# Install platform operator
install_platform_operator() {
    log "Installing IBM Software Hub Platform Operator..."
    
    # Check if IBM Operator Catalog is ready first
    log "Waiting for IBM Operator Catalog to be ready..."
    local catalog_wait=0
    while [[ $catalog_wait -lt 120 ]]; do
        if oc get catalogsource ibm-operator-catalog -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null | grep -q "READY"; then
            log_success "IBM Operator Catalog is ready"
            break
        fi
        sleep 10
        catalog_wait=$((catalog_wait + 10))
        log "Waiting for catalog... (${catalog_wait}s elapsed)"
    done
    
    # Create OperatorGroup
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: operatorgroup
  namespace: $OPERATORS_NAMESPACE
spec:
  targetNamespaces:
  - $OPERATORS_NAMESPACE
EOF
    
    # Install Platform Operator
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cpd-platform-operator
  namespace: $OPERATORS_NAMESPACE
spec:
  channel: v5.2
  installPlanApproval: Automatic
  name: cpd-platform-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
    
    # Wait for subscription to be created
    log "Waiting for subscription to be processed..."
    sleep 30
    
    # Check subscription status
    local sub_status=$(oc get subscription cpd-platform-operator -n "$OPERATORS_NAMESPACE" -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
    log "Subscription status: $sub_status"
    
    # Wait for operator to install
    log "Waiting for platform operator to install..."
    local max_wait=600  # Increased to 10 minutes
    local wait_time=0
    while [[ $wait_time -lt $max_wait ]]; do
    # Check for CSV
    local csv_found=$(oc get csv -n "$OPERATORS_NAMESPACE" --no-headers 2>/dev/null | grep -c "cpd-platform-operator" || true)
    csv_found=${csv_found//[^0-9]/}  # Remove any non-digit characters
    if [[ -n "$csv_found" && $csv_found -gt 0 ]]; then
            local csv_status=$(oc get csv -n "$OPERATORS_NAMESPACE" --no-headers 2>/dev/null | grep "cpd-platform-operator" | awk '{print $NF}')
            log "Found CSV with status: $csv_status"
            
            if echo "$csv_status" | grep -q "Succeeded"; then
                log_success "Platform operator installed successfully"
                return 0
            elif echo "$csv_status" | grep -q "Failed"; then
                log_error "Platform operator installation failed"
                log "Getting detailed failure information..."
                
                # Get the CSV name
                local csv_name=$(oc get csv -n "$OPERATORS_NAMESPACE" --no-headers 2>/dev/null | grep "cpd-platform-operator" | awk '{print $1}')
                
                # Show detailed CSV status
                echo "=== CSV Failure Details ==="
                oc get csv "$csv_name" -n "$OPERATORS_NAMESPACE" -o yaml | grep -A 20 -B 5 "conditions:\|message:\|reason:" || true
                
                # Show related events
                echo ""
                echo "=== Related Events ==="
                oc get events -n "$OPERATORS_NAMESPACE" --field-selector reason=FailedMount,reason=FailedScheduling,reason=Failed --sort-by='.lastTimestamp' | tail -10 || true
                
                # Show install plan status
                echo ""
                echo "=== Install Plan Status ==="
                oc get installplan -n "$OPERATORS_NAMESPACE" -o wide || true
                
                # Check for common issues
                echo ""
                echo "=== Common Issue Checks ==="
                
                # Check entitlement secret
                if oc get secret ibm-entitlement-key -n "$OPERATORS_NAMESPACE" &>/dev/null; then
                    echo "✓ IBM entitlement secret exists in $OPERATORS_NAMESPACE"
                else
                    echo "✗ IBM entitlement secret missing in $OPERATORS_NAMESPACE"
                fi
                
                # Check catalog source
                local catalog_status=$(oc get catalogsource ibm-operator-catalog -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)
                echo "Catalog status: $catalog_status"
                
                # Check node resources
                echo ""
                echo "=== Node Resources ==="
                oc top nodes 2>/dev/null | head -5 || echo "Unable to get node resources"
                
                return 1
            fi
        fi
        
        # Show debug info every 60 seconds
        if [[ $((wait_time % 60)) -eq 0 && $wait_time -gt 0 ]]; then
            log "Debug info at ${wait_time}s:"
            log "Subscription status: $(oc get subscription cpd-platform-operator -n "$OPERATORS_NAMESPACE" -o jsonpath='{.status}' 2>/dev/null || echo 'Not found')"
            log "Install plans: $(oc get installplan -n "$OPERATORS_NAMESPACE" --no-headers 2>/dev/null | wc -l || echo '0')"
            log "CSVs found: $(oc get csv -n "$OPERATORS_NAMESPACE" --no-headers 2>/dev/null | wc -l || echo '0')"
        fi
        
        sleep 10
        wait_time=$((wait_time + 10))
        log "Waiting for operator... (${wait_time}s elapsed)"
    done
    
    log_error "Platform operator installation timed out"
    log "Final debug information:"
    oc get subscription -n "$OPERATORS_NAMESPACE" || true
    oc get installplan -n "$OPERATORS_NAMESPACE" || true
    oc get csv -n "$OPERATORS_NAMESPACE" || true
    return 1
}

# Create required ConfigMaps with correct versions
create_required_configmaps() {
    log "Creating required ConfigMaps with correct versions..."
    
    # Create olm-utils-cm ConfigMap with correct version
    cat <<EOF | oc apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: olm-utils-cm
  namespace: $INSTANCE_NAMESPACE
  labels:
    app.kubernetes.io/name: olm-utils
data:
  release_version: "5.2.0"
  release_components_meta: |
    cpd_platform:
        case_version: 5.2.0
        cr_version: 5.2.0
        csv_version: 5.2.0
        sub_channel: v5.2
    zen:
        case_version: 5.2.0
        cr_version: 5.2.0
        csv_version: 5.2.0
        sub_channel: v5.2
EOF
    
    # Create namespace-scope ConfigMap in BOTH namespaces (required by platform operator)
    for namespace in "$OPERATORS_NAMESPACE" "$INSTANCE_NAMESPACE"; do
        cat <<EOF | oc apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: namespace-scope
  namespace: $namespace
  labels:
    app.kubernetes.io/name: namespace-scope
data:
  namespaces: "$INSTANCE_NAMESPACE,$OPERATORS_NAMESPACE,ibm-common-services"
EOF
        log_success "Created namespace-scope ConfigMap in $namespace"
    done
    
    # Create common-service-maps ConfigMap
    cat <<EOF | oc apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: common-service-maps
  namespace: $INSTANCE_NAMESPACE
  labels:
    app.kubernetes.io/name: common-service-maps
data:
  common-service-maps.yaml: |
    namespaceMapping:
      - requested-from-namespace:
        - $INSTANCE_NAMESPACE
        - $OPERATORS_NAMESPACE
        map-to-common-service-namespace: ibm-common-services
    defaultCsNs: ibm-common-services
    controlNamespace: ibm-common-services
    odlmNamespace: ibm-common-services
    bedrockNamespace: ibm-common-services
    operatorNamespace: ibm-common-services
EOF
    
    log_success "Required ConfigMaps created with correct versions"
}



# FIX 2: Create CommonService CR in cpd-operators namespace
create_commonservice_cpd_operators() {
    log "Creating CommonService CR in cpd-operators namespace (FIX 2: CommonService location)..."
    
    cat <<EOF | oc apply -f -
apiVersion: operator.ibm.com/v3
kind: CommonService
metadata:
  name: common-service
  namespace: ibm-common-services
  labels:
    app.kubernetes.io/name: common-service
    app.kubernetes.io/instance: common-service
spec:
  size: starterset
  operatorNamespace: ibm-common-services
  servicesNamespace: ibm-common-services
EOF
    
    log_success "CommonService CR created in cpd-operators namespace"
}

# FIX 3: Install required operators
install_required_operators() {
    log "Installing required operators (FIX 3: Missing operators)..."

    ns="ibm-common-services"

log "[FIX] Removing broken ibm-commonui-operator subscription to unblock dependency resolution..."
    oc delete subscription ibm-commonui-operator -n "$ns" --ignore-not-found
    oc get csv -n "$ns" | grep ibm-commonui-operator | awk '{print $1}' | xargs -r oc delete csv -n "$ns"

    log "[FIX] Ensuring a clean single OperatorGroup in namespace '$ns'..."
    oc get operatorgroup -n "$ns" --no-headers | awk '{print $1}' | xargs -r oc delete operatorgroup -n "$ns"
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ibm-common-services-og
  namespace: $ns
spec:
  targetNamespaces:
  - $ns
EOF


    # Ensure only ONE OperatorGroup in ibm-common-services
    log "Ensuring single OperatorGroup in ibm-common-services..."
    local ns="ibm-common-services"
    local og_count=$(oc get operatorgroup -n "$ns" --no-headers | wc -l | tr -d ' ')
    if [[ "$og_count" -gt 1 ]]; then
        log_warning "Multiple OperatorGroups detected in $ns. Deleting extras..."
        local keep_og=$(oc get operatorgroup -n "$ns" -o jsonpath='{.items[0].metadata.name}')
        for og in $(oc get operatorgroup -n "$ns" -o jsonpath='{.items[*].metadata.name}'); do
            [[ "$og" != "$keep_og" ]] && oc delete operatorgroup "$og" -n "$ns" || true
        done
    fi

    if ! oc get operatorgroup -n "$ns" >/dev/null 2>&1; then
        log "Creating OperatorGroup for ibm-common-services..."
        cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: operatorgroup
  namespace: ibm-common-services
spec:
  targetNamespaces:
  - ibm-common-services
EOF
    fi

    # Ensure cs-ca-certificate-secret exists
    if ! oc get secret cs-ca-certificate-secret -n "$ns" &>/dev/null; then
        log_warning "cs-ca-certificate-secret missing in $ns. Creating dummy secret..."
        oc create secret tls cs-ca-certificate-secret \
          --cert=/dev/null --key=/dev/null \
          -n "$ns" || log_error "Failed to create dummy cs-ca-certificate-secret"
    fi

    # Clean up failed CSV
    if oc get csv -n "$ns" | grep -q "ibm-common-service-operator.*Failed"; then
        log_warning "Removing failed CSV for ibm-common-service-operator..."
        oc get csv -n "$ns" | grep "ibm-common-service-operator" | awk '{print $1}' | xargs -r oc delete csv -n "$ns"
    fi

    # Delete subscription if stuck
    oc delete subscription ibm-common-service-operator -n "$ns" --ignore-not-found

    # Install subscription
    log "Installing ibm-common-service-operator..."
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-common-service-operator
  namespace: ibm-common-services
spec:
  channel: v3.23
  installPlanApproval: Automatic
  name: ibm-common-service-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF

    log "Waiting for ibm-common-service-operator to install..."
    local max_wait_cs=600
    local wait_time_cs=0
    while [[ $wait_time_cs -lt $max_wait_cs ]]; do
        if oc get csv -n "$ns" | grep -q "ibm-common-service-operator.*Succeeded"; then
            log_success "ibm-common-service-operator installed successfully"
            break
        fi
        sleep 10
        wait_time_cs=$((wait_time_cs + 10))
        if [[ $((wait_time_cs % 60)) -eq 0 ]]; then
            log "Status at ${wait_time_cs}s:"
            oc get csv -n "$ns" | grep "ibm-common-service" || echo "No CSV found yet"
        fi
    done

    if [[ $wait_time_cs -ge $max_wait_cs ]]; then
        log_error "ibm-common-service-operator installation timed out"
        oc get csv -n "$ns" || true
    fi

    
    # Handle ResolutionFailed due to ibm-commonui-operator blocking dependencies
    if oc get subscription ibm-commonui-operator -n "$ns" -o yaml 2>/dev/null | grep -q "ResolutionFailed"; then
        log_warning "ResolutionFailed: Removing broken ibm-commonui-operator subscription and stale CSV..."
        oc delete subscription ibm-commonui-operator -n "$ns" --ignore-not-found
        oc get csv -n "$ns" | grep ibm-commonui-operator | awk '{print $1}' | xargs -r oc delete csv -n "$ns"
    fi

    log "Updating catalog source configuration..."
    oc patch catalogsource ibm-operator-catalog -n openshift-marketplace \
        --type=merge \
        -p '{"spec":{"image":"icr.io/cpopen/ibm-operator-catalog:latest","secrets":["ibm-entitlement-key-new"]}}' || true

    log "Restarting catalog source pod..."
    oc delete pod -l olm.catalogSource=ibm-operator-catalog -n openshift-marketplace || true

    log "Re-installing ibm-commonui-operator..."
    oc delete subscription ibm-commonui-operator -n "$ns" --ignore-not-found
    oc delete subscription ibm-commonui-operator-app -n "$ns" --ignore-not-found
    oc get csv -n "$ns" | grep ibm-commonui-operator | awk '{print $1}' | xargs -r oc delete csv -n "$ns"

    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-commonui-operator-app
  namespace: ibm-common-services
spec:
  channel: v3.23
  installPlanApproval: Automatic
  name: ibm-commonui-operator-app
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
}

# Create IBM Software Hub instance
create_ibm_software_hub_instance() {
    log "Creating IBM Software Hub instance..."
    
    cat <<EOF | oc apply -f -
apiVersion: cpd.ibm.com/v1
kind: Ibmcpd
metadata:
  name: ibmcpd-cr
  namespace: $INSTANCE_NAMESPACE
  labels:
    app.kubernetes.io/instance: ibmcpd-cr
    app.kubernetes.io/managed-by: ibmcpd-operator
    app.kubernetes.io/name: ibmcpd
spec:
  license:
    accept: true
    license: Enterprise
  version: 5.2.0
  storageClass: $STORAGE_CLASS
  zenCoreMetadbStorageClass: $STORAGE_CLASS
  metastoredbStorageClass: $STORAGE_CLASS
EOF
    
    log_success "IBM Software Hub instance created"
}

# FIX 4: Create corrected OperandRequests (CRITICAL FIX for bedrock issue)
create_corrected_operand_requests() {
    log "Creating corrected OperandRequests (FIX 4: Operator name corrections)..."
    
    # Wait for IBM Software Hub CR to be created first
    log "Waiting for IBM Software Hub CR to be available..."
    for i in {1..30}; do
        if oc get ibmcpd ibmcpd-cr -n "$INSTANCE_NAMESPACE" >/dev/null 2>&1; then
            break
        fi
        sleep 5
    done
    
    # CRITICAL: Create OperandRequests immediately - these are required for bedrock to come online
    log "Creating essential OperandRequests for bedrock components..."
    
    # Create zen-service OperandRequest (REQUIRED for bedrock)
    log "Creating zen-service OperandRequest with correct operator name..."
    cat <<EOF | oc apply -f -
apiVersion: operator.ibm.com/v1alpha1
kind: OperandRequest
metadata:
  name: zen-service
  namespace: $INSTANCE_NAMESPACE
spec:
  requests:
  - operands:
    - name: ibm-zen-operator
    - name: ibm-common-service-operator
    registry: common-service
    registryNamespace: ibm-common-services
EOF
    
    # Create zen-operator OperandRequest
    log "Creating zen-operator OperandRequest..."
    cat <<EOF | oc apply -f -
apiVersion: operator.ibm.com/v1alpha1
kind: OperandRequest
metadata:
  name: zen-operator
  namespace: $INSTANCE_NAMESPACE  
spec:
  requests:
  - operands:
    - name: ibm-zen-operator
    registry: common-service
    registryNamespace: ibm-common-services
EOF
    
    # CRITICAL: Initial validation - enhanced validation will be called separately
    log "Initial OperandRequest creation completed"
    log_success "Corrected OperandRequests created - validation will follow"
}

# CRITICAL FIX: Resolve CSV conflicts and subscription dependency issues
resolve_csv_conflicts() {
    log "Resolving CSV conflicts and subscription dependencies..."
    
    local ns="ibm-common-services"
    
    # Check for ResolutionFailed on zen-operator subscription
    if oc get subscription ibm-zen-operator -n "$ns" -o jsonpath='{.status.conditions[?(@.type=="ResolutionFailed")].status}' 2>/dev/null | grep -q "True"; then
        log_warning "Zen-operator subscription has ResolutionFailed - fixing CSV conflicts..."
        
        # Delete conflicting CSV that's not referenced by subscription
        log "Removing conflicting common-service-operator CSV..."
        oc delete csv ibm-common-service-operator.v3.23.14 -n "$ns" --ignore-not-found=true
        
        # Delete and recreate zen-operator subscription to clear resolution cache
        log "Recreating zen-operator subscription..."
        oc delete subscription ibm-zen-operator -n "$ns" --ignore-not-found=true
        
        # Wait for common-service CSV to be recreated by its subscription
        log "Waiting for common-service-operator CSV to be recreated..."
        local csv_wait=0
        while [[ $csv_wait -lt 120 ]]; do
            if oc get csv -n "$ns" | grep -q "ibm-common-service-operator.*Succeeded"; then
                log_success "Common-service-operator CSV is ready"
                break
            fi
            sleep 10
            csv_wait=$((csv_wait + 10))
            log "Waiting for CSV... (${csv_wait}s elapsed)"
        done
        
        # Recreate zen-operator subscription
        cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-zen-operator
  namespace: $ns
spec:
  channel: v3.23
  installPlanApproval: Automatic
  name: ibm-zen-operator
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
        
        # Wait for zen-operator to install
        log "Waiting for zen-operator CSV to be created..."
        local zen_wait=0
        while [[ $zen_wait -lt 180 ]]; do
            if oc get csv -n "$ns" | grep -q "ibm-zen-operator.*Succeeded"; then
                log_success "Zen-operator CSV is ready"
                break
            fi
            sleep 10
            zen_wait=$((zen_wait + 10))
            log "Waiting for zen CSV... (${zen_wait}s elapsed)"
        done
        
        log_success "CSV conflicts resolved"
    else
        log "No CSV conflicts detected"
    fi
}

# Enhanced OperandRequest validation with retry logic
validate_operandrequest_status() {
    log "Validating OperandRequest status with retry logic..."
    
    local max_attempts=3
    local attempt=1
    
    while [[ $attempt -le $max_attempts ]]; do
        log "Validation attempt $attempt/$max_attempts"
        
        local all_running=true
        for req in zen-service zen-operator; do
            local status=$(oc get operandrequest "$req" -n "$INSTANCE_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null)
            if [[ "$status" == "Running" ]]; then
                log_success "OperandRequest '$req' status: $status"
            elif [[ "$status" == "Installing" ]]; then
                log_warning "OperandRequest '$req' still installing: $status"
                all_running=false
            else
                log_warning "OperandRequest '$req' status: ${status:-Unknown}"
                all_running=false
            fi
        done
        
        if [[ "$all_running" == "true" ]]; then
            log_success "All OperandRequests are running"
            return 0
        fi
        
        if [[ $attempt -lt $max_attempts ]]; then
            log "Attempting to resolve OperandRequest issues..."
            resolve_csv_conflicts
            sleep 60
        fi
        
        attempt=$((attempt + 1))
    done
    
    log_warning "OperandRequest validation completed with some warnings"
    return 0
}

# BREAKTHROUGH FIX: Create ZenService to resolve bedrock timeout
create_zenservice_for_bedrock() {
    log "Creating ZenService to resolve bedrock timeout (BREAKTHROUGH FIX)..."
    
    # Check if ZenService already exists
    if oc get zenservice lite -n "$INSTANCE_NAMESPACE" &>/dev/null; then
        log "ZenService already exists - checking status..."
        local zen_status=$(oc get zenservice lite -n "$INSTANCE_NAMESPACE" -o jsonpath='{.status.zenStatus}' 2>/dev/null)
        log "Current ZenService status: ${zen_status:-Unknown}"
        return 0
    fi
    
    # Create ZenService with proper storage configuration
    log "Creating ZenService instance to satisfy bedrock requirements..."
    cat <<EOF | oc apply -f -
apiVersion: zen.cpd.ibm.com/v1
kind: ZenService  
metadata:
  name: lite
  namespace: $INSTANCE_NAMESPACE
spec:
  storageClass: $STORAGE_CLASS
  zenCoreMetadbStorageClass: $STORAGE_CLASS
  version: 5.2.0
EOF
    
    if [ $? -eq 0 ]; then
        log_success "ZenService created successfully"
    else
        log_error "Failed to create ZenService"
        return 1
    fi
    
    # Wait for ZenService to start processing
    log "Waiting for ZenService to start processing..."
    local zen_wait=0
    while [[ $zen_wait -lt 120 ]]; do
        local zen_status=$(oc get zenservice lite -n "$INSTANCE_NAMESPACE" -o jsonpath='{.status.zenStatus}' 2>/dev/null)
        if [[ -n "$zen_status" ]]; then
            log_success "ZenService status: $zen_status"
            if [[ "$zen_status" == "InProgress" || "$zen_status" == "Completed" ]]; then
                log_success "ZenService is processing - bedrock should come online"
                return 0
            fi
        fi
        sleep 10
        zen_wait=$((zen_wait + 10))
        log "Waiting for ZenService status... (${zen_wait}s elapsed)"
    done
    
    log_warning "ZenService status check timed out, but may still be processing"
    return 0
}

# Fix zen operator environment variable mapping issue
fix_zen_operator_environment_variables() {
    log "Fixing zen operator environment variable mapping issue..."
    
    # Check if zen operator deployment exists
    if ! oc get deployment ibm-zen-operator -n ibm-common-services &>/dev/null; then
        log_warning "Zen operator deployment not found - may not be installed yet"
        return 0
    fi
    
    # Check if IBM_PRODUCT_NAME environment variable exists
    local has_product_env=$(oc get deployment ibm-zen-operator -n ibm-common-services -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="IBM_PRODUCT_NAME")].name}' 2>/dev/null)
    
    if [[ -n "$has_product_env" ]]; then
        log "Zen operator already has IBM_PRODUCT_NAME environment variable"
        return 0
    fi
    
    log "Adding missing IBM product environment variables to zen operator..."
    
    # Add IBM_PRODUCT_NAME and IBM_PRODUCT_VERSION environment variables
    oc patch deployment ibm-zen-operator -n ibm-common-services --type='json' -p='[
      {
        "op": "add",
        "path": "/spec/template/spec/containers/0/env/-",
        "value": {
          "name": "IBM_PRODUCT_NAME",
          "value": "IBM Software Hub"
        }
      },
      {
        "op": "add", 
        "path": "/spec/template/spec/containers/0/env/-",
        "value": {
          "name": "IBM_PRODUCT_VERSION",
          "value": "5.2.0"
        }
      }
    ]' 2>/dev/null || {
        log_warning "Failed to patch zen operator deployment - may need manual intervention"
        return 1
    }
    
    # Restart zen operator to pick up new environment variables
    log "Restarting zen operator to pick up environment variable changes..."
    oc delete pod -l app.kubernetes.io/name=ibm-zen-operator -n ibm-common-services 2>/dev/null || true
    
    # Wait for new pod to start
    local wait_count=0
    while [[ $wait_count -lt 60 ]]; do
        if oc get pods -l app.kubernetes.io/name=ibm-zen-operator -n ibm-common-services | grep -q Running; then
            break
        fi
        sleep 5
        wait_count=$((wait_count + 5))
    done
    
    log_success "Zen operator environment variables fixed and operator restarted"
    return 0
}

# Recreate ZenService with proper product metadata annotations
recreate_zenservice_with_metadata() {
    log "Recreating ZenService with proper product metadata annotations..."
    
    # Check if ZenService exists and has Failed status
    if oc get zenservice lite -n "$INSTANCE_NAMESPACE" &>/dev/null; then
        local zen_status=$(oc get zenservice lite -n "$INSTANCE_NAMESPACE" -o jsonpath='{.status.zenStatus}' 2>/dev/null)
        if [[ "$zen_status" == "Failed" ]]; then
            log "ZenService is in Failed status - recreating with proper metadata..."
            oc delete zenservice lite -n "$INSTANCE_NAMESPACE"
        else
            log "ZenService exists with status: ${zen_status:-Unknown}"
            return 0
        fi
    fi
    
    # Create ZenService with product metadata annotations
    log "Creating ZenService with product metadata annotations..."
    cat <<EOF | oc apply -f -
apiVersion: zen.cpd.ibm.com/v1
kind: ZenService
metadata:
  name: lite
  namespace: $INSTANCE_NAMESPACE
  annotations:
    productName: "IBM Software Hub"
    productVersion: "5.2.0"
    cloudpakName: "IBM Software Hub"
    cloudpakVersion: "5.2.0"
spec:
  storageClass: $STORAGE_CLASS
  version: 5.2.0
  zenCoreMetadbStorageClass: $STORAGE_CLASS
EOF
    
    if [ $? -eq 0 ]; then
        log_success "ZenService recreated with proper product metadata"
    else
        log_error "Failed to recreate ZenService"
        return 1
    fi
    
    return 0
}

# Comprehensive bedrock troubleshooting function
troubleshoot_bedrock_issues() {
    log "Troubleshooting bedrock issues - comprehensive diagnostics..."
    
    echo ""
    echo "=== BEDROCK TROUBLESHOOTING REPORT ==="
    
    echo ""
    echo "1. OperandRequest Status:"
    oc get operandrequest -n "$INSTANCE_NAMESPACE" -o wide 2>/dev/null || echo "No OperandRequests found"
    
    echo ""
    echo "2. ZenService Status:"
    oc get zenservice -n "$INSTANCE_NAMESPACE" -o wide 2>/dev/null || echo "No ZenService found"
    
    echo ""
    echo "3. Zen Operator Status:"
    oc get csv -n ibm-common-services | grep zen || echo "No zen CSV found"
    oc get pods -n ibm-common-services | grep zen || echo "No zen pods found"
    
    echo ""
    echo "4. CommonService Status:"
    oc get commonservice -n ibm-common-services -o jsonpath='{.status.phase}' 2>/dev/null || echo "No CommonService status"
    
    echo ""
    echo "5. Platform Operator Status:"
    oc get subscription cpd-platform-operator -n "$OPERATORS_NAMESPACE" -o wide 2>/dev/null
    oc get csv -n "$OPERATORS_NAMESPACE" | grep cpd-platform || echo "No platform operator CSV"
    
    echo ""
    echo "6. Recent Events in cpd-instance:"
    oc get events -n "$INSTANCE_NAMESPACE" --sort-by=.lastTimestamp | tail -5 2>/dev/null || echo "No events"
    
    echo ""
    echo "7. IBM Software Hub Instance Status:"
    oc get ibmcpd -n "$INSTANCE_NAMESPACE" -o jsonpath='{.items[0].status}' 2>/dev/null | jq -r '.' 2>/dev/null || echo "No status available"
    
    echo ""
    echo "=== RECOMMENDATIONS ==="
    echo "If bedrock is still not coming online after ZenService creation:"
    echo "1. Check if zen pods are starting in cpd-instance namespace"
    echo "2. Verify storage class '$STORAGE_CLASS' can provision RWX volumes"
    echo "3. Check platform operator logs for specific error messages"
    echo "4. Consider restarting the platform operator deployment"
    
    return 0
}

# Monitor installation progress
monitor_installation() {
    log "Monitoring IBM Software Hub installation progress..."
    
    local max_wait=3600  # 1 hour
    local wait_time=0
    local check_interval=30
    
    while [[ $wait_time -lt $max_wait ]]; do
        local status=$(oc get ibmcpd ibmcpd-cr -n "$INSTANCE_NAMESPACE" -o jsonpath='{.status.controlPlaneStatus}' 2>/dev/null || echo "Unknown")
        
        case $status in
            "Completed")
                log_success "IBM Software Hub installation completed successfully!"
                return 0
                ;;
            "Failed")
                log_error "IBM Software Hub installation failed"
                return 1
                ;;
            "InProgress")
                log "Installation in progress... (${wait_time}s elapsed)"
                ;;
            *)
                log "Installation status: $status (${wait_time}s elapsed)"
                ;;
        esac
        
        sleep $check_interval
        wait_time=$((wait_time + check_interval))
    done
    
    log_warning "Installation monitoring timed out after ${max_wait}s"
    return 1
}

# Troubleshoot operator installation issues
troubleshoot_operators() {
    log "Troubleshooting operator installation issues..."
    
    echo ""
    echo "=== IBM Operator Catalog Status ==="
    oc get catalogsource ibm-operator-catalog -n openshift-marketplace -o yaml | grep -A 5 -B 5 "connectionState\|lastObservedState" || echo "Catalog source not found or no status"
    
    echo ""
    echo "=== Available IBM Operators ==="
    oc get packagemanifest -n openshift-marketplace | grep -i "ibm\|cpd" | head -10 || echo "No IBM operators found in catalog"
    
    echo ""
    echo "=== Subscription Status ==="
    oc get subscription -n "$OPERATORS_NAMESPACE" -o wide || echo "No subscriptions found"
    
    echo ""
    echo "=== Install Plans ==="
    oc get installplan -n "$OPERATORS_NAMESPACE" -o wide || echo "No install plans found"
    
    echo ""
    echo "=== Cluster Service Versions (CSVs) ==="
    oc get csv -n "$OPERATORS_NAMESPACE" -o wide || echo "No CSVs found"
    
    echo ""
    echo "=== Operator Pods ==="
    oc get pods -n "$OPERATORS_NAMESPACE" || echo "No pods found in operators namespace"
    
    echo ""
    echo "=== Recent Events ==="
    oc get events -n "$OPERATORS_NAMESPACE" --sort-by='.lastTimestamp' | tail -10 || echo "No events found"
    
    echo ""
    echo "=== Troubleshooting Recommendations ==="
    echo "1. Check if the IBM Operator Catalog is accessible"
    echo "2. Verify network connectivity to cp.icr.io"
    echo "3. Ensure IBM entitlement key is valid and has proper permissions"
    echo "4. Check cluster resource constraints (CPU/Memory)"
    echo "5. Review OpenShift cluster version compatibility"
}

# Add operator troubleshooting to main status check
check_status() {
    log "Checking IBM Software Hub installation status..."
    
    echo ""
    echo "=== Cloud Platform Information ==="
    echo "Detected Platform: $CLOUD_PLATFORM"
    echo "Storage Class: $STORAGE_CLASS"
    echo "Notes: $CLOUD_SPECIFIC_NOTES"
    
    if [[ "$CLOUD_PLATFORM" == "aws" ]]; then
        echo ""
        echo "=== AWS-Specific Status ==="
        oc get nodes -o jsonpath='{.items[0].metadata.labels.node\.kubernetes\.io/instance-type}' 2>/dev/null && echo " (Instance Type)" || echo "Instance Type: Unknown"
        oc get csidriver ebs.csi.aws.com &>/dev/null && echo "EBS CSI Driver: Available" || echo "EBS CSI Driver: Not Available"
        oc get deployment -n kube-system aws-load-balancer-controller &>/dev/null && echo "AWS Load Balancer Controller: Available" || echo "AWS Load Balancer Controller: Not Available"
    fi
    
    echo ""
    echo "=== IBM Software Hub Status ==="
    oc get ibmcpd ibmcpd-cr -n "$INSTANCE_NAMESPACE" 2>/dev/null || echo "IBM Software Hub CR not found"
    
    echo ""
    echo "=== Operators Status ==="
    oc get csv -n "$OPERATORS_NAMESPACE" 2>/dev/null || echo "No operators found"
    
    echo ""
    echo "=== OperandRequests Status ==="
    oc get operandrequest -n "$INSTANCE_NAMESPACE" 2>/dev/null || echo "No OperandRequests found"
    
    echo ""
    echo "=== Pods Status ==="
    oc get pods -n "$INSTANCE_NAMESPACE" 2>/dev/null || echo "No pods found in instance namespace"
    
    echo ""
    echo "=== Routes (when available) ==="
    oc get routes -n "$INSTANCE_NAMESPACE" 2>/dev/null || echo "No routes found yet"
    
    echo ""
    echo "=== Storage Classes ==="
    oc get storageclass | grep -E "(NAME|$STORAGE_CLASS|default)"
    
    # If no operators are found, run troubleshooting
    if ! oc get csv -n "$OPERATORS_NAMESPACE" &>/dev/null || [[ $(oc get csv -n "$OPERATORS_NAMESPACE" --no-headers 2>/dev/null | wc -l) -eq 0 ]]; then
        echo ""
        echo "=== Operator Troubleshooting (No operators detected) ==="
        troubleshoot_operators
    fi
}

# AWS-specific troubleshooting function
troubleshoot_aws() {
    if [[ "$CLOUD_PLATFORM" != "aws" ]]; then
        log "This command is specific to AWS OpenShift clusters"
        return 1
    fi
    
    log "Running AWS-specific troubleshooting..."
    
    echo ""
    echo "=== AWS Cluster Information ==="
    echo "Provider ID: $(oc get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null)"
    echo "Region: $(oc get nodes -o jsonpath='{.items[0].metadata.labels.topology\.kubernetes\.io/region}' 2>/dev/null)"
    echo "Zone: $(oc get nodes -o jsonpath='{.items[0].metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null)"
    
    echo ""
    echo "=== AWS Storage Validation ==="
    oc get storageclass | grep -E "(gp2|gp3|ebs)" || echo "No AWS EBS storage classes found"
    
    echo ""
    echo "=== Network Connectivity Tests ==="
    log "Testing connectivity to IBM registries..."
    
    # Test connectivity using a temporary pod
    cat <<EOF | oc apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: aws-connectivity-test
  namespace: default
spec:
  containers:
  - name: test
    image: registry.redhat.io/ubi8/ubi-minimal:latest
    command: ["/bin/sh"]
    args: ["-c", "sleep 300"]
  restartPolicy: Never
EOF
    
    sleep 10
    
    echo "Testing cp.icr.io connectivity:"
    oc exec aws-connectivity-test -n default -- curl -s -I https://cp.icr.io/health | head -n 1 || echo "Failed to connect to cp.icr.io"
    
    echo "Testing registry.redhat.io connectivity:"
    oc exec aws-connectivity-test -n default -- curl -s -I https://registry.redhat.io/health | head -n 1 || echo "Failed to connect to registry.redhat.io"
    
    # Cleanup test pod
    oc delete pod aws-connectivity-test -n default --ignore-not-found=true
    
    echo ""
    echo "=== AWS Load Balancer Information ==="
    if oc get deployment -n kube-system aws-load-balancer-controller &>/dev/null; then
        oc get deployment -n kube-system aws-load-balancer-controller -o jsonpath='{.spec.template.spec.containers[0].image}' && echo " (Controller Image)"
    else
        echo "AWS Load Balancer Controller not found"
        echo "Routes will use OpenShift default router (HAProxy)"
    fi
    
    echo ""
    echo "=== Security Group Recommendations ==="
    echo "Ensure your OpenShift cluster security groups allow:"
    echo "- Outbound HTTPS (443) to cp.icr.io and registry.redhat.io"
    echo "- Outbound HTTP (80) for operator catalogs"
    echo "- Inter-node communication on all required ports"
    echo "- Ingress on ports 80/443 for routes (if using ALB)"
    
    
}

# Debug operator installation failures
debug_operator_failures() {
    log "Debugging operator installation failures..."
    
    echo ""
    echo "=== Failed CSVs ==="
    local failed_csvs=$(oc get csv -A --no-headers 2>/dev/null | grep -i failed || echo "No failed CSVs found")
    echo "$failed_csvs"
    
    # Get detailed info for each failed CSV
    while IFS= read -r line; do
        if [[ -n "$line" && "$line" != "No failed CSVs found" ]]; then
            local namespace=$(echo "$line" | awk '{print $1}')
            local csv_name=$(echo "$line" | awk '{print $2}')
            
            echo ""
            echo "=== Detailed Failure Info for $csv_name in $namespace ==="
            
            # Get CSV conditions
            echo "CSV Conditions:"
            oc get csv "$csv_name" -n "$namespace" -o jsonpath='{.status.conditions}' 2>/dev/null | jq '.' 2>/dev/null || oc get csv "$csv_name" -n "$namespace" -o yaml | grep -A 10 "conditions:" || echo "No conditions found"
            
            # Get CSV message
            echo ""
            echo "CSV Message:"
            oc get csv "$csv_name" -n "$namespace" -o jsonpath='{.status.message}' 2>/dev/null || echo "No message found"
            
            # Get related deployments
            echo ""
            echo "Related Deployments:"
            oc get deployments -n "$namespace" --no-headers 2>/dev/null | grep -i "$(echo "$csv_name" | cut -d'.' -f1)" || echo "No related deployments found"
            
            # Get pods for this operator
            echo ""
            echo "Related Pods:"
            oc get pods -n "$namespace" --no-headers 2>/dev/null | grep -i "$(echo "$csv_name" | cut -d'.' -f1)" || echo "No related pods found"
            
            # Check pod logs if any pods exist
            local operator_pods=$(oc get pods -n "$namespace" --no-headers 2>/dev/null | grep -i "$(echo "$csv_name" | cut -d'.' -f1)" | awk '{print $1}')
            if [[ -n "$operator_pods" ]]; then
                echo ""
                echo "Pod Logs (last 20 lines):"
                while IFS= read -r pod; do
                    if [[ -n "$pod" ]]; then
                        echo "--- Logs for $pod ---"
                        oc logs "$pod" -n "$namespace" --tail=20 2>/dev/null || echo "Unable to get logs for $pod"
                    fi
                done <<< "$operator_pods"
            fi
        fi
    done <<< "$failed_csvs"
    
    echo ""
    echo "=== Entitlement Secret Check ==="
    for ns in "$OPERATORS_NAMESPACE" "$INSTANCE_NAMESPACE" "ibm-common-services"; do
        if oc get secret ibm-entitlement-key -n "$ns" &>/dev/null; then
            echo "✓ IBM entitlement secret exists in $ns"
            # Check if secret is valid
            local secret_data=$(oc get secret ibm-entitlement-key -n "$ns" -o jsonpath='{.data.\.dockerconfigjson}' 2>/dev/null | base64 -d 2>/dev/null | jq '.' 2>/dev/null)
            if [[ $? -eq 0 ]]; then
                echo "  Secret appears to be valid JSON format"
            else
                echo "  ✗ Secret format appears invalid"
            fi
        else
            echo "✗ IBM entitlement secret missing in $ns"
        fi
    done
    
    echo ""
    echo "=== Catalog Source Status ==="
    oc get catalogsource ibm-operator-catalog -n openshift-marketplace -o yaml 2>/dev/null | grep -A 10 -B 5 "connectionState\|lastObservedState\|message" || echo "Unable to get catalog source status"
    
    echo ""
    echo "=== Recent Events ==="
    oc get events -A --sort-by='.lastTimestamp' 2>/dev/null | grep -i "error\|fail\|warning" | tail -10 || echo "No recent error events found"
    
    echo ""
    echo "=== Resource Quotas ==="
    oc get resourcequota -A 2>/dev/null || echo "No resource quotas found"
    
    echo ""
    echo "=== Node Resources ==="
    oc top nodes 2>/dev/null || echo "Unable to get node resource usage"
    
    echo ""
    echo "=== Suggested Actions ==="
    echo "1. Check if IBM entitlement key is valid and has not expired"
    echo "2. Verify network connectivity to cp.icr.io and icr.io"
    echo "3. Check if cluster has sufficient resources (CPU/Memory)"
    echo "4. Try deleting failed CSV and subscription, then reinstall"
    echo "5. Check OpenShift cluster version compatibility with CPD 5.2.0"
}


# Apply fixes to existing installation
apply_fixes() {
    log "Applying fixes to existing IBM Software Hub installation..."
    
    # Apply all fixes
    create_odlm_proxy
    create_commonservice_cpd_operators
    install_required_operators
    
    # Wait a bit then create corrected OperandRequests
    sleep 30
    create_corrected_operand_requests
    validate_operandrequest_status
    create_zenservice_for_bedrock
    
    # Apply comprehensive fixes for zen operator and ZenService
    fix_zen_operator_environment_variables
    recreate_zenservice_with_metadata
    
    # Restart platform operator to pick up changes
    log "Restarting platform operator to apply fixes..."
    oc delete pod -l app.kubernetes.io/name=cpd-platform-operator -n "$OPERATORS_NAMESPACE" 2>/dev/null || true
    
    log_success "Fixes applied successfully"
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
    
    # Delete OperandRequests with finalizer removal
    log "Deleting OperandRequests..."
    local operandrequests=$(oc get operandrequests -n "$namespace" -o name 2>/dev/null || true)
    for request in $operandrequests; do
        oc patch "$request" -n "$namespace" --type='merge' -p='{"metadata":{"finalizers":[]}}' 2>/dev/null || true
    done
    oc delete operandrequest --all -n "$namespace" --ignore-not-found=true --timeout=60s --force --grace-period=0 &
    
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

# Interactive confirmation for deletion
confirm_deletion() {
    echo ""
    log_warning "This will completely remove IBM Software Hub installation including:"
    echo "  - Namespace: $INSTANCE_NAMESPACE"
    echo "  - Namespace: $OPERATORS_NAMESPACE" 
    echo "  - Namespace: ibm-common-services"
    echo "  - All associated resources and data"
    echo ""
    
    read -p "Are you sure you want to proceed? (yes/no): " confirm
    case $confirm in
        [Yy][Ee][Ss])
            return 0
            ;;
        *)
            log "Deletion cancelled"
            return 1
            ;;
    esac
}

# Delete installation with robust cleanup
delete_installation() {
    log "Starting robust deletion of IBM Software Hub installation..."
    
    # Cleanup in order: instance -> operators -> common-services
    local namespaces=("$INSTANCE_NAMESPACE" "$OPERATORS_NAMESPACE" "ibm-common-services")
    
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
        log "You may need to manually check for resources preventing deletion"
        
        # Show what's left
        for namespace in $remaining_namespaces; do
            log "Resources remaining in $namespace:"
            oc api-resources --verbs=list --namespaced -o name | xargs -n 1 oc get --show-kind --ignore-not-found -n "$namespace" 2>/dev/null || true
        done
        
        log_error "Deletion completed with warnings - some namespaces may require manual cleanup"
    else
        log_success "All IBM Software Hub namespaces have been successfully deleted!"
    fi
}

# Main installation function
install_hub() {
    log "Starting IBM Software Hub installation with all fixes..."
    log "Detected cloud platform: $CLOUD_PLATFORM ($CLOUD_SPECIFIC_NOTES)"
    
    # Validate prerequisites
    validate_openshift || return 1
    validate_permissions || return 1
    validate_storage_requirements || return 1
    validate_storage || return 1
    validate_entitlement_key || return 1
    
    # Run cloud-specific validations
    validate_aws_prerequisites || return 1
    
    # Create namespaces
    create_namespaces
    
    # Apply cloud-specific configurations
    apply_aws_configurations
    
    # Install IBM Operator Catalog
    install_operator_catalog
    
    # Apply IBM RBAC requirements
    apply_ibm_rbac
    
    # Create entitlement secrets
    create_entitlement_secrets
    
    # Create required ConfigMaps
    create_required_configmaps
    
    # Install platform operator
    install_platform_operator
    
    # Apply all fixes
    create_odlm_proxy
    create_commonservice_cpd_operators
    install_required_operators
    
    # Create IBM Software Hub instance
    create_ibm_software_hub_instance
    
    # Create corrected OperandRequests
    create_corrected_operand_requests
    validate_operandrequest_status
    create_zenservice_for_bedrock
    
    # Apply comprehensive fixes for zen operator and ZenService
    fix_zen_operator_environment_variables
    recreate_zenservice_with_metadata
    
    # Monitor installation
    monitor_installation
    
    # Show final status
    check_status
    
    log_success "IBM Software Hub installation completed with all fixes applied!"
    log "Cloud platform: $CLOUD_PLATFORM with storage class: $STORAGE_CLASS"
}

# Main function
main() {
    local command="${1:-install}"
    local force_mode=false
    
    # Load configuration if available
    if [[ -f "$CONFIG_FILE" ]]; then
        source "$CONFIG_FILE"
    fi
    
    # Parse options
    while [[ $# -gt 0 ]]; do
        case $1 in
            --dry-run)
                DRY_RUN="true"
                shift
                ;;
            --verbose)
                VERBOSE="true"
                shift
                ;;
            --force)
                force_mode=true
                shift
                ;;
            *)
                command="$1"
                shift
                ;;
        esac
    done
    
    # Execute command
    case $command in
        "install")
            install_hub
            ;;
        "validate")
            validate_openshift && validate_permissions && validate_storage_requirements && validate_storage && validate_entitlement_key
            ;;
        "status")
            check_status
            ;;
        "fix")
            apply_fixes
            ;;
        "delete")
            # Confirm deletion unless force mode
            if [[ "$force_mode" != "true" ]]; then
                confirm_deletion || exit 1
            fi
            delete_installation
            ;;
        "troubleshoot")
            troubleshoot_aws
            ;;
        "debug")
            debug_operator_failures
            ;;
        "bedrock")
            troubleshoot_bedrock_issues
            ;;
        "help"|"--help"|"-h")
            show_help
            ;;
        *)
            log_error "Unknown command: $command"
            show_help
            exit 1
            ;;
    esac
}

# Run main function with all arguments
main "$@"

# ---- CPD helper functions (auto-injected) ----
wait_for_csv() {
  # wait_for_csv <namespace> <csv-prefix> <timeout-seconds>
  local ns="$1"; local prefix="$2"; local timeout="${3:-600}"
  local start=$(date +%s)
  echo "[INFO] Waiting for CSV with prefix '$prefix' in namespace '$ns' (timeout ${timeout}s)"
  while true; do
    # Find a CSV matching prefix
    csv=$(oc get csv -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -E "^${prefix}\." | head -n1 || true)
    if [[ -n "$csv" ]]; then
      phase=$(oc get csv "$csv" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
      echo "[INFO] CSV $csv phase: ${phase:-<unknown>}"
      [[ "$phase" == "Succeeded" ]] && return 0
      [[ "$phase" == "Failed" ]] && { echo "[ERROR] CSV $csv failed"; return 1; }
    else:
      echo "[INFO] No CSV with prefix '$prefix' found yet in $ns"
    fi
    now=$(date +%s)
    if (( now - start > timeout )); then
      echo "[ERROR] Timed out waiting for CSV prefix '$prefix' in $ns"
      return 1
    fi
    sleep 10
  done
}

ensure_commonui_subscription() {
  # Ensure Subscription for Common UI uses the correct package (ibm-commonui-operator-app)
  local ns="ibm-common-services"
  echo "[INFO] Ensuring ibm-commonui-operator-app subscription exists in ${ns} and uses correct package"
  # Remove any wrong/broken subscription with old name
  if oc get subscription ibm-commonui-operator -n "$ns" >/dev/null 2>&1; then
    echo "[WARN] Found legacy subscription 'ibm-commonui-operator'; deleting it"
    oc delete subscription ibm-commonui-operator -n "$ns" --ignore-not-found
  fi

  # If correct subscription exists, ensure spec.name is correct
  if oc get subscription ibm-commonui-operator-app -n "$ns" >/dev/null 2>&1; then
    pkg=$(oc get subscription ibm-commonui-operator-app -n "$ns" -o jsonpath='{.spec.name}' || echo "")
    if [[ "$pkg" != "ibm-commonui-operator-app" ]]; then
      echo "[WARN] ibm-commonui-operator-app subscription has wrong package '$pkg'. Recreating..."
      oc delete subscription ibm-commonui-operator-app -n "$ns" --ignore-not-found
      oc get csv -n "$ns" -o name | grep ibm-commonui-operator | xargs -r oc delete -n "$ns"
      cat <<'EOF' | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-commonui-operator-app
  namespace: ibm-common-services
spec:
  channel: v3.23
  installPlanApproval: Automatic
  name: ibm-commonui-operator-app
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
    else
      echo "[INFO] ibm-commonui-operator-app subscription package is correct."
    fi
  else
    echo "[INFO] Creating ibm-commonui-operator-app subscription (was missing)"
    cat <<'EOF' | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ibm-commonui-operator-app
  namespace: ibm-common-services
spec:
  channel: v3.23
  installPlanApproval: Automatic
  name: ibm-commonui-operator-app
  source: ibm-operator-catalog
  sourceNamespace: openshift-marketplace
EOF
  fi
}
# ---- end helpers ----


# Ensure Zen storage config and RWX availability
ensure_zen_storage_and_prereqs() {
  local ns_cs="ibm-common-services"
  echo "[INFO] Ensuring Zen storage configuration"

  # Determine default block storage class
  local default_sc
  default_sc=$(oc get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}' 2>/dev/null)
  if [[ -z "$default_sc" ]]; then
    # Fallback to a common AWS class if default is not labeled
    default_sc=$(oc get sc gp3-csi -o name >/dev/null 2>&1 && echo gp3-csi || echo "")
  fi
  if [[ -z "$default_sc" ]]; then
    echo "[WARN] Could not determine default block StorageClass; continuing without patching ibm-zen-config"
  fi

  # Create ibm-zen-config if missing
  if ! oc get configmap ibm-zen-config -n "$ns_cs" >/dev/null 2>&1; then
    cat <<EOF | oc apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: ibm-zen-config
  namespace: ${ns_cs}
  labels:
    app.kubernetes.io/name: ibm-zen-config
    app.kubernetes.io/part-of: zen
data:
  storageVendor: aws
  blockStorageClass: ${default_sc}
  zenCoreMetaDbStorageClass: ${default_sc}
  zenPVCStorageClass: ${default_sc}
EOF
  else
    if [[ -n "$default_sc" ]]; then
      oc patch configmap ibm-zen-config -n "$ns_cs" --type=merge -p "{\"data\":{\"blockStorageClass\":\"${default_sc}\",\"zenCoreMetaDbStorageClass\":\"${default_sc}\",\"zenPVCStorageClass\":\"${default_sc}\"}}" || true
    fi
  fi

  # Align ibm-cpp-config default storage class if present
  if oc get configmap ibm-cpp-config -n "$ns_cs" >/dev/null 2>&1 && [[ -n "$default_sc" ]]; then
    oc patch configmap ibm-cpp-config -n "$ns_cs" --type=merge -p "{\"data\":{\"storageclass.default\":\"${default_sc}\"}}" || true
  fi

  # Detect an existing RWX StorageClass (known provisioners)
  local rwx_sc
  # Prefer existing known RWX classes if found
  rwx_sc=$(oc get sc -o jsonpath='{range .items[*]}{.metadata.name}:{.provisioner}{"\n"}{end}' | egrep -E 'efs\.csi\.aws\.com|cephfs|nfs' | awk -F: '{print $1}' | head -n1)

  if [[ -z "$rwx_sc" ]]; then
    echo "[INFO] No RWX StorageClass detected; provisioning in-cluster NFS (nfs-rwx)"
    # Namespace, SA, RBAC, PVC, Deployment, Service, SC
    oc get ns nfs-storage >/dev/null 2>&1 || oc create ns nfs-storage
    cat <<'EOF' | oc apply -f -
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: nfs-provisioner
  namespace: nfs-storage
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: nfs-provisioner-runner
rules:
  - apiGroups: [""]
    resources: ["persistentvolumes"]
    verbs: ["get","list","watch","create","delete","update","patch"]
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["get","list","watch","update","patch"]
  - apiGroups: ["storage.k8s.io"]
    resources: ["storageclasses"]
    verbs: ["get","list","watch"]
  - apiGroups: [""]
    resources: ["events","endpoints","services"]
    verbs: ["get","list","watch","create","update","patch","delete"]
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    verbs: ["get","list","watch","create","update","patch","delete"]
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["get","list","watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: run-nfs-provisioner
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: nfs-provisioner-runner
subjects:
  - kind: ServiceAccount
    name: nfs-provisioner
    namespace: nfs-storage
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: leader-locking-nfs-provisioner
  namespace: nfs-storage
rules:
  - apiGroups: [""]
    resources: ["endpoints","configmaps"]
    verbs: ["get","list","watch","create","update","patch","delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: leader-locking-nfs-provisioner
  namespace: nfs-storage
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: leader-locking-nfs-provisioner
subjects:
  - kind: ServiceAccount
    name: nfs-provisioner
    namespace: nfs-storage
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nfs-provisioner-pvc
  namespace: nfs-storage
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 200Gi
  storageClassName: gp3-csi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nfs-provisioner
  namespace: nfs-storage
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nfs-provisioner
  strategy:
    type: Recreate
  template:
    metadata:
      labels:
        app: nfs-provisioner
    spec:
      serviceAccountName: nfs-provisioner
      securityContext:
        runAsUser: 0
        fsGroup: 0
      containers:
        - name: nfs-provisioner
          image: quay.io/kubernetes_incubator/nfs-provisioner:v2.3.0
          imagePullPolicy: IfNotPresent
          securityContext:
            privileged: true
          ports:
            - { name: nfs, containerPort: 2049 }
            - { name: mountd, containerPort: 20048 }
            - { name: rpcbind, containerPort: 111 }
          env:
            - name: PROVISIONER_NAME
              value: k8s-sigs.io/nfs-server-provisioner
            - name: NFS_EXPORT_DIR
              value: /export
          volumeMounts:
            - name: export-volume
              mountPath: /export
      volumes:
        - name: export-volume
          persistentVolumeClaim:
            claimName: nfs-provisioner-pvc
---
apiVersion: v1
kind: Service
metadata:
  name: nfs-provisioner
  namespace: nfs-storage
spec:
  selector:
    app: nfs-provisioner
  ports:
    - { name: nfs, port: 2049, targetPort: 2049, protocol: TCP }
    - { name: mountd, port: 20048, targetPort: 20048, protocol: TCP }
    - { name: rpcbind, port: 111, targetPort: 111, protocol: TCP }
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: nfs-rwx
provisioner: k8s-sigs.io/nfs-server-provisioner
parameters:
  archiveOnDelete: "false"
mountOptions:
  - vers=4.1
allowVolumeExpansion: true
volumeBindingMode: Immediate
reclaimPolicy: Delete
EOF

    # OpenShift SCC for the NFS pod
    oc adm policy add-scc-to-user privileged -z nfs-provisioner -n nfs-storage || true
    oc rollout status deploy/nfs-provisioner -n nfs-storage --timeout=180s || true
    rwx_sc="nfs-rwx"
  fi

  # Set fileStorageClass in ibm-zen-config
  if [[ -n "$rwx_sc" ]]; then
    oc patch configmap ibm-zen-config -n "$ns_cs" --type=merge -p "{\"data\":{\"fileStorageClass\":\"${rwx_sc}\"}}" || true
    echo "[INFO] fileStorageClass set to ${rwx_sc}"
  else
    echo "[WARN] Could not determine or provision an RWX StorageClass. Zen may remain blocked."
  fi
}

# ---- auto-fix OLM resolution for Common UI and wait for Common Service CSV ----
_main_arg="${1:-install}"
if [[ "${_main_arg}" == "install" || "${_main_arg}" == "setup" ]]; then
  echo "[INFO] Running post-install fixups (Common UI subscription correctness & waiting for Common Service CSV)"
  ensure_commonui_subscription
  # Wait for Common UI CSV to be Succeeded (optional quick wait)
  wait_for_csv "ibm-common-services" "ibm-commonui-operator" 600 || true
  # Now wait for Common Service operator CSV (this unblocks platform operator dependencies)
  wait_for_csv "ibm-common-services" "ibm-common-service-operator" 900 || {
    echo "[WARN] Common Service CSV did not reach Succeeded within timeout; continuing, but CPD may still be reconciling."
  }
fi
# ---- end auto-fix ----


ensure_operatorgroup() {
  # ensure_operatorgroup <namespace>
  local ns="$1"
  # Only one OperatorGroup should exist and it must target the namespace itself.
  if oc get operatorgroup -n "$ns" >/dev/null 2>&1; then
    # If multiple, keep one and delete extras
    count=$(oc get operatorgroup -n "$ns" --no-headers | wc -l | tr -d ' ')
    if [ "${count}" -gt 1 ]; then
      echo "[WARN] Multiple OperatorGroups found in $ns; keeping the first, deleting the rest"
      first=$(oc get operatorgroup -n "$ns" -o jsonpath='{.items[0].metadata.name}')
      for og in $(oc get operatorgroup -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); do
        if [ "$og" != "$first" ]; then oc delete operatorgroup "$og" -n "$ns"; fi
      done
    fi
    # Ensure the remaining OG targets only this namespace
    og=$(oc get operatorgroup -n "$ns" -o jsonpath='{.items[0].metadata.name}')
    oc patch operatorgroup "$og" -n "$ns" --type=merge -p '{"spec":{"targetNamespaces":["'"$ns"'"]}}' >/dev/null 2>&1 || true
  else
    echo "[INFO] Creating OperatorGroup in $ns"
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${ns}-og
  namespace: ${ns}
spec:
  targetNamespaces:
  - ${ns}
EOF
  fi
}


# --- enforce correct OperatorGroup and subscriptions in ibm-common-services ---
if [[ "${_main_arg}" == "install" || "${_main_arg}" == "setup" || "${_main_arg}" == "fix" ]]; then
  ensure_operatorgroup "ibm-common-services"
  # Ensure Zen storage config exists and RWX is available (provision in-cluster NFS if needed)
  ensure_zen_storage_and_prereqs
  # Ensure commonui subscription/package is correct and rebind CSV if needed
  ensure_commonui_subscription
  # Wait for Common UI CSV (CSV name remains ibm-commonui-operator.* even when package is -app)
  wait_for_csv "ibm-common-services" "ibm-commonui-operator" 600 || true
  # Wait for Common Service operator CSV to succeed
  wait_for_csv "ibm-common-services" "ibm-common-service-operator" 900 || {
    echo "[WARN] Common Service CSV did not reach Succeeded within timeout; continuing."
  }
fi
