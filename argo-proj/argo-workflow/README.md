# Argo Workflows 学习笔记

> 一套在本机 kind 上从零跑通 Argo Workflows 的笔记:先理解 Workflow 如何变成 Pod,
> 再安装、提交 hello-world,最后掌握模板、参数/制品传递和常见排障。
>
> - 版本基线:**Argo Workflows v4.1.7**(2026-11-25 发布)
> - 环境基线:macOS + colima(4 vCPU / 6 GiB)+ kind,集群 `kind-argocd`,Kubernetes v1.36.1
> - 已实测:01 的安装与 hello-world、02 的 DAG/script、03 的参数与制品传递、04 的失败态排障、05 的两种 templateRef、07 的静态渲染与 kubeconform 校验、08 的模板/CronWorkflow dry-run 和 Gitea 端到端 PR 创建
> - 未逐条实测:02 中 resource/suspend/http 等模板只做字段说明;04 的生产化清单基于官方文档整理;05 的 GitHub/OCI 集成只做方案说明;07 的 SSH clone 端到端和 `argocd app diff` 凭据注入未实测;08 的 GitHub 真实 token 未实测

## 一、文件索引

| 文件 | 内容 | 状态 |
|------|------|------|
| [00-概念与架构](00-概念与架构.md) | Workflow 对象模型、controller / server / executor 分工、一次执行链路、与 Argo CD 的区别 | 部分实测 |
| [01-环境搭建与首个工作流](01-环境搭建与首个工作流.md) | kind 安装 quick-start、argo CLI、hello-world、UI 验证 | 部分实测(清理未执行) |
| [02-模板与执行模型](02-模板与执行模型.md) | container / script / resource / suspend、steps vs DAG、参数与制品字段、重试与超时 | 部分实测 |
| [03-参数与制品传递](03-参数与制品传递.md) | 用 parameters 传小文本、用 artifacts 传文件、MinIO 默认制品仓库验证 | 已实测 |
| [04-排障与生产化](04-排障与生产化.md) | 失败工作流定位、镜像拉取、卡住、控制器日志,以及上线前检查清单 | 部分实测 |
| [05-模板复用与跨仓库引用](05-模板复用与跨仓库引用.md) | WorkflowTemplate vs ClusterWorkflowTemplate、templateRef、GitHub/OCI 模板分发 | 部分实测(templateRef 已实测) |
| [06-CI与ArgoCD集成设计](06-CI与ArgoCD集成设计.md) | 用 Argo 体系做 CI、依赖更新、merge 后动作和 Argo CD 预检查的整体方案 | 设计稿 |
| [07-ArgoCD预检查WorkflowTemplate](07-ArgoCD预检查WorkflowTemplate.md) | `argocd-validate-v1` 的安装、HTTP/SSH 凭据、参数、diff 与排错 | 部分实测(静态校验已实测) |
| [08-依赖更新Renovate模板](08-依赖更新Renovate模板.md) | 用 Argo Workflows 定时跑 Renovate,做依赖更新 PR | 部分实测(Gitea 端到端已实测;GitHub token 未实测) |

**推荐顺序:00 → 01 → 02 → 03 → 04;05-08 按需查阅。** 如果只想先跑起来,直接看 01;
00 解释为什么每个任务会变成一个 Pod,02 是字段速查,03/04 按任务查阅,05 讲模板复用,06-08 讲 CI、Argo CD 预检查和依赖更新。

## 二、当前实验环境

- 集群:`kind-argocd`,单节点 control-plane,Kubernetes v1.36.1;与 Argo CD 共用。
- 命名空间:`argo`;`workflow-controller`、`argo-server`、`minio`、`httpbin` 四个 Deployment 全部 Running。
- 安装方式:v4.1.7 的 `quick-start-minimal.yaml`,包含 CRD、controller、server、MinIO 和默认制品仓库。
- 已验证的工作流:`hello-world`、`dag-diamond`、`script-result`、`params-artifacts`、`failing`。
- 本机注意:kind 节点内的代理指向 `host.docker.internal:7890`,colima 重启后可能失效;
  实验镜像先在宿主机拉取,再用 `docker save | ctr import` 导入节点。详见 [01](01-环境搭建与首个工作流.md)。

## 三、官方文档地图

| 主题 | 链接 | 什么时候看 |
|------|------|-----------|
| Quick Start | [quick-start](https://argo-workflows.readthedocs.io/en/stable/quick-start/) | 01 |
| Architecture | [architecture](https://argo-workflows.readthedocs.io/en/stable/architecture/) | 00 |
| Workflow Concepts | [workflow-concepts](https://argo-workflows.readthedocs.io/en/stable/workflow-concepts/) | 00 / 02 |
| Fields Reference | [fields](https://argo-workflows.readthedocs.io/en/stable/fields/) | 02 |
| Workflow Templates | [workflow-templates](https://argo-workflows.readthedocs.io/en/stable/workflow-templates/) | 02 |
| Parameters | [parameters](https://argo-workflows.readthedocs.io/en/stable/walk-through/parameters/) | 03 |
| Artifacts | [artifacts](https://argo-workflows.readthedocs.io/en/stable/walk-through/artifacts/) | 03 |
| Cron Workflows | [cron-workflows](https://argo-workflows.readthedocs.io/en/stable/cron-workflows/) | 02 |
| Limits | [limits](https://argo-workflows.readthedocs.io/en/stable/limits/) | 04 |
| Production | [production](https://argo-workflows.readthedocs.io/en/stable/production/) | 04 |
| Upgrading | [upgrading](https://argo-workflows.readthedocs.io/en/stable/upgrading/) | 版本升级 |

> 文档左上角有版本选择器。v4 的行为和 v3 有差异,不要拿 v3 的博客直接当准。

## 四、相关

- [Argo 学习笔记总览](../README.md)
- [Argo CD 学习笔记](../argocd/) —— 同一个 kind 集群上的 GitOps 实验
- [kubernetes/kind](../../kubernetes/kind/) —— kind 集群配置与节点代理修复
- [文档写作规范](../../docs/STYLE_GUIDE.md)
