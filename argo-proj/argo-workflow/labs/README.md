# Argo Workflows labs

本目录按正文编号分组,目录前缀对应 `argo-workflow/` 下的文档编号;
00 和 06 没有 lab(06 是设计文档)。

## 一、文档与目录对照

| 文档 | 目录 | 内容 | 状态 |
|------|------|------|------|
| [01-环境搭建与首个工作流](../01-环境搭建与首个工作流.md) | [01-install/](01-install/) | `preload-images.sh`、`hello-world.yaml` | 已实测 |
| [02-模板与执行模型](../02-模板与执行模型.md) | [02-templates/](02-templates/) | `dag-diamond.yaml`、`script-result.yaml` | 已实测 |
| [03-参数与制品传递](../03-参数与制品传递.md) | [03-data-passing/](03-data-passing/) | `params-artifacts.yaml` | 已实测 |
| [04-排障与生产化](../04-排障与生产化.md) | [04-troubleshooting/](04-troubleshooting/) | `failing.yaml` | 已实测 |
| [05-模板复用与跨仓库引用](../05-模板复用与跨仓库引用.md) | [05-template-reuse/](05-template-reuse/) | `workflow-template.yaml`、`use-workflow-template.yaml`、`cluster-workflow-template.yaml`、`use-cluster-template.yaml` | 已实测 |
| [06-CI与ArgoCD集成设计](../06-CI与ArgoCD集成设计.md) | — | 设计文档,无 lab | — |
| [07-ArgoCD预检查WorkflowTemplate](../07-ArgoCD预检查WorkflowTemplate.md) | [07-argocd-validation/](07-argocd-validation/) | `argocd-validate-workflowtemplate.yaml` 及示例、测试 git server | 静态校验已实测 |
| [08-依赖更新Renovate模板](../08-依赖更新Renovate模板.md) | [08-renovate/](08-renovate/) | `renovate-workflowtemplate.yaml`、`renovate-configmap.yaml`、`renovate-cronworkflow.yaml`、`renovate-once.yaml` | Gitea 端到端已实测 |

## 二、按文档使用

以下命令默认当前目录是 `argo-proj/argo-workflow`。

### 2.1 01 安装与 hello-world

```bash
bash labs/01-install/preload-images.sh
argo submit -n argo labs/01-install/hello-world.yaml
```

### 2.2 02 模板与执行模型

```bash
argo submit -n argo labs/02-templates/script-result.yaml
argo submit -n argo labs/02-templates/dag-diamond.yaml
```

### 2.3 03 参数与制品

```bash
argo submit -n argo labs/03-data-passing/params-artifacts.yaml
```

### 2.4 04 排障

```bash
argo submit -n argo labs/04-troubleshooting/failing.yaml
```

### 2.5 05 模板复用

```bash
kubectl apply -f labs/05-template-reuse/workflow-template.yaml
argo submit -n argo labs/05-template-reuse/use-workflow-template.yaml

kubectl apply -f labs/05-template-reuse/cluster-workflow-template.yaml
argo submit -n argo labs/05-template-reuse/use-cluster-template.yaml
```

### 2.6 07 Argo CD 预检查

```bash
kubectl apply -f labs/07-argocd-validation/argocd-validate-workflowtemplate.yaml
# 示例里的 repo-url 是占位符,先替换再提交
argo submit -n argo labs/07-argocd-validation/argocd-validate-example.yaml
```

`argocd-validate-git-server.yaml` 仅用于本地无外网/GitHub 网络不稳定时造测试 Git 源,不是生产配置。

### 2.7 08 Renovate 依赖更新

```bash
kubectl apply -f labs/08-renovate/renovate-configmap.yaml
kubectl apply -f labs/08-renovate/renovate-workflowtemplate.yaml
# 先创建 renovate-token Secret,再把里面的 org/repo1 换成你的仓库
argo submit -n argo labs/08-renovate/renovate-once.yaml
```

## 三、说明

- 镜像固定为 `busybox:1.36`;不要改成 `busybox:latest`,受限网络里容易拉取失败。
- `01-install/preload-images.sh` 默认使用 colima 的 docker socket,可用 `COLIMA_DOCKER_HOST` 覆盖;
  节点名默认 `argocd-control-plane`,可用 `KIND_NODE` 覆盖。
- 07 的示例需要替换 repo 占位符;08 需要先创建 `renovate-token` Secret。
- 这些清单只用于本地 kind 实验,没有配置生产所需的资源限制、RBAC 和外部制品仓库。
