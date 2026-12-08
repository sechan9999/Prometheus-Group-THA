#!/usr/bin/env bash
# Run the full stack (frontend + backend) on a local Kubernetes-in-Docker (kind) cluster.
#
#   scripts/k8s-local.sh up              create cluster (if needed), build + load images, deploy
#   scripts/k8s-local.sh deploy          rebuild + load images and roll out (cluster must exist)
#   scripts/k8s-local.sh status          show pods and services
#   scripts/k8s-local.sh logs [backend|frontend]   tail logs (default: backend)
#   scripts/k8s-local.sh down            delete the cluster
#
# Every kubectl call pins --context to the kind cluster, so this script can never
# touch any other cluster in your kubeconfig, whatever your current context is.
set -euo pipefail

CLUSTER="intraday-market-data"
CONTEXT="kind-${CLUSTER}"
NAMESPACE="intraday-market-data"
METRICS_SERVER_URL="https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.1/components.yaml"
BACKEND_IMAGE="intraday-market-data-api:local"
FRONTEND_IMAGE="intraday-market-data-web:local"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

kc() { kubectl --context "${CONTEXT}" "$@"; }

require() {
  for tool in "$@"; do
    command -v "${tool}" >/dev/null || { echo "error: '${tool}' is not installed" >&2; exit 1; }
  done
  docker info >/dev/null 2>&1 || { echo "error: Docker daemon is not running" >&2; exit 1; }
}

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "${CLUSTER}"; }

create_cluster() {
  if cluster_exists; then
    echo "==> kind cluster '${CLUSTER}' already exists"
  else
    echo "==> Creating kind cluster '${CLUSTER}'"
    kind create cluster --config "${ROOT}/deploy/kind/cluster.yaml"
  fi
}

# The backend HPA needs CPU metrics. kind's kubelets use self-signed certs, hence
# --kubelet-insecure-tls (local clusters only).
install_metrics_server() {
  echo "==> Installing metrics-server"
  kc apply -f "${METRICS_SERVER_URL}"
  if ! kc -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls; then
    kc -n kube-system patch deploy metrics-server --type=json       -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
  fi
  kc -n kube-system rollout status deploy/metrics-server --timeout=120s
}

deploy() {
  cluster_exists || { echo "error: cluster '${CLUSTER}' not found; run '$0 up'" >&2; exit 1; }
  echo "==> Building ${BACKEND_IMAGE}"
  docker build -t "${BACKEND_IMAGE}" "${ROOT}/backend"
  echo "==> Building ${FRONTEND_IMAGE}"
  docker build -t "${FRONTEND_IMAGE}" "${ROOT}/frontend"
  echo "==> Loading images into kind"
  kind load docker-image "${BACKEND_IMAGE}" "${FRONTEND_IMAGE}" --name "${CLUSTER}"
  echo "==> Applying manifests"
  kc apply -k "${ROOT}/deploy/k8s/overlays/local"
  # Same tag every build, so force new pods to pick up the freshly loaded images.
  kc -n "${NAMESPACE}" rollout restart deployment/backend deployment/frontend
  kc -n "${NAMESPACE}" rollout status deployment/backend --timeout=120s
  kc -n "${NAMESPACE}" rollout status deployment/frontend --timeout=120s
  echo
  echo "App is up:  http://localhost:8080"
  echo "API (via the frontend proxy):  curl http://localhost:8080/api/stocks/TSLA/intraday"
}

case "${1:-}" in
  up)     require docker kind kubectl; create_cluster; install_metrics_server; deploy ;;
  deploy) require docker kind kubectl; deploy ;;
  status) kc -n "${NAMESPACE}" get pods,svc -o wide ;;
  logs)   kc -n "${NAMESPACE}" logs -f -l "app.kubernetes.io/component=${2:-backend}" --max-log-requests=10 ;;
  down)   require kind; kind delete cluster --name "${CLUSTER}" ;;
  *)      sed -n '2,12p' "$0"; exit 1 ;;
esac
