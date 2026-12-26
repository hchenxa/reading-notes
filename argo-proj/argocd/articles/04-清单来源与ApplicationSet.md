# 清单从哪里来：Helm、Kustomize、多源与 ApplicationSet

> 上一篇我们把同步机制拆开了。现在回到更前面的问题：Argo CD 要的 desired state 到底从哪来？为什么 `helm list` 看不到它部署的 release？chart 和 values 能不能分开放？多个环境难道要复制一堆 Application？这一篇把清单来源和 ApplicationSet 一次讲清楚。

## 01 先看结论：Argo CD 只渲染，不安装

关于清单来源，先记住三句话：

- **Argo CD 的同步单位永远是 Kubernetes 资源。** 不管源是 Helm、Kustomize、纯目录还是插件，最终都要渲染成 Kubernetes YAML/JSON。
- **Helm 在 Argo CD 里只是渲染器。** repo-server 执行的是 `helm template`，再把输出当普通 YAML apply；集群里没有 Helm release Secret，所以 `helm list` 看不到它。
- **ApplicationSet 不是源类型。** 它只负责批量生成 Application，不直接创建业务资源。

| 原生源类型 | 典型用途 |
|-----------|---------|
| Helm | 已有 Helm chart 的应用 |
| Kustomize | overlay、多环境、按目录覆盖 |
| Directory | 纯 YAML / JSON，最朴素但也最容易被低估 |
| Plugin（CMP） | 自定义渲染器，前面几种搞不定时用 |

至于 Helm 的 hook，会被映射成 Argo CD 的 phase，但生命周期语义按 Argo CD 的规则走；`helm rollback` 在 Argo CD 里也用不了，回滚要靠 Argo CD 的 history 或 Git revert。

## 02 Helm：values 的优先级

先看一个 Helm 类型的 Application 长什么样：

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

values 的优先级从低到高：

| 优先级 | 来源 |
|--------|------|
| 1（最低） | chart 自带的 `values.yaml` |
| 2 | `valueFiles` 列表，后面的文件覆盖前面的 |
| 3 | `values`（内联 YAML 字符串） |
| 4 | `valuesObject`（内联结构化对象） |
| 5（最高） | `parameters`（`--set`） |

**不要同时用多种方式覆盖同一个字段**，否则排查会很痛苦。拿不准时，看一眼 `argocd app manifests` 的渲染结果。

我用一个放在 Git 仓库里的最小 Helm chart 实测过：Argo CD 在路径里看到 `Chart.yaml` 后，就会按 Helm 渲染（`status.sourceType: Helm`）。在 Application 里同时设置 `valueFiles: [values-prod.yaml]` 和 `parameters: replicaCount=3`，渲染结果的关键行是：

```text
greeting: hello from values-prod
replicas: 3
```

这印证了两条规则：`values-prod.yaml` 覆盖了 chart 默认值，而优先级最高的 `parameters` 又覆盖了 `values-prod.yaml` 里的 `replicaCount: 2`。此时执行 `helm list -A`，只有表头，集群里没有任何 `myapp` 的 Helm release。

## 03 多源：chart 和 values 分开放

chart 在 Helm 仓库、values 在自己的 Git 仓库，是很常见的做法：

```yaml
spec:
  sources:
    - repoURL: https://charts.example.com
      chart: myapp
      targetRevision: 1.2.3
      helm:
        valueFiles:
          - $values/envs/prod/values.yaml
    - repoURL: https://github.com/example/config.git
      targetRevision: main
      ref: values
```

规则其实不多，但容易记混：

- `sources` 存在时，会忽略 `source`。
- `$ref` 只能出现在 `helm.valueFiles` 路径**开头**，后面相对该仓库根目录。
- 带 `ref` 的源不能写 `chart`；如果还写了 `path`，那个目录也会被渲染成资源。
- 每个源有自己的 `targetRevision`；多源 Application 的 `status.sync.revisions` 是一个数组。

实测时我把两个源都指向同一个测试仓库，第二个源用 `ref: values` 提供 `envs/prod/values.yaml`。渲染结果里出现：

```text
greeting: hello from envs/prod values
replicas: 2
```

`status.sync.revisions` 返回两个 revision 的数组：

```text
["744458fcf3509f998e79c91b0d0aadca3ecb07e1","744458fcf3509f998e79c91b0d0aadca3ecb07e1"]
```

看到这个数组，就不用猜 Argo CD 到底读了哪个仓库的哪个提交。

## 04 Kustomize 与 Directory：不只是 YAML

Kustomize 是上一篇安装实验里最早接触的源类型：01 里那个最小的 nginx 应用带了 `kustomization.yaml`，Argo CD 看到它，就会把 `deployment.yaml`、`service.yaml`、`configmap.yaml` 渲染成一个清单。

Kustomize 类型支持 `path`、`images`、`replicas`、`commonAnnotations` 等覆盖。这里有个坑需要提前知道：`kustomize.buildOptions`（比如 `--load-restrictor LoadRestrictionsNone`）**不是 Application 字段**，只能配在 `argocd-cm` 的全局配置里，改完还要重启 repo-server。另外，版本要固定，避免本地 `kustomize build` 和 repo-server 的渲染结果不一致。

Directory 则是最朴素的一类：目录里的 YAML / JSON 直接当清单用。它没有 Helm 的 values，也没有 Kustomize 的 overlay，胜在直白——简单应用、实验清单、或者已经由 CI 预渲染好的目录，用它就够了。

## 05 ApplicationSet：把重复的 Application 模板化

ApplicationSet 不直接创建业务资源，它**生成 Application**，再由 Application 去创建资源。最常用的 List generator 是这样：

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

生成器远不止 List：

| Generator | 输入 | 典型场景 |
|-----------|------|---------|
| List | 手写的元素列表 | 少量固定环境 |
| Git（directories / files） | Git 仓库里的目录或 values 文件 | 每个目录 / 文件一个环境 |
| Cluster | 注册到 Argo CD 的集群及其 label | 每个集群一套 |
| SCMProvider | GitHub / GitLab 等组织的仓库列表 | 每个仓库一个应用 |
| PullRequest | PR 列表 | 每个 PR 一套预览环境 |
| Matrix / Merge | 组合多个 generator | cluster × env 的笛卡尔积 |
| Plugin | 自定义插件 | 内置 generator 不够时 |

生成出来的 Application 带 ownerReference，删 ApplicationSet 会删子 Application；子 Application 默认带 `resources-finalizer`，会继续删业务资源，除非加上 `syncPolicy.preserveResourcesOnDeletion: true`。另外，**不要手工改 ApplicationSet 生成的 Application**——下一次生成会被覆盖。

那么 ApplicationSet 和 app-of-apps 怎么选？

| 维度 | app-of-apps | ApplicationSet |
|------|-------------|----------------|
| 定义方式 | 一个 Application 管一组 Application YAML | 控制器按 generator 生成 |
| 动态发现 | 要自己维护清单 | 内置 cluster / git generator |
| 删除行为 | 取决于每个子 Application 的 finalizer | ownerReference + preserve 开关 |
| 适合 | 少量、结构稳定 | 多环境、多集群、大量重复 |

## 06 生成器实验：Git directories 与 Matrix

### Git directories：一个目录一个 Application

```yaml
spec:
  goTemplate: true
  generators:
    - git:
        repoURL: https://github.com/example/app-config.git
        revision: main
        directories:
          - path: generators/git-dirs/apps/*
  template:
    metadata:
      name: 'gitgen-{{.path.basename}}'
    spec:
      project: default
      source:
        repoURL: https://github.com/example/app-config.git
        targetRevision: main
        path: '{{.path.path}}'
      destination:
        name: in-cluster
        namespace: 'gitgen-{{.path.basename}}'
      syncPolicy:
        syncOptions:
          - CreateNamespace=true
```

实测生成 2 个 Application：

```text
gitgen-app1   OutOfSync   Missing
gitgen-app2   OutOfSync   Missing
```

这里 `.path.path` 是目录在仓库里的路径，直接给 `source.path`；`.path.basename` 是目录名，适合拼 Application 名和 namespace。

### Matrix：笛卡尔积

Matrix 把 Git directories 与 List 元素组合起来：

```yaml
spec:
  goTemplate: true
  generators:
    - matrix:
        generators:
          - git:
              repoURL: https://github.com/example/app-config.git
              revision: main
              directories:
                - path: generators/git-dirs/apps/*
          - list:
              elements:
                - env: dev
                - env: prod
  template:
    metadata:
      name: 'matrix-{{.path.basename}}-{{.env}}'
```

2 个目录 × 2 个环境，实测生成 4 个 Application：

```text
matrix-app1-dev    OutOfSync   Missing
matrix-app1-prod   OutOfSync   Missing
matrix-app2-dev    OutOfSync   Missing
matrix-app2-prod   OutOfSync   Missing
```

注意 Matrix 是**笛卡尔积**：元素一多，生成数量会迅速膨胀。如果只是需要给同一个元素补充字段，而不是做乘法，应该考虑 Merge generator。

## 07 RollingSync：让多环境分批上线

ApplicationSet 默认一次性处理所有生成的 Application。如果希望 dev 先上、健康后再上 prod，可以用 `RollingSync` 渐进同步。

首先要注意：Progressive Syncs 在 v3.5.6 还是 Beta 特性，默认没开。需要在 `argocd-cmd-params-cm` 中打开开关并重启 controller：

```bash
kubectl -n argocd patch cm argocd-cmd-params-cm --type=merge \
  -p '{"data":{"applicationsetcontroller.enable.progressive.syncs":"true"}}'
kubectl -n argocd rollout restart deployment/argocd-applicationset-controller
kubectl -n argocd rollout status deployment/argocd-applicationset-controller --timeout=120s
```

然后给 ApplicationSet 加上 strategy：

```yaml
spec:
  strategy:
    type: RollingSync
    rollingSync:
      steps:
        - matchExpressions:
            - key: env
              operator: In
              values: [dev]
        - matchExpressions:
            - key: env
              operator: In
              values: [prod]
  generators:
    - list:
        elements:
          - env: dev
          - env: prod
  template:
    metadata:
      name: 'rolling-{{.env}}'
      labels:
        env: '{{.env}}'
```

为了观察“前一步不 Healthy 不推进”，我故意把 `rolling/dev` 的 Deployment readinessProbe 指向 `/not-ready`（返回 404），`rolling/prod` 指向 `/`，模板里也不写 `automated` 同步策略。

应用后实测：

```text
rolling-dev    Synced     Progressing
rolling-prod   OutOfSync  Missing
```

此时 `rolling-prod` 没有 `operationState`，说明根本没被触发 sync，对应的 namespace 也没有创建。controller 日志写得很清楚：

```text
step 1: [rolling-dev]
step 2: [rolling-prod]
Application allowed to sync before maxUpdate?: map[rolling-dev:true]
triggering sync for application: rolling-dev, prune enabled: false
```

把 `rolling/dev` 的 readinessProbe 改回 `/` 并 push 后，dev 被重新同步并变为 Healthy，随后 prod 才被放行：

```text
rolling-dev    Synced   Healthy
rolling-prod   Synced   Healthy
```

controller 日志里的放行名单也从只有 `rolling-dev` 变成 `map[rolling-dev:true rolling-prod:true]`，`rolling-prod` namespace 才出现。

两个容易忽略的细节：RollingSync 会**强制关闭生成 Application 的自动同步**，由 ApplicationSet controller 负责触发同步；`matchExpressions` 读的是生成出来的 Application label。至于 `maxUpdate`、`deletionOrder: Reverse` 这些进阶字段，官方文档有说明，我这次没有单独验证。

## 08 常见错误速查

| 现象 | 原因 | 正确做法 |
|------|------|---------|
| 集群里看不到 Helm release，`helm list` 为空 | Argo CD 只执行 `helm template` 再 apply，不创建 Helm release | 回滚用 `argocd app history` 或 Git revert，不用 `helm rollback` |
| values 覆盖结果不符合预期 | 同时用 `valueFiles` / `values` / `valuesObject` / `parameters` 覆盖同一字段 | 只用一种方式，以 `argocd app manifests` 为准 |
| 在 Application 里写 `kustomize.buildOptions` 不生效 | 它不是 Application 字段 | 配在 `argocd-cm` 全局配置里，改完重启 repo-server |
| 多源 Application 找不到 values 路径 | 第二个源没有 `ref`，第一个源没用 `$values/...` 引用 | 给 values 源加 `ref: values`，在 chart 源用 `$values/...` |
| 配了 `RollingSync` 但应用不会自动 sync | 开关未开启，或 controller 未重启 | patch `argocd-cmd-params-cm` 后重启 controller |
| RollingSync 第二步一直不开始 | 第一步里有 Application 不是 Healthy | 先修好上一步的探针或镜像问题 |
| Matrix 生成的 Application 过多 | Matrix 是笛卡尔积 | 控制元素数量，或改用 Merge |

## 09 收个尾

这一篇的核心就一句话：**Argo CD 把各种来源渲染成 Kubernetes 清单，再由 Application 去同步；ApplicationSet 负责把 Application 本身也模板化。**

- Helm 只 `helm template`，`helm list` 看不到 release；
- values 有多层来源，优先级要心里有数；
- 多源放在 `spec.sources` 里，用 `$values/...` 跨仓库引用；
- ApplicationSet 用 generator 批量生成 Application，Matrix 是笛卡尔积；
- 要做分批上线，可以打开 RollingSync，让前一步 Healthy 再推进下一步。

下一篇，我们把视角从单集群扩展到多集群与多租户：怎么用 Cluster Secret 接第二个集群，怎么用 AppProject 和 RBAC 划出团队边界。

---

> 我是 {{作者名}},{{一句话简介}}。如果你觉得今天这篇有收获,欢迎**点赞、在看、转发**三连,我们下篇见。
