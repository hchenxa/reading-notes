# Argo Workflows labs

本目录是可复现的实验清单和脚本,配套正文在上一级目录。所有命令都假设当前目录是
`argo-proj/argo-workflow`,集群是 `kind-argocd` 的 `argo` 命名空间。

## 一、文件索引

| 文件 | 内容 | 验证状态 |
|------|------|---------|
| [hello-world.yaml](hello-world.yaml) | 最小 container 模板,输出 `hello world` | 已实测 |
| [dag-diamond.yaml](dag-diamond.yaml) | DAG 菱形依赖 `A → B/C → D` | 已实测 |
| [script-result.yaml](script-result.yaml) | `script` 模板,用 `outputs.result` 传值 | 已实测 |
| [params-artifacts.yaml](params-artifacts.yaml) | 四步流水线:参数传递 + 制品传递 | 已实测 |
| [failing.yaml](failing.yaml) | 故意返回 1,用于观察 `Failed` 状态和日志 | 已实测 |
| [workflow-template.yaml](workflow-template.yaml) | namespace 级 `WorkflowTemplate` | 已实测 |
| [use-workflow-template.yaml](use-workflow-template.yaml) | 引用同 namespace 的 `WorkflowTemplate` | 已实测 |
| [cluster-workflow-template.yaml](cluster-workflow-template.yaml) | 集群级 `ClusterWorkflowTemplate` | 已实测 |
| [use-cluster-template.yaml](use-cluster-template.yaml) | 用 `clusterScope: true` 引用集群级模板 | 已实测 |
| [argocd-validate-workflowtemplate.yaml](argocd-validate-workflowtemplate.yaml) | Argo CD 预检查 `ClusterWorkflowTemplate`(checkout/render/kubeconform/可选 diff) | 静态校验已实测 |
| [argocd-validate-example.yaml](argocd-validate-example.yaml) | 引用 `argocd-validate-v1` 的 HTTPS 示例 | 需替换 repo 占位符 |
| [argocd-validate-example-ssh.yaml](argocd-validate-example-ssh.yaml) | 引用 `argocd-validate-v1` 的 SSH 示例 | 需 deploy key |
| [argocd-validate-git-server.yaml](argocd-validate-git-server.yaml) | 本地测试用 git daemon + 示例仓库,绕过外网 | 已实测 |
| [renovate-workflowtemplate.yaml](renovate-workflowtemplate.yaml) | 依赖更新 `ClusterWorkflowTemplate`(Renovate 45.4.0) | 模板/dry-run 已验证 |
| [renovate-configmap.yaml](renovate-configmap.yaml) | Renovate `config.js` 示例 | 已验证 |
| [renovate-cronworkflow.yaml](renovate-cronworkflow.yaml) | 每天定时跑 Renovate 的 CronWorkflow | server dry-run 已验证 |
| [renovate-once.yaml](renovate-once.yaml) | 手动跑一次(默认 `dry-run: lookup`) | server dry-run 已验证 |
| [preload-images.sh](preload-images.sh) | 把 quick-start 和示例镜像导入 kind 节点 | 已实测 |

## 二、使用方式

```bash
cd argo-proj/argo-workflow

# 首次运行前(节点代理失效或 Docker Hub 限流时)
bash labs/preload-images.sh

# 提交任意示例
argo submit -n argo labs/hello-world.yaml
argo wait -n argo @latest
argo get -n argo @latest
```

## 三、注意

- 镜像固定为 `busybox:1.36`;不要改成 `busybox:latest`,否则默认拉取策略是 `Always`,受限网络里容易失败。
- `preload-images.sh` 默认使用 colima 的 docker socket,可用 `COLIMA_DOCKER_HOST` 覆盖;
  节点名默认 `argocd-control-plane`,可用 `KIND_NODE` 覆盖。
- 这些清单只用于本地 kind 实验,没有配置生产所需的资源限制、RBAC 和外部制品仓库。
