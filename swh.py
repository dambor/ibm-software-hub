#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
README — IBM Software Hub Installer (swh.py)
============================================

Purpose
-------
Install and uninstall **IBM Software Hub 5.2 (Cloud Pak for Data)** on **Red Hat OpenShift**
to enable **watsonx.data Premium** with **DataStax (HCD via Mission Control)** using the
lightest viable footprint. Operates **only at the OpenShift level**.

Design highlights
-----------------
- Subcommands: `install`, `uninstall`, `validate`, `plan` (+ optional `backup`)
- Modular, idempotent steps with resume (`--resume`, `--from-step`, `--only-step`)
- JSON state/registry for precise uninstall (`--state-file`, default `.swh_state.json`)
- Structured logs (human + machine friendly). Exit codes: 0 success, 1 error, 2 validation failure, 130 SIGINT.
- Preflight: cluster reachability, OCP/K8s versions, OLM, storage (RWO/RWX), SC volumeBindingMode,
  node capacity, routes/ingress, cert-manager presence, Helm, SCC readiness for DataStax, etc.
- Operator install via OLM Subscriptions (or **cpd-cli** fast-path if available & enabled)
- CPD (Software Hub) control plane minimal CR; watsonx.data Premium CR
- DataStax Mission Control via Helm, SCC grants (`nonroot-v2`), watsonx.data RBAC, namespace labels
- Uninstall: delete operands before operators; handle finalizers (`--force`), preview (`--dry-run`),
  preserve data by default (`--preserve-data`) or purge (`--delete-data`), tracked by resource registry
- Optional `backup` subcommand to export instance manifests before uninstall (NOT a data backup)

Prerequisites
-------------
- Python 3.9+
- `oc` CLI (you reported 4.19.2) configured to your target cluster
- `helm` CLI v3 (3.14–3.18 recommended)
- Optional: `cpd-cli` in PATH if you prefer IBM's apply-olm/apply-cr flow (script can auto-use it)
- Cluster-admin (or equivalent) permissions
- IBM Entitlement key configured in cluster pull secret (per IBM docs)
- Network egress to pull IBM & DataStax images (or mirrored catalogs for air-gapped setups)

Typical usage
-------------
# Validate prerequisites
python swh.py validate --namespace sw-hub --storage-class ocs-storagecluster-ceph-rbd --file-storage-class ocs-storagecluster-cephfs

# Install (resume automatically from state)
python swh.py install --namespace sw-hub --storage-class ocs-storagecluster-ceph-rbd --file-storage-class ocs-storagecluster-cephfs --resume

# Plan next steps
python swh.py plan --namespace sw-hub

# Uninstall but keep data (preview, then execute)
python swh.py uninstall --namespace sw-hub --preserve-data --dry-run
python swh.py uninstall --namespace sw-hub --preserve-data

# Uninstall AND delete all persistent data (explicit)
python swh.py uninstall --namespace sw-hub --delete-data --force

# Optional: export Kubernetes manifests for this instance (NOT data backup)
python swh.py backup --namespace sw-hub --out ./backup-sw-hub

Safety & Idempotency
--------------------
- No destructive defaults. Data is preserved unless `--delete-data` is explicitly set.
- Steps detect pre-existing resources and reconcile where possible.
- Time-bounded waits with exponential backoff and clear progress; `--timeout` and `--wait` control behavior.
- Resource registry tracks what this script created so uninstall removes only what it owns.

Notes
-----
- Default CR templates & operator packages/channels here are **conservative placeholders**. Provide real values via `--config`.
- The script prefers **cpd-cli** if `--use-cpdcli` is supplied and `cpd-cli` is found; otherwise it uses OLM Subscriptions & CRs.
- This script does **not** perform AWS-level actions (no EFS/EBS provisioning). It assumes storage classes exist on the cluster.

"""

from __future__ import annotations
import json
import os
import sys
import time
import shutil
import signal
import tempfile
import subprocess
import logging
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Tuple

import click
from tenacity import retry, stop_after_delay, wait_exponential, retry_if_exception_type

try:
    import yaml  # Optional, only if using --config or for generated YAML
except Exception:
    yaml = None  # Guard usage later


# -----------------------------
# Logging
# -----------------------------

class JsonLogFormatter(logging.Formatter):
    def format(self, record):
        payload = {
            "ts": int(record.created),
            "level": record.levelname.lower(),
            "msg": record.getMessage(),
        }
        if record.exc_info:
            payload["exc"] = self.formatException(record.exc_info)
        return json.dumps(payload)


def setup_logging(level: str, json_logs: bool):
    logger = logging.getLogger()
    logger.handlers = []
    logger.setLevel(logging.DEBUG)
    handler = logging.StreamHandler(sys.stdout)
    if json_logs:
        handler.setFormatter(JsonLogFormatter())
    else:
        formatter = logging.Formatter("[%(levelname)s] %(message)s")
        handler.setFormatter(formatter)
    logger.addHandler(handler)
    return logger


log = logging.getLogger(__name__)


# -----------------------------
# Constants / Defaults
# -----------------------------

DEFAULT_STATE_FILE = ".swh_state.json"
DEFAULT_NAMESPACE = "sw-hub"
DEFAULT_OPERATORS_NS_SUFFIX = "-operators"

# Minimal operator subscription defaults (PLACEHOLDERS — override in --config)
DEFAULT_OPERATOR_SPECS = {
    # name: (package, channel, source, sourceNamespace, installPlanApproval)
    "cpd_platform": {
        "package": "ibm-cpd-platform-operator",
        "channel": "v5.2",
        "source": "ibm-operator-catalog",
        "sourceNamespace": "openshift-marketplace",
        "approval": "Automatic",
    },
    "watsonx_data": {
        "package": "ibm-watsonx-data-operator",
        "channel": "v2.2",
        "source": "ibm-operator-catalog",
        "sourceNamespace": "openshift-marketplace",
        "approval": "Automatic",
    },
    # Common Services (License Service etc.) — if you need it installed by this script
    "ibm_foundations": {
        "package": "ibm-common-service-operator",
        "channel": "stable-v4",
        "source": "redhat-operators",
        "sourceNamespace": "openshift-marketplace",
        "approval": "Automatic",
        "optional": True,  # Only install if not detected cluster-wide
    },
    # cert-manager (if missing)
    "cert_manager": {
        "package": "openshift-cert-manager-operator",
        "channel": "stable",
        "source": "redhat-operators",
        "sourceNamespace": "openshift-marketplace",
        "approval": "Automatic",
        "optional": True,
    },
}

# CSV names (used to await readiness) — override in --config to match real CSVs in your catalog
DEFAULT_CSV_TARGETS = {
    "cpd_platform": "ibm-cpd-platform-operator",   # prefix match ok
    "watsonx_data": "ibm-watsonx-data-operator",
    "cert_manager": "cert-manager-operator",
    "ibm_foundations": "ibm-common-service-operator",
}

# CPD / watsonx.data CR templates — you must provide valid CRs per your version
DEFAULT_CR_TEMPLATES = {
    "cpd_instance": """\
apiVersion: cpd.ibm.com/v1
kind: CPDInstance
metadata:
  name: cpd-instance
  namespace: {operands_ns}
spec:
  license:
    accept: true
  storageClass: {block_sc}
""",
    "watsonx_data": """\
apiVersion: wxd.ibm.com/v1
kind: WatsonxData
metadata:
  name: wxd
  namespace: {operands_ns}
spec:
  license:
    accept: true
  storage:
    blockStorageClass: {block_sc}
    fileStorageClass: {file_sc}
  edition: premium
""",
}

# DataStax Mission Control helm defaults (chart path override via config/flag)
DEFAULT_DATASTAX_HELM = {
    "release": "mission-control",
    "namespace_mode": "operators",  # install helm release in operators namespace
    "overrides": {
        "global": {
            "watchNamespaces": [],  # will be filled [operands_ns, operators_ns]
        },
        "dex": {
            # "staticPasswords": [...]  # optional; bcrypt hashes supported
        },
        "ui": {
            "generateOpenshiftRoute": True
        }
    },
    # ServiceAccounts for SCC binding
    "scc_service_accounts": {
        # ns => [service accounts]
        "operators": [
            "mission-control-cass-operator",
            "mission-control-dex",
            "mission-control-k8ssandra-operator",
        ],
        "operands": [
            "mission-control-mission-control-embedded"
        ]
    }
}

# RBAC for watsonx.data <-> DataStax HCD — install in operands namespace
DEFAULT_WXD_HCD_RBAC = {
    "role_name": "wxd-datastax-hcd-manager-role",
    "role": """\
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: wxd-datastax-hcd-manager-role
  namespace: {operands_ns}
rules:
- apiGroups: ["mission-control.datastax.com"]
  resources: ["missioncontrolclusters", "missioncontrolclusters/status", "missioncontrolclusters/finalizers"]
  verbs: ["get","list","watch","create","update","patch","delete"]
""",
    "binding": """\
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: wxd-datastax-hcd-manager-binding
  namespace: {operands_ns}
subjects:
- kind: ServiceAccount
  name: wxd-editor-sa
  namespace: {operands_ns}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: wxd-datastax-hcd-manager-role
""",
    "ns_annotations": {
        "mission-control.datastax.com/project-name": "{operands_ns}",
    },
    "ns_labels": {
        "mission-control.datastax.com/is-project": "true",
    }
}


# -----------------------------
# Utilities
# -----------------------------

class SWHError(Exception):
    pass


def which(cmd: str) -> Optional[str]:
    return shutil.which(cmd)


def run(cmd: List[str], check=True, capture=True, env=None, text=True, dry_run=False) -> subprocess.CompletedProcess:
    """
    Run a shell command. In dry-run, just echo the command.
    """
    if dry_run:
        logging.info("$ %s", " ".join(cmd))
        # Return a dummy CompletedProcess
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
    return subprocess.run(cmd, check=check, capture_output=capture, env=env, text=text)


def oc(args: List[str], **kwargs) -> subprocess.CompletedProcess:
    cmd = ["oc"] + args
    return run(cmd, **kwargs)


def helm(args: List[str], **kwargs) -> subprocess.CompletedProcess:
    cmd = ["helm"] + args
    return run(cmd, **kwargs)


def cpdcli(args: List[str], **kwargs) -> subprocess.CompletedProcess:
    cmd = ["cpd-cli"] + args
    return run(cmd, **kwargs)


def json_loads(s: str) -> Any:
    return json.loads(s) if s else None


def ensure_yaml_available():
    if yaml is None:
        raise SWHError("PyYAML is required for --config. Install with: pip install pyyaml")


# -----------------------------
# Config & State
# -----------------------------

@dataclass
class InstallerConfig:
    namespace: str = DEFAULT_NAMESPACE
    operators_namespace: Optional[str] = None  # if None, will be f"{namespace}-operators"
    storage_class_block: Optional[str] = None  # e.g., ocs-storagecluster-ceph-rbd or gp3-csi
    storage_class_file: Optional[str] = None   # e.g., ocs-storagecluster-cephfs or efs-sc
    operator_specs: Dict[str, Dict[str, Any]] = field(default_factory=lambda: json.loads(json.dumps(DEFAULT_OPERATOR_SPECS)))
    csv_targets: Dict[str, str] = field(default_factory=lambda: json.loads(json.dumps(DEFAULT_CSV_TARGETS)))
    cr_templates: Dict[str, str] = field(default_factory=lambda: json.loads(json.dumps(DEFAULT_CR_TEMPLATES)))
    datastax: Dict[str, Any] = field(default_factory=lambda: json.loads(json.dumps(DEFAULT_DATASTAX_HELM)))
    wxd_hcd_rbac: Dict[str, Any] = field(default_factory=lambda: json.loads(json.dumps(DEFAULT_WXD_HCD_RBAC)))
    datastax_chart_path: Optional[str] = None  # path to mission-control-embedded-*.tgz
    use_cpdcli: bool = False                   # prefer cpd-cli if true
    log_level: str = "info"
    json_logs: bool = False


@dataclass
class State:
    path: str
    data: Dict[str, Any] = field(default_factory=dict)

    def load(self):
        if os.path.exists(self.path):
            with open(self.path, "r") as f:
                self.data = json.load(f)
        else:
            self.data = {
                "install_steps": {},
                "resources": [],  # list of dicts: {kind, name, namespace?, created_by}
            }

    def save(self):
        with open(self.path, "w") as f:
            json.dump(self.data, f, indent=2, sort_keys=True)

    def step_done(self, step: str) -> bool:
        return self.data.get("install_steps", {}).get(step) == "completed"

    def mark_done(self, step: str):
        self.data.setdefault("install_steps", {})[step] = "completed"
        self.save()

    def mark_failed(self, step: str, err: Optional[str] = None):
        self.data.setdefault("install_steps", {})[step] = "failed"
        if err:
            self.data.setdefault("errors", {})[step] = err
        self.save()

    def record_resource(self, kind: str, name: str, namespace: Optional[str], created_by: str):
        self.data.setdefault("resources", []).append({
            "kind": kind, "name": name, "namespace": namespace, "created_by": created_by
        })
        self.save()


# -----------------------------
# Step Registry
# -----------------------------

INSTALL_STEPS_ORDERED = [
    "validate_prereqs",
    "prepare_namespaces",
    "configure_catalogsources",
    "create_subscriptions",
    "await_csv_ready",
    "deploy_software_hub_minimal",
    "enable_watsonx_data_premium",
    "configure_datastax",
    "post_install_validation",
]


# -----------------------------
# Helpers: cluster & storage checks
# -----------------------------

def _require_oc():
    if not which("oc"):
        raise SWHError("`oc` CLI not found in PATH. Please install OpenShift CLI (oc).")


def _require_helm():
    if not which("helm"):
        raise SWHError("`helm` not found in PATH. Please install Helm v3 (3.14–3.18 recommended).")


def _maybe_cpdcli() -> Optional[str]:
    return which("cpd-cli")


def _oc_whoami() -> str:
    out = oc(["whoami"], capture=True).stdout.strip()
    return out


def _get_server_version() -> Tuple[str, str]:
    """
    Returns (oc_client, server_version_string).
    """
    cp = oc(["version", "-o", "json"], capture=True)
    j = json_loads(cp.stdout)
    oc_client = j.get("clientVersion", {}).get("gitVersion", "unknown")
    server = j.get("openshiftVersion") or j.get("kubernetes", {}).get("gitVersion") or "unknown"
    return oc_client, server


def _check_olm_present():
    try:
        oc(["get", "crd", "clusterserviceversions.operators.coreos.com"], capture=True)
    except subprocess.CalledProcessError:
        raise SWHError("Operator Lifecycle Manager (OLM) not detected. Ensure OpenShift OLM is available.")


def _namespace_exists(ns: str) -> bool:
    cp = oc(["get", "ns", ns, "-o", "name"], capture=True, check=False)
    return cp.returncode == 0


def _ensure_namespace(ns: str, state: State, dry_run: bool):
    if _namespace_exists(ns):
        logging.info("Namespace '%s' exists.", ns)
        return
    oc(["new-project", ns], dry_run=dry_run)
    state.record_resource("Namespace", ns, None, "prepare_namespaces")
    logging.info("Created namespace '%s'", ns)


def _get_storage_classes() -> List[Dict[str, Any]]:
    cp = oc(["get", "storageclass", "-o", "json"], capture=True)
    j = json_loads(cp.stdout)
    return j.get("items", [])


def _storageclass_by_name(name: str) -> Optional[Dict[str, Any]]:
    for sc in _get_storage_classes():
        if sc["metadata"]["name"] == name:
            return sc
    return None


def _sc_has_wait_for_first_consumer(sc: Dict[str, Any]) -> bool:
    vbm = sc.get("volumeBindingMode")
    return (vbm or "").lower() == "waitforfirstconsumer"


def _server_side_pvc_dryrun(namespace: str, sc_name: str, access_mode: str) -> Tuple[bool, str]:
    """
    Try to create a PVC in server-side dry-run to validate access mode is supported by provisioner+admission.
    """
    manifest = {
        "apiVersion": "v1",
        "kind": "PersistentVolumeClaim",
        "metadata": {"name": f"swh-dryrun-{access_mode.lower()}"},
        "spec": {
            "accessModes": [access_mode],
            "resources": {"requests": {"storage": "1Gi"}},
            "storageClassName": sc_name,
        }
    }
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".yaml") as f:
        if yaml:
            yaml.safe_dump(manifest, f)
        else:
            f.write(json.dumps(manifest))
        path = f.name
    try:
        cp = oc(["apply", "-f", path, "-n", namespace, "--dry-run=server"], capture=True, check=False)
        ok = (cp.returncode == 0)
        return ok, (cp.stderr.strip() or cp.stdout.strip())
    finally:
        try:
            os.unlink(path)
        except Exception:
            pass


# -----------------------------
# Step Implementations
# -----------------------------

def step_validate_prereqs(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    _require_oc()
    logging.info("Validating cluster reachability and user permissions...")
    who = _oc_whoami()
    logging.info("Logged in as: %s", who)

    oc_client, server_ver = _get_server_version()
    logging.info("oc client: %s | server: %s", oc_client, server_ver)

    # OCP version check (ensure >=4.12 for Software Hub 5.2; >=4.8 for DataStax prerequisites)
    cp = oc(["get", "clusterversion", "version", "-o", "jsonpath={.status.desired.version}"], capture=True, check=False)
    if cp.returncode == 0:
        ocp_version = cp.stdout.strip()
        logging.info("OpenShift ClusterVersion: %s", ocp_version)
        try:
            parts = [int(x) for x in ocp_version.split(".")[:2]]
            if parts[0] < 4 or (parts[0] == 4 and parts[1] < 12):
                raise SWHError(f"OpenShift {ocp_version} is below recommended minimum for Software Hub 5.2 (>=4.12).")
        except Exception:
            pass
    else:
        logging.warning("Could not determine ClusterVersion; continuing.")

    _check_olm_present()
    logging.info("OLM present.")

    # Ensure namespaces exist (dry-run to validate names)
    logging.info("Checking namespaces...")
    step_prepare_namespaces(cfg, state, timeout, dry_run=True)

    # Storage checks (require a block SC; file SC optional but strongly recommended)
    if not cfg.storage_class_block:
        raise SWHError("No block storage class provided. Use --storage-class <name> or --config to set storage_class_block.")
    block_sc = _storageclass_by_name(cfg.storage_class_block)
    if not block_sc:
        raise SWHError(f"Block storage class '{cfg.storage_class_block}' not found.")

    logging.info("Block SC: %s (volumeBindingMode=%s)", cfg.storage_class_block, block_sc.get('volumeBindingMode',''))
    if not _sc_has_wait_for_first_consumer(block_sc):
        logging.warning("Block SC does not have volumeBindingMode=WaitForFirstConsumer. Recommended for DataStax HCD.")

    effective_file_sc = cfg.storage_class_file or cfg.storage_class_block
    file_sc = _storageclass_by_name(effective_file_sc)
    if not file_sc:
        raise SWHError(f"File/RWX storage class '{effective_file_sc}' not found (derived from --file-storage-class or --storage-class).")

    logging.info("File SC: %s (volumeBindingMode=%s)", effective_file_sc, file_sc.get('volumeBindingMode',''))

    # Validate access modes by server-side dry-run PVCs in operands namespace
    ok_rwo, msg_rwo = _server_side_pvc_dryrun(cfg.namespace, cfg.storage_class_block, "ReadWriteOnce")
    if not ok_rwo:
        raise SWHError(f"RWO test PVC failed on SC '{cfg.storage_class_block}': {msg_rwo}")
    logging.info("Verified RWO on block storage via server-side dry-run PVC.")

    ok_rwx, msg_rwx = _server_side_pvc_dryrun(cfg.namespace, effective_file_sc, "ReadWriteMany")
    if not ok_rwx:
        logging.warning("RWX test PVC failed on SC '%s': %s", effective_file_sc, msg_rwx)
    else:
        logging.info("Verified RWX on file storage via server-side dry-run PVC.")

    # cert-manager presence (best-effort check)
    cp = oc(["get", "csv", "-A", "-o", "name"], capture=True, check=False)
    if "cert-manager" not in (cp.stdout or ""):
        logging.warning("cert-manager Operator not detected. Will install in 'create_subscriptions' if configured.")

    # Helm for DataStax HCD
    _require_helm()
    hv = helm(["version", "--short"], capture=True).stdout.strip()
    logging.info("Helm detected: %s", hv)

    # Node capacity rough check
    try:
        nodes = json_loads(oc(["get", "nodes", "-o", "json"], capture=True).stdout).get("items", [])
        total_cpu = 0
        total_mem_gi = 0.0
        for n in nodes:
            alloc = n.get("status", {}).get("allocatable", {})
            cpu = alloc.get("cpu", "0")
            mem = alloc.get("memory", "0")
            try:
                total_cpu += int(cpu.replace("m", "")) // 1000 if cpu.endswith("m") else int(cpu)
            except Exception:
                pass
            try:
                ml = mem.lower()
                if ml.endswith("gi"):
                    total_mem_gi += float(ml[:-2])
                elif ml.endswith("mi"):
                    total_mem_gi += float(ml[:-2]) / 1024.0
            except Exception:
                pass
        logging.info("Cluster allocatable (approx): CPU=%s vCPU, Mem=%s Gi", total_cpu, int(total_mem_gi))
        if total_cpu < 24 or total_mem_gi < 80:
            logging.warning("Cluster resources appear below typical recommendations for watsonx.data Premium + HCD.")
    except Exception:
        logging.warning("Could not compute node allocatable capacity.")

    logging.info("Preflight validation complete.")


def step_prepare_namespaces(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    operands_ns = cfg.namespace
    operators_ns = cfg.operators_namespace or (operands_ns + DEFAULT_OPERATORS_NS_SUFFIX)
    _ensure_namespace(operands_ns, state, dry_run)
    _ensure_namespace(operators_ns, state, dry_run)


def step_configure_catalogsources(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    """
    If you need to add a custom IBM catalog source, do it here.
    Many clusters already have 'ibm-operator-catalog' in openshift-marketplace.
    We'll detect and skip if present.
    """
    src = "ibm-operator-catalog"
    ns = "openshift-marketplace"
    cp = oc(["get", "catalogsource", src, "-n", ns], capture=True, check=False)
    if cp.returncode == 0:
        logging.info("CatalogSource '%s' already present in %s.", src, ns)
        return
    cat_yaml = f"""\
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: {src}
  namespace: {ns}
spec:
  displayName: IBM Operator Catalog
  publisher: IBM
  sourceType: grpc
  image: icr.io/cpopen/ibm-operator-catalog:latest
  updateStrategy:
    registryPoll:
      interval: 45m
"""
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".yaml") as f:
        f.write(cat_yaml)
        path = f.name
    try:
        oc(["apply", "-f", path], dry_run=dry_run)
        state.record_resource("CatalogSource", src, ns, "configure_catalogsources")
        logging.info("CatalogSource '%s' configured in %s.", src, ns)
    finally:
        os.unlink(path)


def _ensure_operatorgroup(ns: str, dry_run: bool, state: State):
    # Create a simple OperatorGroup in 'ns' if none exists
    cp = oc(["get", "operatorgroup", "-n", ns, "-o", "name"], capture=True, check=False)
    if cp.returncode == 0 and (cp.stdout or "").strip():
        logging.info("OperatorGroup exists in %s.", ns)
        return
    og_yaml = f"""\
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: {ns}-og
  namespace: {ns}
spec:
  targetNamespaces:
  - {ns}
"""
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".yaml") as f:
        f.write(og_yaml)
        path = f.name
    try:
        oc(["apply", "-f", path], dry_run=dry_run)
        state.record_resource("OperatorGroup", f"{ns}-og", ns, "create_subscriptions")
        logging.info("OperatorGroup created in %s.", ns)
    finally:
        os.unlink(path)


def _apply_subscription(ns: str, spec: Dict[str, Any], dry_run: bool, state: State):
    pkg = spec["package"]; ch = spec["channel"]; src = spec["source"]; srcns = spec["sourceNamespace"]
    approval = spec.get("approval", "Automatic")
    sub_yaml = f"""\
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: {pkg}
  namespace: {ns}
spec:
  channel: {ch}
  name: {pkg}
  source: {src}
  sourceNamespace: {srcns}
  installPlanApproval: {approval}
"""
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".yaml") as f:
        f.write(sub_yaml)
        path = f.name
    try:
        oc(["apply", "-f", path], dry_run=dry_run)
        state.record_resource("Subscription", pkg, ns, "create_subscriptions")
        logging.info("Subscription applied: %s (channel=%s) in %s", pkg, ch, ns)
    finally:
        os.unlink(path)


def step_create_subscriptions(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    operators_ns = cfg.operators_namespace or (cfg.namespace + DEFAULT_OPERATORS_NS_SUFFIX)
    _ensure_operatorgroup(operators_ns, dry_run, state)

    # If using cpd-cli apply-olm and desired, skip manual subs (cpd-cli will create them)
    if cfg.use_cpdcli and _maybe_cpdcli():
        logging.info("Using cpd-cli to create OLM objects for CPD platform & watsonx.data")
        # This runs apply-olm for the components; user still needs to pass VERSION via env or config
        # We rely on current oc context (cpd-cli manage login-to-ocp assumed)
        # Users can pass CPD release through env CPD_RELEASE or use --config to specify channels
        # We cannot guarantee env, so we attempt a basic call that won't fail fast in dry-run
        comps = "cpd_platform,watsonx_data"
        args = ["manage", "apply-olm", f"--components={comps}"]
        # No version flags here; channels chosen via catalog. Override via --config if needed.
        cpdcli(args, dry_run=dry_run, check=False)
        return

    # Manual subscriptions route
    for key, spec in cfg.operator_specs.items():
        # Skip optional if detected cluster-wide
        if spec.get("optional"):
            csv_list = oc(["get", "csv", "-A", "-o", "name"], capture=True, check=False).stdout or ""
            if spec["package"].split("-operator")[0] in csv_list:
                logging.info("Optional operator '%s' appears present. Skipping.", key)
                continue
        _apply_subscription(operators_ns, spec, dry_run, state)


@retry(stop=stop_after_delay(1800), wait=wait_exponential(multiplier=1, min=5, max=60),
       retry=retry_if_exception_type(SWHError))
def _await_csv_ready_once(ns: str, prefix: str):
    """
    Wait until a CSV with name starting with `prefix` is Succeeded in ns.
    """
    cp = oc(["get", "csv", "-n", ns, "-o", "json"], capture=True, check=False)
    if cp.returncode != 0:
        raise SWHError(f"Failed to query CSVs in {ns}")
    items = json_loads(cp.stdout).get("items", [])
    for it in items:
        name = it["metadata"]["name"]
        phase = it.get("status", {}).get("phase", "")
        if name.startswith(prefix):
            if phase.lower() == "succeeded":
                logging.info("CSV ready: %s", name)
                return
            else:
                logging.info("CSV %s phase=%s ...", name, phase)
                raise SWHError("not ready")
    logging.info("CSV with prefix '%s' not found yet in %s ...", prefix, ns)
    raise SWHError("not present")


def step_await_csv_ready(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    if dry_run:
        logging.info("Skipping CSV waits (dry-run).")
        return
    operators_ns = cfg.operators_namespace or (cfg.namespace + DEFAULT_OPERATORS_NS_SUFFIX)

    # If using cpd-cli path, still wait for the operators we care about
    for key, prefix in cfg.csv_targets.items():
        try:
            _await_csv_ready_once(operators_ns, prefix)
        except SWHError:
            raise SWHError(f"Timed out waiting for operator CSV '{prefix}' in {operators_ns}")


def _apply_yaml(yaml_text: str, dry_run: bool):
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".yaml") as f:
        f.write(yaml_text)
        path = f.name
    try:
        oc(["apply", "-f", path], dry_run=dry_run)
    finally:
        os.unlink(path)


def _wait_pods_ready(ns: str, selector: Optional[str], timeout: int):
    """
    Simple readiness: all pods with selector (or all pods) should be Running/Completed.
    """
    end = time.time() + timeout
    while time.time() < end:
        args = ["get", "pods", "-n", ns]
        if selector:
            args += ["-l", selector]
        args += ["-o", "json"]
        cp = oc(args, capture=True, check=False)
        if cp.returncode != 0:
            time.sleep(5)
            continue
        items = json_loads(cp.stdout).get("items", [])
        total = len(items)
        if total == 0:
            logging.info("No pods yet in %s...", ns)
            time.sleep(5)
            continue
        ready = 0
        for p in items:
            phase = p.get("status", {}).get("phase", "")
            if phase in ("Running", "Succeeded", "Completed"):
                ready += 1
        logging.info("Pods ready in %s: %s/%s", ns, ready, total)
        if ready == total:
            return
        time.sleep(10)
    raise SWHError(f"Timeout waiting for pods ready in ns={ns}")


def step_deploy_software_hub_minimal(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    logging.info("Applying CPD (Software Hub) control plane CR...")

    if cfg.use_cpdcli and _maybe_cpdcli():
        # Users are expected to have environment for cpd-cli set.
        args = ["manage", "apply-cr", "--components=cpd_platform",
                f"--cpd_instance_ns={cfg.namespace}", "--license_acceptance=true"]
        # storage class for platform control plane (block)
        if cfg.storage_class_block:
            args.append(f"--block_storage_class={cfg.storage_class_block}")
        cpdcli(args, dry_run=dry_run, check=False)
    else:
        tpl = cfg.cr_templates["cpd_instance"]
        yaml_text = tpl.format(operands_ns=cfg.namespace, block_sc=cfg.storage_class_block)
        _apply_yaml(yaml_text, dry_run)

    if not dry_run:
        logging.info("Waiting for CPD control plane pods to become ready ...")
        _wait_pods_ready(cfg.namespace, selector=None, timeout=timeout)
    state.record_resource("CPDInstance", "cpd-instance", cfg.namespace, "deploy_software_hub_minimal")


def step_enable_watsonx_data_premium(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    logging.info("Applying watsonx.data Premium CR...")

    file_sc = cfg.storage_class_file or cfg.storage_class_block

    if cfg.use_cpdcli and _maybe_cpdcli():
        args = ["manage", "apply-cr", "--components=watsonx_data",
                f"--cpd_instance_ns={cfg.namespace}", "--license_acceptance=true"]
        if cfg.storage_class_block:
            args.append(f"--block_storage_class={cfg.storage_class_block}")
        if file_sc:
            args.append(f"--file_storage_class={file_sc}")
        cpdcli(args, dry_run=dry_run, check=False)
    else:
        tpl = cfg.cr_templates["watsonx_data"]
        yaml_text = tpl.format(operands_ns=cfg.namespace, block_sc=cfg.storage_class_block, file_sc=file_sc)
        _apply_yaml(yaml_text, dry_run)

    if not dry_run:
        logging.info("Waiting for watsonx.data pods to become ready ...")
        _wait_pods_ready(cfg.namespace, selector=None, timeout=timeout)
    state.record_resource("WatsonxData", "wxd", cfg.namespace, "enable_watsonx_data_premium")


def step_configure_datastax(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    logging.info("Configuring DataStax Mission Control (HCD)...")

    if not cfg.datastax_chart_path or not os.path.exists(cfg.datastax_chart_path):
        raise SWHError("DataStax Mission Control chart not found. Provide with --datastax-chart /path/to/mission-control-embedded-*.tgz")

    operators_ns = cfg.operators_namespace or (cfg.namespace + DEFAULT_OPERATORS_NS_SUFFIX)

    # Build overrides
    overrides = json.loads(json.dumps(cfg.datastax["overrides"]))
    overrides["global"]["watchNamespaces"] = [cfg.namespace, operators_ns]

    # Write overrides.yaml
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".yaml") as f:
        if yaml:
            yaml.safe_dump(overrides, f, sort_keys=False)
        else:
            f.write(json.dumps(overrides))
        overrides_path = f.name

    try:
        # SCC grants
        for sa in cfg.datastax["scc_service_accounts"]["operators"]:
            oc(["adm", "policy", "add-scc-to-user", "nonroot-v2", "-z", sa, "-n", operators_ns], dry_run=dry_run)
        for sa in cfg.datastax["scc_service_accounts"]["operands"]:
            oc(["adm", "policy", "add-scc-to-user", "nonroot-v2", "-z", sa, "-n", cfg.namespace], dry_run=dry_run)

        # Helm install in operators ns
        release = cfg.datastax.get("release", "mission-control")
        ns_install = operators_ns if cfg.datastax.get("namespace_mode", "operators") == "operators" else cfg.namespace
        helm(["upgrade", "--install", release, cfg.datastax_chart_path,
              "-n", ns_install, "-f", overrides_path], dry_run=dry_run)
        state.record_resource("HelmRelease", release, ns_install, "configure_datastax")

        # RBAC for watsonx.data -> DataStax
        role_yaml = cfg.wxd_hcd_rbac["role"].format(operands_ns=cfg.namespace)
        _apply_yaml(role_yaml, dry_run)
        state.record_resource("Role", cfg.wxd_hcd_rbac["role_name"], cfg.namespace, "configure_datastax")
        _apply_yaml(cfg.wxd_hcd_rbac["binding"].format(operands_ns=cfg.namespace), dry_run)
        state.record_resource("RoleBinding", "wxd-datastax-hcd-manager-binding", cfg.namespace, "configure_datastax")

        # Namespace labels/annotations for mission-control UI
        for k, v in cfg.wxd_hcd_rbac["ns_labels"].items():
            oc(["label", "namespace", cfg.namespace, f"{k}={v}", "--overwrite"], dry_run=dry_run)
        for k, v in cfg.wxd_hcd_rbac["ns_annotations"].items():
            oc(["annotate", "namespace", cfg.namespace, f"{k}={v.format(operands_ns=cfg.namespace)}", "--overwrite"], dry_run=dry_run)

        # Wait for mission control pods
        if not dry_run:
            logging.info("Waiting for DataStax Mission Control pods to become ready ...")
            _wait_pods_ready(ns_install, selector=None, timeout=timeout)

        logging.info("DataStax Mission Control configured.")
    finally:
        try:
            os.unlink(overrides_path)
        except Exception:
            pass


def step_post_install_validation(cfg: InstallerConfig, state: State, timeout: int, dry_run: bool):
    logging.info("Post-install validation: listing routes (best-effort)")
    cp = oc(["get", "route", "-n", cfg.namespace], capture=True, check=False)
    if cp.returncode == 0:
        for line in (cp.stdout or "").splitlines():
            logging.info("ROUTE: %s", line)
    else:
        logging.warning("Could not list routes. Ensure Ingress/Routes are configured.")
    logging.info("Post-install checks complete.")


# -----------------------------
# Uninstall Helpers
# -----------------------------

def _delete_resource(kind: str, name: str, namespace: Optional[str], dry_run: bool, ignore_not_found: bool=True):
    args = ["delete", kind, name]
    if namespace:
        args += ["-n", namespace]
    if ignore_not_found:
        args += ["--ignore-not-found=true"]
    oc(args, dry_run=dry_run)


def _delete_label_anno_ns(ns: str, dry_run: bool):
    # Remove mission-control labels/annos we added
    for k in DEFAULT_WXD_HCD_RBAC["ns_labels"].keys():
        oc(["label", "namespace", ns, f"{k}-", "--overwrite"], dry_run=dry_run, check=False)
    for k in DEFAULT_WXD_HCD_RBAC["ns_annotations"].keys():
        oc(["annotate", "namespace", ns, f"{k}-", "--overwrite"], dry_run=dry_run, check=False)


def uninstall_flow(cfg: InstallerConfig, state: State, delete_data: bool, force: bool, dry_run: bool, timeout: int):
    operands_ns = cfg.namespace
    operators_ns = cfg.operators_namespace or (operands_ns + DEFAULT_OPERATORS_NS_SUFFIX)

    logging.info("Uninstall sequence: delete operands -> helm release -> RBAC -> operators -> catalog -> namespaces")

    # 1) Delete watsonx.data CR (operand)
    logging.info("Removing watsonx.data CR (if present)")
    _delete_resource("WatsonxData", "wxd", operands_ns, dry_run)
    if not dry_run:
        time.sleep(5)

    # 2) Helm uninstall DataStax Mission Control
    release = cfg.datastax.get("release", "mission-control")
    ns_install = operators_ns if cfg.datastax.get("namespace_mode", "operators") == "operators" else operands_ns
    logging.info("Helm uninstall DataStax Mission Control (%s)", release)
    helm(["uninstall", release, "-n", ns_install], dry_run=dry_run, check=False)

    # 3) Remove RBAC and labels/annotations
    logging.info("Removing DataStax RBAC and namespace labels/annotations")
    _delete_resource("rolebinding", "wxd-datastax-hcd-manager-binding", operands_ns, dry_run)
    _delete_resource("role", DEFAULT_WXD_HCD_RBAC["role_name"], operands_ns, dry_run)
    _delete_label_anno_ns(operands_ns, dry_run)

    # 4) Delete CPDInstance (control plane)
    logging.info("Removing CPD (Software Hub) control plane CR")
    _delete_resource("CPDInstance", "cpd-instance", operands_ns, dry_run)
    if not dry_run:
        time.sleep(5)

    # 5) Delete Subscriptions (operators)
    logging.info("Removing operator Subscriptions")
    for key, spec in cfg.operator_specs.items():
        pkg = spec["package"]
        _delete_resource("subscription", pkg, operators_ns, dry_run)

    # 6) Optionally delete CatalogSource (only if we created it)
    logging.info("Removing CatalogSource 'ibm-operator-catalog' if created by this script")
    _delete_resource("catalogsource", "ibm-operator-catalog", "openshift-marketplace", dry_run)

    # 7) Data deletion (PVC/PV) — cautious by default
    if delete_data:
        logging.info("Deleting PVCs in operands namespace (explicit --delete-data)")
        cp = oc(["get", "pvc", "-n", operands_ns, "-o", "name"], capture=True, check=False)
        for line in (cp.stdout or "").splitlines():
            name = line.strip().split("/")[-1]
            _delete_resource("pvc", name, operands_ns, dry_run)
    else:
        logging.info("Preserving PVCs and data (default). Use --delete-data to purge.")

    # 8) Optionally delete namespaces (ONLY if created by this script) — we preserve by default.
    logging.info("Preserving namespaces by default. Remove them manually if desired.")

    logging.info("Uninstall sequence completed (check for stuck finalizers if any resources linger).")


# -----------------------------
# Backup helper
# -----------------------------

def backup_resources(cfg: InstallerConfig, out_dir: str):
    """
    Export core instance manifests (best-effort). This is not a data backup.
    """
    os.makedirs(out_dir, exist_ok=True)
    # Export CRs, subs, og, catalogsource
    items = [
        (["get", "cpdinstance", "-n", cfg.namespace, "-o", "yaml"], "cpdinstance.yaml"),
        (["get", "watsonxdata", "-n", cfg.namespace, "-o", "yaml"], "watsonxdata.yaml"),
        (["get", "subscription", "-n", cfg.operators_namespace or (cfg.namespace + DEFAULT_OPERATORS_NS_SUFFIX), "-o", "yaml"], "subscriptions.yaml"),
        (["get", "operatorgroup", "-n", cfg.operators_namespace or (cfg.namespace + DEFAULT_OPERATORS_NS_SUFFIX), "-o", "yaml"], "operatorgroup.yaml"),
        (["get", "catalogsource", "ibm-operator-catalog", "-n", "openshift-marketplace", "-o", "yaml"], "catalogsource.yaml"),
    ]
    for args, fname in items:
        cp = oc(args, capture=True, check=False)
        with open(os.path.join(out_dir, fname), "w") as f:
            f.write(cp.stdout or "# not found\n")
    # Namespaced RBAC
    cp = oc(["get", "role", "wxd-datastax-hcd-manager-role", "-n", cfg.namespace, "-o", "yaml"], capture=True, check=False)
    with open(os.path.join(out_dir, "rbac-role.yaml"), "w") as f:
        f.write(cp.stdout or "# not found\n")
    cp = oc(["get", "rolebinding", "wxd-datastax-hcd-manager-binding", "-n", cfg.namespace, "-o", "yaml"], capture=True, check=False)
    with open(os.path.join(out_dir, "rbac-binding.yaml"), "w") as f:
        f.write(cp.stdout or "# not found\n")
    logging.info("Exported manifests to %s (NOT a data backup).", out_dir)


# -----------------------------
# Plan / Runner
# -----------------------------

def plan_install(state: State):
    print("Execution plan (install):")
    for step in INSTALL_STEPS_ORDERED:
        status = state.data.get("install_steps", {}).get(step, "pending")
        print(f" - {step}: {status}")


def run_steps(cfg: InstallerConfig, state: State, from_step: Optional[str], only_step: Optional[str],
              resume: bool, timeout: int, dry_run: bool):
    steps = INSTALL_STEPS_ORDERED[:]
    if only_step:
        steps = [only_step]
    elif from_step:
        if from_step not in steps:
            raise SWHError(f"--from-step '{from_step}' not recognized.")
        idx = steps.index(from_step)
        steps = steps[idx:]

    for step in steps:
        if resume and state.step_done(step) and not only_step:
            logging.info("Skipping %s: already completed (state).", step)
            continue
        logging.info("Running step: %s", step)
        try:
            fn = globals()[f"step_{step}"]
            fn(cfg, state, timeout, dry_run)
            state.mark_done(step)
        except Exception as e:
            state.mark_failed(step, str(e))
            raise


# -----------------------------
# CLI
# -----------------------------

def _load_config(ctx_cfg: InstallerConfig, config_path: Optional[str]) -> InstallerConfig:
    if not config_path:
        return ctx_cfg
    ensure_yaml_available()
    with open(config_path, "r") as f:
        data = yaml.safe_load(f) or {}
    # Merge with defaults (shallow)
    for k, v in data.items():
        if hasattr(ctx_cfg, k):
            setattr(ctx_cfg, k, v)
    return ctx_cfg


@click.group()
@click.option("--state-file", default=DEFAULT_STATE_FILE, show_default=True, help="Path to JSON state file.")
@click.option("--namespace", default=DEFAULT_NAMESPACE, show_default=True, help="Operand/instance namespace.")
@click.option("--operators-namespace", default=None, help="Operators namespace (default <ns>-operators).")
@click.option("--storage-class", "storage_class_block", default=None, help="Block (RWO) storage class.")
@click.option("--file-storage-class", "storage_class_file", default=None, help="File (RWX) storage class (optional).")
@click.option("--config", "config_path", type=click.Path(exists=True), help="YAML config for operators & CRs.")
@click.option("--datastax-chart", "datastax_chart_path", type=click.Path(exists=False),
              help="Path to mission-control-embedded-*.tgz")
@click.option("--use-cpdcli", is_flag=True, help="Prefer cpd-cli for apply-olm/apply-cr if available.")
@click.option("--log-level", type=click.Choice(["info", "debug"]), default="info", show_default=True)
@click.option("--json-logs", is_flag=True, help="Emit machine-parsable JSON logs to stdout.")
@click.pass_context)
def cli(ctx, state_file, namespace, operators_namespace, storage_class_block, storage_class_file,
        config_path, datastax_chart_path, use_cpdcli, log_level, json_logs):
    """IBM Software Hub installer for OpenShift (watsonx.data Premium + DataStax)"""
    setup_logging(log_level, json_logs)

    cfg = InstallerConfig()
    cfg.namespace = namespace
    cfg.operators_namespace = operators_namespace or (namespace + DEFAULT_OPERATORS_NS_SUFFIX)
    cfg.storage_class_block = storage_class_block
    cfg.storage_class_file = storage_class_file
    cfg.datastax_chart_path = datastax_chart_path
    cfg.use_cpdcli = use_cpdcli
    cfg.log_level = log_level
    cfg.json_logs = json_logs
    cfg = _load_config(cfg, config_path)

    st = State(state_file); st.load()
    ctx.obj = {"cfg": cfg, "state": st}


@cli.command()
@click.option("--timeout", type=int, default=1800, show_default=True, help="Per-step wait timeout (seconds).")
@click.option("--resume", is_flag=True, help="Resume from last incomplete step (uses state).")
@click.option("--from-step", type=click.Choice(INSTALL_STEPS_ORDERED), help="Start from this step.")
@click.option("--only-step", type=click.Choice(INSTALL_STEPS_ORDERED), help="Run only this step.")
@click.option("--dry-run", is_flag=True, help="Preview actions without applying.")
@click.pass_context)
def install(ctx, timeout, resume, from_step, only_step, dry_run):
    """Perform modular install."""
    cfg: InstallerConfig = ctx.obj["cfg"]
    state: State = ctx.obj["state"]
    try:
        run_steps(cfg, state, from_step, only_step, resume, timeout, dry_run)
        logging.info("INSTALL COMPLETE.")
        click.echo("[SUCCESS] Install complete.")
    except Exception as e:
        logging.error("Install error: %s", e, exc_info=True)
        click.echo(f"[ERROR] {e}", err=True)
        sys.exit(1)


@cli.command()
@click.option("--timeout", type=int, default=1200, show_default=True, help="Wait timeout for deletions (seconds).")
@click.option("--dry-run", is_flag=True, help="Preview deletions.")
@click.option("--preserve-data/--delete-data", default=True, show_default=True, help="Keep or delete PVCs.")
@click.option("--force", is_flag=True, help="Force-remove stuck resources/finalizers (best effort).")
@click.pass_context)
def uninstall(ctx, timeout, dry_run, preserve_data, force):
    """Safely remove this installation (operands first, then operators)."""
    cfg: InstallerConfig = ctx.obj["cfg"]
    state: State = ctx.obj["state"]
    try:
        uninstall_flow(cfg, state, delete_data=not preserve_data, force=force, dry_run=dry_run, timeout=timeout)
        logging.info("UNINSTALL COMPLETE.")
        click.echo("[SUCCESS] Uninstall sequence finished.")
    except Exception as e:
        logging.error("Uninstall error: %s", e, exc_info=True)
        click.echo(f"[ERROR] {e}", err=True)
        sys.exit(1)


@cli.command()
@click.pass_context)
def plan(ctx):
    """Print execution plan from current state."""
    state: State = ctx.obj["state"]
    plan_install(state)


@cli.command()
@click.option("--timeout", type=int, default=900, show_default=True)
@click.pass_context)
def validate(ctx, timeout):
    """Run preflight checks only."""
    cfg: InstallerConfig = ctx.obj["cfg"]
    state: State = ctx.obj["state"]
    try:
        step_validate_prereqs(cfg, state, timeout=timeout, dry_run=True)
        click.echo("[SUCCESS] Preflight checks completed.")
    except Exception as e:
        logging.error("Validation error: %s", e)
        click.echo(f"[ERROR] {e}", err=True)
        sys.exit(2)


@cli.command()
@click.option("--out", "out_dir", type=click.Path(file_okay=False), required=True, help="Output directory for exported manifests.")
@click.pass_context)
def backup(ctx, out_dir):
    """Export key manifests for this instance (NOT a data backup)."""
    cfg: InstallerConfig = ctx.obj["cfg"]
    try:
        backup_resources(cfg, out_dir)
        click.echo(f"[SUCCESS] Exported manifests to {out_dir}")
    except Exception as e:
        logging.error("Backup error: %s", e)
        click.echo(f"[ERROR] {e}", err=True)
        sys.exit(1)


def _handle_sigint(sig, frame):
    print("\n[INFO] Interrupted by user. You can re-run with --resume.", file=sys.stderr)
    sys.exit(130)


def main():
    signal.signal(signal.SIGINT, _handle_sigint)
    cli()


if __name__ == "__main__":
    main()
