# 03-清单来源:Helm、Kustomize、多源与 ApplicationSet

> **类型**:How-to(操作指南)
> **状态**:部分实测(2026-12-26;Helm 渲染与 values 优先级、多源、Kustomize 与 List generator 已实测;Helm 仓库源 + Git values 多源见 06 的实测,渲染错误定位未逐条验证)
> **版本基线**:Argo CD v3.5.6
> **适用**:配置 Helm、Kustomize、多源仓库,以及用 ApplicationSet 批量生成 Application
> **不覆盖**:全部源类型速查与 OCI / CMP / Terraform 等扩展(见 [06-源类型全解与扩展](06-源类型全解与扩展.md))、仓库布局(见 [10-仓库组织与生产布局](10-仓库组织与生产布局.md))

前提:已完成 [01-环境搭建与首个应用](01-环境搭建与首个应用.md) 的 Kustomize `guestbook` 实验。

## 一、目标与适用场景

- **目标**:搞清 Argo CD 从哪里拿清单(Helm / Kustomize / 多源),以及如何用 ApplicationSet 批量生成 Application。
- **适用**:已经用 Kustomize 部署过 01 的 guestbook,准备接入真实 Helm chart 或多环境。
- **不适用**:需要 Directory / OCI / CMP / Terraform 等完整源类型选择,直接查 [06-源类型全解与扩展](06-源类型全解与扩展.md)。

本篇要回答的问题:

- Argo CD 到底怎么执行 Helm?为什么 `helm list` 看不到它部署的 release?
- values 从哪来,优先级是什么?
- chart 在 Helm 仓库、values 在 Git 仓库,怎么组合?
- Kustomize 的 overlay / images 怎么用?
- ApplicationSet 和 app-of-apps 怎么选?
- 生成的 Application 归谁管,删 AppSet 会怎样?

## 二、Helm:Argo CD 只渲染,不安装

Argo CD 调 repo-server 执行 `helm template`,把输出当普通 YAML apply。所以:

- 集群里**没有 Helm release Secret**,`helm list` 看不到它。
- `helm rollback` 用不了,回滚靠 Argo CD 的 history 或 Git revert。
- Helm 的 hook 会被映射成 Argo CD 的 phase,但生命周期语义按 Argo CD 的规则走。

一个 Helm 类型的 Application:

```yaml
spec:
  source:
    repoURL: https://charts.example.com
    chart: myapp
    targetRevision: 1.2.3
    helm:
      releaseName: myapp
      valueFiles:
        - values-prod.yaml
      parameters:
        - name: image.tag
          value: "1.2.3"
      valuesObject:
        replicaCount: 2
```

values 的优先级从低到高:

| 优先级 | 来源 |
|--------|------|
| 1(最低) | chart 自带的 `values.yaml` |
| 2 | `valueFiles` 列表,后面的文件覆盖前面的 |
| 3 | `values`(内联 YAML 字符串) |
| 4 | `valuesObject`(内联结构化对象) |
| 5(最高) | `parameters`(`--set`) |

**不要同时用多种方式覆盖同一个字段**,否则排查会很痛苦。拿不准时看
`argocd app manifests` 的渲染结果。

**实测(2026-12-26)**:lab 仓库 `renovate/argocd-sync-lab` 的 `charts/myapp/` 是一个最小 chart,
Argo CD 从 Git 路径识别到 `Chart.yaml` 后按 Helm 渲染(`status.sourceType: Helm`)。

```bash
kubectl apply -f argo-proj/argocd/labs/sync/application-helm.yaml
argocd app manifests guestbook-helm-lab
```

`application-helm.yaml` 同时设置了 `helm.valueFiles: [values-prod.yaml]` 和
`helm.parameters: replicaCount=3`。实测渲染结果的关键行:

```text
greeting: hello from values-prod
replicas: 3
```

即 `parameters` 覆盖了 `values-prod.yaml` 里的 `replicaCount: 2`。同时执行 `helm list -A` 只有表头,
集群里没有 `myapp` 的 Helm release(Argo CD 只执行 `helm template`)。

## 三、多源:chart 和 values 分开放

chart 在 Helm 仓库、values 在自己的 Git 仓库,是常见做法:

```yaml
spec:
  sources:
    - repoURL: https://charts.example.com
      chart: myapp
      targetRevision: 1.2.3
      helm:
        valueFiles:
          - $values/envs/prod/values.yaml
    - repoURL: https://github.com/hchenxa/config.git
      targetRevision: main
      ref: values
```

`ref: values` 给第二个源起了个名字,第一个源用 `$values/...` 引用它。多源 Application 的
`status.sync.revisions` 会是一个数组,每个源一个 revision。

> **补充实测**:Helm 仓库作为 chart 源、Git 仓库提供 `values` 的多源组合见
> [06-源类型全解与扩展](06-源类型全解与扩展.md) 第 5.1.1 与第八节(本地 Helm 仓库 `helmrepo-multisource`)。

**实测(2026-12-26)**:清单在 `labs/sync/application-multisource.yaml`,两个源都指向同一个
Gitea 仓库,第二个源 `ref: values` 提供 `envs/prod/values.yaml`。

```bash
kubectl apply -f argo-proj/argocd/labs/sync/application-multisource.yaml
argocd app manifests guestbook-multisource-lab
kubectl -n argocd get application guestbook-multisource-lab -o jsonpath='{.status.sync.revisions}{"\n"}'
```

渲染结果里 `greeting: hello from envs/prod values`、`replicas: 2`;
`status.sync.revisions` 返回两个 revision 的数组:

```text
["744458fcf3509f998e79c91b0d0aadca3ecb07e1","744458fcf3509f998e79c91b0d0aadca3ecb07e1"]
```

## 四、Kustomize

Kustomize 类型支持 `path`、`images`、`replicas`、`commonAnnotations` 等覆盖。
注意 `kustomize.buildOptions`(比如 `--load-restrictor LoadRestrictionsNone`)**不是
Application 字段**,只能配在 `argocd-cm` 的全局配置里,改完要重启 repo-server。
版本要固定,避免本地 `kustomize build` 和 repo-server 渲染结果不一致。

01 里的 `argo-proj/argocd/labs/guestbook` 就是 Kustomize:Argo CD 看到 `kustomization.yaml`,
就会把 `deployment.yaml`、`service.yaml`、`configmap.yaml` 渲染成一个清单。

## 五、ApplicationSet:把重复的 Application 模板化

ApplicationSet 不直接创建业务资源,它**生成 Application**,再由 Application 去创建资源。
最常用的 List generator:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: guestbook
  namespace: argocd
spec:
  goTemplate: true
  generators:
    - list:
        elements:
          - env: dev
            namespace: guestbook-dev
          - env: prod
            namespace: guestbook-prod
  template:
    metadata:
      name: 'guestbook-{{.env}}'
    spec:
      project: default
      source:
        repoURL: https://github.com/hchenxa/reading-notes.git
        targetRevision: main
        path: argo-proj/argocd/labs/guestbook
      destination:
        server: https://kubernetes.default.svc
        namespace: '{{.namespace}}'
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - CreateNamespace=true
```

生成器一览:

| Generator | 输入 | 典型场景 |
|-----------|------|---------|
| List | 手写的元素列表 | 少量固定环境 |
| Cluster | 注册到 Argo CD 的集群及其 label | 每个集群一套 |
| Git(directories / files) | Git 仓库里的目录或 values 文件 | 每个目录 / 文件一个环境 |
| SCMProvider | GitHub / GitLab 等组织的仓库列表 | 每个仓库一个应用 |
| PullRequest | PR 列表 | 每个 PR 一套预览环境 |
| Matrix / Merge | 组合多个 generator | cluster × env 的笛卡尔积 |
| ClusterDecisionResource | 外部决策资源 | 高级调度场景 |
| Plugin | 自定义插件 | 内置 generator 不够时 |

生命周期:

- 生成的 Application 带 ownerReference;删 AppSet 会删子 Application。
- 子 Application 默认带 `resources-finalizer`,会继续删业务资源;
  `syncPolicy.preserveResourcesOnDeletion: true` 可以保留。
- 不要手工改 AppSet 生成的 Application —— 下一次生成会被覆盖。

`app-of-apps` 和 ApplicationSet 怎么选:

| 维度 | app-of-apps | ApplicationSet |
|------|-------------|----------------|
| 定义方式 | 一个 Application 管一组 Application YAML | 控制器按 generator 生成 |
| 动态发现 | 要自己维护清单 | 内置 cluster / git generator |
| 删除行为 | 取决于每个子 Application 的 finalizer | ownerReference + preserve 开关 |
| 适合 | 少量、结构稳定 | 多环境、多集群、大量重复 |

## 六、验证

- [ ] 同一个 nginx 应用分别用 directory、Helm、Kustomize 三种方式部署。
- [ ] 用 List generator 生成 dev / prod 两个 Application,改 generator 能增删。
- [ ] 解释为什么 `helm list` 看不到 Argo CD 部署的 chart。
- [ ] 用 `argocd app manifests` 定位一次 Helm 渲染错误。
- [ ] 能说出 app-of-apps 和 ApplicationSet 各自适合什么场景。

2026-12-26 实测覆盖:Helm 渲染与 values 优先级、多源、Kustomize(01)与 List generator(01);
Helm 仓库源 + Git values 多源见 06 第 5.1.1 与第八节;Helm 渲染错误的定位未单独演练。

## 七、常见错误

| 现象 | 原因 | 正确做法 |
|------|------|---------|
| 集群里看不到 Helm release,`helm list` 为空 | Argo CD 只执行 `helm template` 再 apply,不创建 Helm release | 回滚用 `argocd app history` 或 Git revert,不用 `helm rollback` |
| values 覆盖结果不符合预期 | 同时用 `valueFiles` / `values` / `valuesObject` / `parameters` 覆盖同一字段 | 只用一种方式,以 `argocd app manifests` 的渲染结果为准 |
| 在 Application 里写 `kustomize.buildOptions` 不生效 | 它不是 Application 字段 | 配在 `argocd-cm` 全局配置里,改完重启 repo-server |
| 多源 Application 找不到 values 路径 | 第二个源没有 `ref`,第一个源没用 `$values/...` 引用 | 给 values 源加 `ref: values`,在 chart 源用 `$values/...` |

## 八、下一步

- [04-多集群与多租户](04-多集群与多租户.md)
- [06-源类型全解与扩展](06-源类型全解与扩展.md) —— 全部源类型、OCI、CMP 扩展、Terraform 等 IaC 的接法
- [13-ApplicationSet生成器与渐进同步](13-ApplicationSet生成器与渐进同步.md) —— 生成器参数速查与 RollingSync 实验
- [00-概念与架构](00-概念与架构.md) 6.3 与第三节
