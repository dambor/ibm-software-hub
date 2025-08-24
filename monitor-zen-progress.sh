#!/bin/bash

echo "🔍 Monitoring Zen Installation Progress"
echo "======================================"
echo

echo "=== IBM Software Hub CR Status ==="
oc get ibmcpd ibmcpd-cr -n cpd-instance -o jsonpath='{.status.controlPlaneStatus}' 2>/dev/null || echo "Status not available yet"
echo

echo "=== Zen Pods Status ==="
oc get pods -n cpd-instance -l component=zen 2>/dev/null || echo "Zen pods not created yet"
echo

echo "=== All Pods in cpd-instance ==="
oc get pods -n cpd-instance 2>/dev/null || echo "No pods in cpd-instance yet"
echo

echo "=== Recent Events ==="
oc get events -n cpd-instance --sort-by='.lastTimestamp' | tail -10 2>/dev/null || echo "No events yet"
echo

echo "=== Platform Operator Current Task ==="
oc logs -l app.kubernetes.io/name=cpd-platform-operator -n cpd-operators --tail=5 2>/dev/null | grep -E "(TASK|PLAY)" | tail -3
echo

echo "=== Installation Progress ==="
echo "Current time: $(date -u)"
echo "Installation phase: Zen Services Deployment"
echo "Expected completion: 10-30 minutes from now"
echo
echo "Run this script again to check progress:"
echo "./monitor-zen-progress.sh"
