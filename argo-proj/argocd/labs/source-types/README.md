# 源类型扩展实验清单

配套文档:[06-源类型全解与扩展](../../06-源类型全解与扩展.md)。

三个子目录互不依赖,可分别运行和清理:

| 目录 | 内容 | 对应笔记 |
|------|------|---------|
| `helm-repo/` | `nginx:1.27-alpine` 托管本地 Helm 仓库;两个 Application 验证 values 优先级和 Helm 仓库 + Git values 多源 | 5.1.1、第八节 |
| `oci/` | `registry:2` 本地 OCI registry;ORAS 推送单层 OCI 制品并用 `oci://` 源部署 | 7.1 |
| `iac/` | Flux source-controller + tofu-controller 执行最小 `Terraform` CR,Argo CD 管理 CR 并加 Lua health check | 10.2.1 |

## helm-repo

```bash
kubectl apply -f helm-repo/helm-repo.yaml
kubectl apply -f helm-repo/application-multisource.yaml -f helm-repo/application-values.yaml
argocd app sync helmrepo-multisource helmrepo-values
```

## oci

```bash
docker save registry:2 | docker exec -i argocd-control-plane ctr -n k8s.io images import -
kubectl apply -f oci/registry.yaml
kubectl -n oci-lab port-forward svc/oci-registry 5000:5000 &

tar -czf /tmp/guestbook-oci.tar.gz -C ../guestbook .
(cd /tmp && oras push --plain-http 127.0.0.1:5000/guestbook:v1 \
  guestbook-oci.tar.gz:application/vnd.oci.image.layer.v1.tar+gzip)

kubectl apply -f oci/repository-secret.yaml -f oci/application.yaml
argocd app sync oci-guestbook
```

## iac

需要在集群里安装 Flux source-controller 和 tofu-controller;测试仓库放在 Gitea 的
`renovate/iac-lab`(内容与 `iac/` 下文件一致):

```bash
kubectl apply -f iac/application.yaml
argocd app sync iac-lab
```

`iac/gitops/terraform.yaml` 的 `Terraform` CR 会触发 tofu-controller 创建 runner Pod,完成后把
output 写入 Secret `iac-lab-outputs`。自定义 Lua health check 见 06 第 10.2 节。

## 清理

```bash
kubectl -n argocd delete application helmrepo-multisource helmrepo-values oci-guestbook iac-lab --ignore-not-found
kubectl delete namespace helm-repo-lab oci-lab helmrepo-multisource-lab helmrepo-values-lab oci-guestbook-lab
kubectl -n argocd delete secret oci-lab-repo --ignore-not-found
```

`iac` 还需要删除 `GitRepository/iac-lab`、`Terraform/iac-lab` 与 Gitea 的 `renovate/iac-lab` 仓库,
并卸载 `flux-system` 里的 Helm release。
