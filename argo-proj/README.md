# Argo 学习笔记

Argo 不是一个单独的工具,而是一组围绕 Kubernetes 的交付工具。这个目录把 Argo 项目族的笔记放在一起,
共用一套 kind 实验环境;每个子项目仍有自己的阅读顺序、实验清单和版本基线。

## 一、子项目索引

| 子项目 | 内容 | 状态 |
|--------|------|------|
| [Argo CD](argocd/) | GitOps 持续交付:概念与架构、同步机制、ApplicationSet、多集群与多租户、RBAC 与本地用户、GitOps Secret 管理、生产化与排障 | 已有 00-16 共 17 篇 |
| [Argo Workflows](argo-workflow/) | Kubernetes 原生工作流:对象模型、kind 安装、模板与执行模型、参数/制品传递、模板复用、CI 集成、Argo CD 预检查、依赖更新、排障 | 00-08 共 9 篇 |
| Argo Rollouts | 渐进式发布:Canary、BlueGreen、AnalysisRun | 规划中 |
| Argo Events | 事件驱动:EventSource、Sensor、Trigger | 规划中 |

> 当前阶段先做深 Argo CD;Argo Rollouts / Argo Events 待后续启动,Argo Workflows 已有独立系列。

> **注意**:原来的 `/ArgoCD/` 路径已迁移到 `/argo-proj/argocd/`;docsify 不会自动做旧链接跳转,
> 外部书签需要手动更新。

## 二、版本与环境基线

| 项 | 当前基线 | 说明 |
|----|---------|------|
| Argo CD | v3.5.6 | 见 [argocd/README.md](argocd/README.md) |
| Argo Workflows | v4.1.7 | 2026-11-25 发布;见 [argo-workflow/README.md](argo-workflow/README.md) |
| Kubernetes | v1.36.1 | `kind-argocd` 单节点集群 |
| 本机环境 | macOS + colima(4 vCPU / 6 GiB)+ kind | Argo CD 与 Argo Workflows 共用该集群 |

两个子项目都装在同一个 `kind-argocd` 集群里,但使用不同的命名空间和 CRD:

- Argo CD:`argocd` 命名空间,`applications.argoproj.io` / `appprojects.argoproj.io` 等;
- Argo Workflows:`argo` 命名空间,`workflows.argoproj.io` / `workflowtemplates.argoproj.io` 等。

它们共享 `argoproj.io` API 组,但控制器和 CRD 相互独立,不要因为前缀相同就把两者混为一谈。

## 三、目录约定

- 每个子项目一个目录,入口是 `README.md`,正文用 `NN-Title.md` 连续编号。
- 实验清单和脚本放在子项目的 `labs/` 下,不混进正文。
- 同一主题只保留一个 canonical 文档;跨子项目的对比放在本 README 或对应文档的"相关"一节。
- 所有文档遵循 [docs/STYLE_GUIDE.md](../docs/STYLE_GUIDE.md);新增文档后同步更新本目录和子项目 README 的索引。

## 四、相关

- [Argo CD 学习笔记](argocd/)
- [Argo Workflows 学习笔记](argo-workflow/)
- [kubernetes/kind](../kubernetes/kind/) —— kind 集群配置与节点代理修复
- [Knative](../Knative/) —— 同样在本机 kind 上踩过资源 / 代理 / inotify 的坑
- [Istio](../Istio/) —— Gateway、多集群相关笔记
- [文档写作规范](../docs/STYLE_GUIDE.md)
