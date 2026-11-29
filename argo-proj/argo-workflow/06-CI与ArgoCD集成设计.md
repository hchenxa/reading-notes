# 用 Argo 体系做 CI 与 Argo CD 预检查:方案设计

> **类型**:Explanation(解释)
> **状态**:设计稿(2026-11-29)
> **版本基线**:Argo Workflows v4.1.7 / Argo CD v3.5.6;Argo Events 尚未部署
> **适用**:评估用 Argo 体系替代或补充 GitHub Actions / Cloud Build,并为 Argo CD 仓库做 merge 前校验
> **不覆盖**:具体仓库的构建脚本、GitHub App 创建、GKE 集群与节点池规划

## 一、结论先行

- **Argo Workflows 可以跑 CI,但它只是执行引擎**,不是 GitHub Actions 的完整替代品。触发、状态回报、缓存、PR 隔离、自动扩缩都要另外补。
- **模板复用是它的强项**:平台团队用 `ClusterWorkflowTemplate` 提供标准步骤,业务仓库只写一个很薄的 Workflow。
- **Dependabot 不能靠 Argo Workflows 替代**;应该用 Renovate,Argo Workflows 只负责用 `CronWorkflow` 定时调度。
- **merge 后动作**需要 Argo Events 接 GitHub webhook,再触发 Workflow;Workflows 本身没有 webhook 接收器。
- **Argo CD 预检查**由 Workflow 执行“渲染 + schema 校验 + 可选 diff”;本仓库已经提供 `argocd-validate-v1` 模板。

一句话:**Argo Workflows 负责“跑”,Argo Events 负责“触发”,Argo CD 负责“比”,GitHub API 负责“回报”。**

## 二、需求与组件映射

| 需求 | 主组件 | 还需要补什么 | 主要风险 |
|------|--------|-------------|---------|
| 1) 不用 GitHub Actions 跑 CI | Argo Workflows | 触发、GitHub 状态回报、缓存、构建工具、PR 隔离 | fork PR 拿到 secret;构建负载打满集群 |
| 2) 替代 Dependabot | Renovate | GitHub token/App、Renovate 配置、CI 接入 | 权限过大;自动 PR 触发构建风暴 |
| 3) PR merge 后做动作 | Argo Events + Workflows | 公网 webhook、HMAC、幂等、Argo CD/sync 权限 | 重复触发;过宽的部署权限 |
| 4) Argo CD 资源 merge 前校验 | Argo Workflows + Argo CD | render、schema 校验、可选 diff/preview、CI token | CRD schema 缺失;预览环境隔离 |

## 三、总体架构

```text
GitHub PR / merge webhook
        │
        ▼
Argo Events(EventSource + Sensor)
        │ 触发
        ▼
Argo Workflow
  ├─ checkout / build / test / scan
  ├─ Argo CD 预检查(render + validate + diff)
  └─ 回报 GitHub status / check
        │
        ├─ PR 阶段:阻断未通过检查的 merge
        └─ merge 后:argocd sync / 打 tag / 通知

Renovate CronWorkflow ──> 依赖更新 PR ──> 同一套 CI
```

分层看:

| 层 | 组件 | 职责 |
|----|------|------|
| 触发层 | Argo Events / Cloud Build trigger | 接 webhook、过滤事件、传参 |
| 编排层 | Argo Workflows | 编排步骤、重试、超时、日志、制品 |
| 模板层 | `ClusterWorkflowTemplate` | 平台标准步骤,业务仓库复用 |
| 执行层 | 任务 Pod | 构建、测试、扫描、校验 |
| 回报层 | GitHub API | commit status / check run、PR 评论 |
| 部署层 | Argo CD | diff、sync、preview Application |

## 四、四条链路的落地方式

### 4.1 CI 执行链路

1. GitHub webhook 指向 Argo Events 的 EventSource;
2. Sensor 过滤 `pull_request` 的 `opened` / `synchronize` / `reopened`,把 repo、PR 号、head SHA 传给 Workflow;
3. Workflow 通过 `templateRef` 引用平台模板,例如 `ci-go-v1`、`ci-node-v1`、`docker-build-v1`;
4. 最后一步调 GitHub Checks/Statuses API,把结果写回 PR。

**模板设计建议**:

- 每个技术栈一个 `ClusterWorkflowTemplate`,对象名带版本,例如 `ci-go-v1`;
- 参数面只暴露 repo、revision、命令入口、镜像 tag 等必要项,不要把任意 shell 命令当参数;
- 构建产物用对象存储/registry,不要依赖 Pod 本地磁盘;
- 模板变更走评审,并用版本号隔离影响范围。

**必须补的 CI 能力**:

| 能力 | GitHub Actions 自带 | Argo Workflows 需要 |
|------|---------------------|---------------------|
| 触发 | `on:` | Argo Events 或 Cloud Build |
| 状态回报 | 自动 | 调 GitHub API 的步骤 |
| checkout | `actions/checkout` | git 容器 + token/deploy key |
| cache | `actions/cache` | PVC / 对象存储 / registry cache |
| 并发与隔离 | runner 隔离 | namespace、SA、NetworkPolicy、资源配额 |
| 自动扩缩 | GitHub runner | cluster autoscaler / Karpenter |

> **安全重点**:Argo Workflows 没有 GitHub Actions 对 fork PR 的 secret 保护。外部 PR 必须跑在无 secret、无集群权限的隔离环境;或者只对内部 PR 启用 CI。

### 4.2 依赖更新

Dependabot 是 GitHub 托管服务,无法原样自托管。推荐 **Renovate**:

- 用 `CronWorkflow` 定时跑 Renovate 容器;
- Renovate 负责发现依赖、改文件、开 PR;
- PR 再触发 4.1 的 CI,形成闭环;
- Renovate 需要 GitHub token 或 GitHub App,权限只给目标仓库的读写。

Argo Workflows 在这里只提供“定时 + 运行 + 日志”,不提供依赖图分析。具体模板和用法见
[08-依赖更新Renovate模板](08-依赖更新Renovate模板.md)。

### 4.3 merge 后的 post hook

1. GitHub webhook 推 `pull_request` 事件;
2. Argo Events Sensor 过滤 `action == closed && pull_request.merged == true`;
3. 把 repo、PR 号、merge commit SHA、base branch 作为参数传给 Workflow;
4. Workflow 执行 `argocd app sync`、打 tag、发通知、更新 changelog 等。

注意点:

- webhook 配 HMAC secret,验证来源;
- 用 merge commit SHA 做幂等键,避免重复触发;
- Workflow 的 ServiceAccount 只给必要的 Argo CD/通知权限;
- 如果 GitHub 到集群没有公网入口,可以让 Cloud Build 触发器做中转,再调用 Argo Workflows API。

### 4.4 Argo CD 资源的 PR 预检查

建议分三层,不要只做其中一层:

| 层 | 做什么 | 能发现什么 |
|----|--------|-----------|
| 渲染 | `kustomize build` / `helm template` | 模板错误、路径错误、values 缺失 |
| schema | `kubeconform` / `conftest` | 字段错误、API 版本错误、策略违规 |
| diff | `argocd app diff --local` / preview Application | 与 live 集群的差异、Argo CD 项目/集群限制 |

本仓库提供 `argocd-validate-v1` 模板,覆盖前两层,并把第三层做成可选步骤。详见
[07-ArgoCD预检查WorkflowTemplate](07-ArgoCD预检查WorkflowTemplate.md)。

**几个容易踩的边界**:

- `argocd app diff --local` 的 `--local` 必须是**目录**,不是单个 YAML 文件;
- project role 不能授 `clusters, get`;要访问 cluster 详情,必须在 `argocd-rbac-cm` 里给专用账号配全局 RBAC;
- `kubeconform` 默认不认识 Argo CD CRD,`-ignore-missing-schemas` 会跳过;要校验 Application/ApplicationSet 字段,需要自定义 schema 或 preview 集群的 `kubectl apply --dry-run=server`;
- preview Application 必须指向 preview 集群/命名空间,不能直接 sync 生产。

## 五、Cloud Build 与 Argo Workflows 的关系

| 维度 | Cloud Build | Argo Workflows |
|------|-------------|----------------|
| 触发 | GitHub/GitLab webhook、Pub/Sub | Argo Events 或外部触发 |
| 构建环境 | Google 托管 | 自己的 Kubernetes 集群 |
| 状态回报 | 内置 | 自己调 GitHub API |
| 模板复用 | 构建配置文件 | `ClusterWorkflowTemplate` |
| 与 Argo CD 集成 | 需要自己写步骤 | 原生在同一集群,权限/网络更近 |
| 运维成本 | 低 | 高(集群、隔离、扩缩、日志) |

建议**渐进迁移**,不要一次性替换:

1. 保留 Cloud Build 做触发和构建;
2. 把 Argo CD 预检查、merge 后动作先迁到 Argo Workflows;
3. 模板和触发链路稳定后,再把构建步骤迁过来;
4. 如果 Cloud Build 已经满足 CI,Argo Workflows 只做 Argo 相关编排,可能是更划算的组合。

## 六、权限与安全边界

- **GitHub**:CI 状态回报用 GitHub App(Checks API)或 token(commit status);权限只给目标仓库。fork PR 不注入 secret。
- **Argo CD**:预检查用专用账号/token;`argocd app diff` 需要 `applications, get`、`clusters, get`、`repositories, get`;`clusters` 权限只能在全局 RBAC 里给,不能放 project role。
- **Workflow**:每个团队独立 namespace;ServiceAccount 只给必要权限;禁止 `cluster-admin`。
- **Secret**:用 External Secrets/Sealed Secrets,不要把 token 写进 Workflow YAML;secret 只挂载到需要的步骤。
- **网络**:PR 构建 Pod 限制 egress;preview 环境独立 namespace/集群;webhook 入口加 HMAC 和限流。
- **资源**:给构建 Pod 配 requests/limits、ResourceQuota 和 NetworkPolicy,避免 CI 打满集群。

## 七、分阶段落地计划

| 阶段 | 目标 | 验收 |
|------|------|------|
| 1 | 单仓库 PoC:webhook → Workflow → GitHub status | PR 能看到红绿;失败能定位到步骤 |
| 2 | 模板库:`ci-<stack>-v1` | 新仓库只写薄 Workflow;模板升级可控 |
| 3 | Renovate CronWorkflow | 能按时开 PR;PR 走同一套 CI |
| 4 | merge 后 Sensor + Workflow | merged PR 自动 sync/通知;重复触发可防 |
| 5 | Argo CD 预检查 | 静态校验必过;可选 diff/preview;merge 前卡点 |

## 八、常见误解

| 误解 | 实际 |
|------|------|
| "Argo Workflows 是 GitHub Actions 的替代品" | 它只提供执行;触发、状态、缓存、隔离要自己补 |
| "Argo Workflows 能接 GitHub webhook" | 不能;要 Argo Events 或外部触发 |
| "ClusterWorkflowTemplate 能直接指向 GitHub 仓库" | 不能;`templateRef` 只认集群里的 CRD,跨仓库要靠 GitOps/CI 先同步模板 |
| "Argo Workflows 能替代 Dependabot" | 不能;用 Renovate,Workflows 只负责定时调度 |
| "Argo CD project role 能给 clusters 权限" | 不能;`clusters` 是全局 RBAC 资源 |
| "预览环境可以直接 sync 生产集群" | 不可以;PR 代码不可信,必须用隔离的 preview 集群/命名空间 |

## 九、参考

- [Argo Workflows 文档](https://argo-workflows.readthedocs.io/en/stable/)(v4.1.7)
- [Argo Events 文档](https://argoproj.github.io/argo-events/)(未在本机部署)
- [Argo CD RBAC](https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/)(v3.5.6)
- [ApplicationSet Pull Request Generator](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators-Pull-Request/)(v3.5.6)
- [GitHub Checks API](https://docs.github.com/en/rest/checks)
- [Renovate 自托管](https://docs.renovatebot.com/self-hosted-configuration/)
- [07-ArgoCD预检查WorkflowTemplate](07-ArgoCD预检查WorkflowTemplate.md) —— 可直接引用的模板与用法
