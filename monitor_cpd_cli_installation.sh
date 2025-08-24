#!/bin/bash

# IBM Software Hub Installation Monitor (cpd-cli method)
# This script monitors the progress of IBM Software Hub installation using cpd-cli

echo "🔍 IBM Software Hub Installation Monitor (cpd-cli method)"
echo "=========================================================="
echo "Started: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo ""

# Function to get status with color coding
get_status_with_color() {
    local status=$1
    case $status in
        "Completed")
            echo "🎉 \033[32m$status\033[0m"
            ;;
        "InProgress")
            echo "🔄 \033[33m$status\033[0m"
            ;;
        "Failed")
            echo "❌ \033[31m$status\033[0m"
            ;;
        *)
            echo "⏳ \033[36m$status\033[0m"
            ;;
    esac
}

# Function to check installation progress
check_progress() {
    echo "=== Installation Status Check ==="
    
    # Check IBM Software Hub CR status
    local status=$(oc get Ibmcpd ibmcpd-cr -n cpd-instance -o jsonpath='{.status.controlPlaneStatus}' 2>/dev/null || echo "No status")
    echo "Control Plane Status: $(get_status_with_color "$status")"
    
    # Check pod count
    local pod_count=$(oc get pods -n cpd-instance --no-headers 2>/dev/null | wc -l || echo "0")
    echo "Pods in cpd-instance: $pod_count"
    
    # Check for any common services pods
    local cs_pods=$(oc get pods -A --no-headers 2>/dev/null | grep -E "(ibm-common|zen|cpfs)" | wc -l || echo "0")
    echo "Common Services Pods: $cs_pods"
    
    # Check platform operator status
    local operator_ready=$(oc get pods -n cpd-operators --no-headers 2>/dev/null | grep "Running" | wc -l || echo "0")
    echo "Platform Operator: $operator_ready/1 Ready"
    
    echo ""
    
    # Return status for main loop
    if [[ "$status" == "Completed" ]]; then
        return 0
    elif [[ "$status" == "Failed" ]]; then
        return 1
    else
        return 2  # InProgress or other
    fi
}

# Function to show recent activity
show_recent_activity() {
    echo "=== Recent Activity ==="
    
    # Show recent events
    echo "Recent Events:"
    oc get events -n cpd-instance --sort-by='.lastTimestamp' 2>/dev/null | tail -3 | while read line; do
        echo "  $line"
    done
    
    # Show platform operator logs (last few lines)
    echo ""
    echo "Platform Operator Activity:"
    local pod_name=$(oc get pods -n cpd-operators -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    if [[ -n "$pod_name" ]]; then
        oc logs "$pod_name" -n cpd-operators --tail=3 2>/dev/null | while read line; do
            echo "  $line"
        done
    fi
    
    echo ""
}

# Function to estimate completion time
estimate_completion() {
    local start_time="2025-08-21T03:45:00Z"
    local current_time=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    
    # Calculate elapsed time (simplified for macOS)
    local start_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$start_time" "+%s" 2>/dev/null || echo "0")
    local current_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$current_time" "+%s" 2>/dev/null || date "+%s")
    
    if [[ $start_epoch -gt 0 && $current_epoch -gt $start_epoch ]]; then
        local elapsed_minutes=$(( (current_epoch - start_epoch) / 60 ))
        local estimated_total=45  # 45 minutes typical installation time
        local remaining=$(( estimated_total - elapsed_minutes ))
        
        if [[ $remaining -gt 0 ]]; then
            echo "⏱️  Estimated time remaining: ~$remaining minutes"
        else
            echo "⏱️  Installation should complete soon"
        fi
        
        echo "📊 Elapsed time: $elapsed_minutes minutes"
    else
        echo "⏱️  Installation in progress..."
        echo "📊 Monitoring active installation"
    fi
    
    echo ""
}

# Main monitoring loop
main() {
    local max_checks=120  # Monitor for up to 2 hours
    local check_interval=30  # Check every 30 seconds
    local check_count=0
    
    while [[ $check_count -lt $max_checks ]]; do
        clear
        echo "🔍 IBM Software Hub Installation Monitor (cpd-cli method)"
        echo "=========================================================="
        echo "Check #$((check_count + 1)) at $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo ""
        
        check_progress
        local status=$(oc get Ibmcpd ibmcpd-cr -n cpd-instance -o jsonpath='{.status.controlPlaneStatus}' 2>/dev/null || echo "No status")
        
        show_recent_activity
        estimate_completion
        
        # Check if installation is complete
        if [[ "$status" == "Completed" ]]; then
            echo "🎉 Installation completed successfully!"
            echo ""
            echo "Next steps:"
            echo "1. Get the IBM Software Hub URL:"
            echo "   oc get route cpd -n cpd-instance -o jsonpath='{.spec.host}'"
            echo ""
            echo "2. Get the admin password:"
            echo "   oc extract secret/admin-user-details -n cpd-instance --keys=initial_admin_password --to=-"
            echo ""
            break
        elif [[ "$status" == "Failed" ]]; then
            echo "❌ Installation failed. Check the logs for details:"
            echo "   oc describe Ibmcpd ibmcpd-cr -n cpd-instance"
            echo "   oc logs -l app.kubernetes.io/name=cpd-platform-operator -n cpd-operators"
            break
        fi
        
        echo "Next check in $check_interval seconds... (Press Ctrl+C to exit)"
        sleep $check_interval
        check_count=$((check_count + 1))
    done
    
    if [[ $check_count -eq $max_checks ]]; then
        echo "⚠️  Monitoring timeout reached. Installation may still be in progress."
        echo "   Check status manually: oc get Ibmcpd ibmcpd-cr -n cpd-instance"
    fi
}

# Run the monitor
main "$@"
