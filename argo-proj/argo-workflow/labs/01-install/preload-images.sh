#!/usr/bin/env bash
# 把 quick-start 和示例需要的镜像预加载到 kind 节点。
#
# 适用场景:本机 kind 节点内的 containerd 代理失效,或 Docker Hub 被限流,
# 但宿主机(通过 colima 的 docker)仍能拉镜像。原理是先 docker save,
# 再通过 ctr 直接导入节点的 k8s.io 镜像存储;不要用 kind load,
# containerd 镜像存储下它不生效。
set -euo pipefail

# 注意:交互 shell 里的 DOCKER_HOST 可能固定指向 podman,这里默认覆盖成
# colima 的 socket;需要别的运行时用 COLIMA_DOCKER_HOST 显式指定。
export DOCKER_HOST="${COLIMA_DOCKER_HOST:-unix://${HOME}/.colima/default/docker.sock}"
KIND_NODE="${KIND_NODE:-argocd-control-plane}"

IMAGES=(
  "busybox:1.36"
  "quay.io/argoproj/workflow-controller:v4.1.7"
  "quay.io/argoproj/argocli:v4.1.7"
  "quay.io/argoproj/argoexec:v4.1.7"
  "quay.io/holos/mccutchen/go-httpbin:v2.14.1"
  "docker.io/pgsty/silo:RELEASE.2026-09-16T00-00-00Z"
)

for image in "${IMAGES[@]}"; do
  echo "==> pulling ${image}"
  docker pull "${image}"
done

echo "==> importing into ${KIND_NODE}"
docker save "${IMAGES[@]}" \
  | docker exec -i "${KIND_NODE}" ctr -n k8s.io images import -

echo "==> images in node"
docker exec "${KIND_NODE}" crictl images \
  | grep -E 'busybox|argoproj|silo|httpbin' || true
