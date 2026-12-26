# 13-ApplicationSet 生成器与渐进同步:参数速查与 RollingSync 实验

> **类型**:Reference(参考)
> **状态**:部分实测(2026-12-26;Git directories / Matrix generator 与 RollingSync 已实测;Cluster / SCMProvider / PullRequest / Merge 等生成器未测)
> **版本基线**:Argo CD v3.5.6(Progressive Syncs 为 Beta 特性)
> **适用**:查 ApplicationSet generator 的输入与参数,或配置 RollingSync 渐进同步
> **不覆盖**:ApplicationSet 基础与 app-of-apps 对比(见 [03-清单来源与ApplicationSet](03-清单来源与ApplicationSet.md))、ApplicationSet 跨仓库删除排障(见 [11-ApplicationSet跨仓库删除排障](11-ApplicationSet跨仓库删除排障.md))、通知与同步窗口(见 [14-通知同步窗口与生产巡检](14-通知同步窗口与生产巡检.md))

## 一、速查:生成器与适用场景

| 生成器 | 输入 | 典型输出参数 | 适用 | 实测状态 |
|--------|------|-------------|------|---------|
| List | 手写 `elements` | 元素里的自定义键(如 `.env`) | 少量固定环境 | 已实测(01) |
| Git(directories) | 仓库内目录 glob | `.path.path`、`.path.basename` | 每个目录一个 Application | 已实测(本篇) |
| Git(files) | 匹配的 values / 配置文件 | 文件路径与解析出的参数 | 每个文件一个 Application | 未实测 |
| Cluster | 注册到 Argo CD 的集群与 label | 集群 name / server / labels | 每个集群一套 | 未实测 |
| SCMProvider | GitHub / GitLab 组织下的仓库 | 仓库列表 | 每个仓库一个应用 | 未实测 |
| PullRequest | PR 列表 | PR 编号 / 分支信息 | 每个 PR 一套预览环境 | 未实测 |
| Matrix | 多个 generator 的笛卡尔积 | 各 generator 参数组合 | cluster × env、目录 × 环境 | 已实测(本篇) |
| Merge | 按指定 key 合并多个 generator | 合并后的参数 | 需要补充字段而非乘积 | 未实测 |
| ClusterDecisionResource | 外部决策资源 | 决策结果 | 高级调度场景 | 未实测 |
| Plugin | 自定义程序输出参数 | 自定义 | 内置 generator 不够 | 未实测 |

## 二、字段与默认值

### 2.1 ApplicationSet 顶层字段

| 字段 | 取值 / 默认值 | 说明 |
|------|--------------|------|
| `spec.generators` | 必填 | generator 列表;Matrix / Merge 内再嵌套 generators |
| `spec.template` | 必填 | Application 模板;`metadata.name` 等字段按参数渲染 |
| `spec.goTemplate` | 建议显式 `true` | 本文实验都用 Go template 语法(如 `{{.path.basename}}`) |
| `spec.strategy.type` | 默认一次性同步;渐进同步用 `RollingSync` | `RollingSync` 为 Beta 特性,需要显式开启 |
| `spec.strategy.rollingSync.steps` | 有序列表 | 每步有 `matchExpressions`,可选 `maxUpdate` |
| `spec.strategy.rollingSync.deletionOrder` | 默认 `AllAtOnce`;可选 `Reverse` | `Reverse` 需要 `RollingSync` 且按步反序删 Application |
| `maxUpdate` | 默认 100% | 限制单步内并发更新的 Application 数量 |
| `spec.template.spec.syncPolicy` | 渐进同步下**不要写 `automated`** | RollingSync 会强制生成的应用关闭自动同步,由 ApplicationSet controller 触发 |

### 2.2 Git directories generator 参数

| 参数(Go template) | 示例值 | 说明 |
|-------------------|--------|------|
| `.path.path` | `generators/git-dirs/apps/app1` | 目录相对仓库根的路径,可直接给模板的 `source.path` |
| `.path.basename` | `app1` | 目录名,适合拼 Application 名和 namespace |
| 自定义 List 元素 | `.env` = `dev` / `prod` | Matrix 中与 Git 参数一起使用 |

## 三、约束与边界

- **渐进同步要先开启**:在 `argocd-cmd-params-cm` 设置
  `applicationsetcontroller.enable.progressive.syncs: "true"`(或给 controller 设环境变量
  `ARGOCD_APPLICATIONSET_CONTROLLER_ENABLE_PROGRESSIVE_SYNCS=true`),然后重启
  `argocd-applicationset-controller`;不开启时 `strategy.rollingSync` 不生效。
- **按生成 Application 的 label 分步**:`matchExpressions` 读的是生成出来的 Application label,
  不是模板里的任意字段;同一 step 内多个表达式是 AND,`In` / `NotIn` 列表内是 OR;不匹配任何 step 的
  Application 不会被渐进同步,只能手动 sync。
- **上一步必须全部 Healthy**:RollingSync 只等待 Application 的健康状态,不等 Rollout 控制器;
  前一步任何一个应用不 Healthy,后续步骤都不会被触发。
- **不要给模板配 `automated` 同步**:RollingSync 会强制生成的应用关闭自动同步并打警告;
  同步由 ApplicationSet controller 写 Application 的 `operation` 字段触发,同步窗口和 retry 仍然生效。
- **Git generator 是周期评估**:改 Git 后 controller 按自身周期重新评估;本轮实验通过给 ApplicationSet
  加 `argocd.argoproj.io/refresh: hard` 注解触发重新生成,不是所有版本都保证这个行为。
- `maxUpdate`、`deletionOrder: Reverse`、Cluster / SCMProvider / PullRequest / Merge / Plugin 生成器
  未在本轮实测,使用前对照官方文档确认字段。

## 四、示例

实验清单在 `argo-proj/argocd/labs/sync/appset/`,Gitea 仓库 `renovate/argocd-sync-lab` 里的
`generators/` 与 `rolling/` 目录是源(本地副本在 `labs/sync/gitea-src/`)。

### 4.1 Git directories generator

```yaml
spec:
  goTemplate: true
  generators:
    - git:
        repoURL: http://gitea.argo.svc:3000/renovate/argocd-sync-lab.git
        revision: main
        directories:
          - path: generators/git-dirs/apps/*
  template:
    metadata:
      name: 'gitgen-{{.path.basename}}'
    spec:
      project: default
      source:
        repoURL: http://gitea.argo.svc:3000/renovate/argocd-sync-lab.git
        targetRevision: main
        path: '{{.path.path}}'
      destination:
        name: in-cluster
        namespace: 'gitgen-{{.path.basename}}'
      syncPolicy:
        syncOptions:
          - CreateNamespace=true
```

完整清单位于 `labs/sync/appset/appset-git-dirs.yaml`。应用后实测生成 2 个 Application:

```bash
kubectl apply -f argo-proj/argocd/labs/sync/appset/appset-git-dirs.yaml
kubectl -n argocd get applications | grep gitgen-
```

```text
gitgen-app1   OutOfSync   Missing
gitgen-app2   OutOfSync   Missing
```

### 4.2 Matrix generator

Matrix 把 Git directories 与 List 元素做笛卡尔积:

```yaml
spec:
  goTemplate: true
  generators:
    - matrix:
        generators:
          - git:
              repoURL: http://gitea.argo.svc:3000/renovate/argocd-sync-lab.git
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

完整清单位于 `labs/sync/appset/appset-matrix.yaml`。应用后实测生成 4 个 Application:

```bash
kubectl apply -f argo-proj/argocd/labs/sync/appset/appset-matrix.yaml
kubectl -n argocd get applications | grep matrix-
```

```text
matrix-app1-dev    OutOfSync   Missing
matrix-app1-prod   OutOfSync   Missing
matrix-app2-dev    OutOfSync   Missing
matrix-app2-prod   OutOfSync   Missing
```

### 4.3 RollingSync 渐进同步

先开启渐进同步并重启 controller:

```bash
kubectl -n argocd patch cm argocd-cmd-params-cm --type=merge \
  -p '{"data":{"applicationsetcontroller.enable.progressive.syncs":"true"}}'
kubectl -n argocd rollout restart deployment/argocd-applicationset-controller
kubectl -n argocd rollout status deployment/argocd-applicationset-controller --timeout=120s
```

ApplicationSet 关键片段(`labs/sync/appset/appset-rolling.yaml`):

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

为了观察"前一步不 Healthy 不推进",`rolling/dev` 的 Deployment 故意把 readinessProbe 指向
`/not-ready`(返回 404),`rolling/prod` 指向 `/`;模板不带 `automated` 同步策略。

应用后实测:

```bash
kubectl apply -f argo-proj/argocd/labs/sync/appset/appset-rolling.yaml
kubectl -n argocd get applications | grep rolling-
```

```text
rolling-dev    Synced     Progressing
rolling-prod   OutOfSync  Missing
```

此时 `rolling-prod` 没有 `operationState`(没有被触发 sync),namespace `rolling-prod` 也没有创建。
controller 日志:

```text
step 1: [rolling-dev]
step 2: [rolling-prod]
Application allowed to sync before maxUpdate?: map[rolling-dev:true]
triggering sync for application: rolling-dev, prune enabled: false
```

把 `rolling/dev` 的 readinessProbe 改回 `/` 并 push(本机实测用
`argocd.argoproj.io/refresh: hard` 注解触发 ApplicationSet 重新评估)后,dev 被 RollingSync
重新同步并变为 Healthy,随后 prod 才被放行:

```text
rolling-dev    Synced   Healthy
rolling-prod   Synced   Healthy
```

controller 日志中 `allowed to sync before maxUpdate` 从只有 `rolling-dev` 变成
`map[rolling-dev:true rolling-prod:true]`,namespace `rolling-prod` 出现。

### 4.4 清理

```bash
kubectl -n argocd delete applicationset git-dirs-lab matrix-lab rolling-lab
kubectl delete namespace rolling-dev rolling-prod --ignore-not-found
kubectl -n argocd patch cm argocd-cmd-params-cm --type=json \
  -p='[{"op":"remove","path":"/data/applicationsetcontroller.enable.progressive.syncs"}]'
kubectl -n argocd rollout restart deployment/argocd-applicationset-controller
```

## 五、常见错误

| 现象 | 原因 | 正确做法 |
|------|------|---------|
| 配了 `RollingSync` 但应用不会自动 sync | progressive syncs 开关未开启,或 controller 未重启 | patch `argocd-cmd-params-cm` 的 key 后 `rollout restart` controller |
| 生成的 Application 上 `automated` 同步被禁用 | RollingSync 特性会强制关闭自动同步 | 模板里去掉 `syncPolicy.automated`,交给 controller 触发 |
| 第二步一直不开始 | 第一步里有 Application 不是 Healthy(探针失败、镜像拉不到等) | `argocd app get` 查上一步的健康状态,修好再等 controller 重新评估 |
| 某个 Application 从不参与渐进同步 | label 不匹配任何 step 的 `matchExpressions` | 检查模板 `metadata.labels` 和 steps;不匹配的只能手动 sync |
| Git generator 生成数量和预期不一致 | glob 写错,或 `goTemplate` 没开 | 看 ApplicationSet 的 status / `kubectl -n argocd get applications`;显式设 `goTemplate: true` |
| 改 Git 后生成结果没更新 | ApplicationSet controller 还没重新评估 | 等待重新评估周期,或加 `argocd.argoproj.io/refresh: hard` 注解 |
| Matrix 生成的 Application 过多 | Matrix 是笛卡尔积 | 控制两个 generator 的元素数量;需要补充字段而非乘积时考虑 Merge |

## 六、下一步

- [03-清单来源与ApplicationSet](03-清单来源与ApplicationSet.md) —— ApplicationSet 基础与 app-of-apps 对比
- [11-ApplicationSet跨仓库删除排障](11-ApplicationSet跨仓库删除排障.md) —— 跨仓库 generator 的删除问题
- [14-通知同步窗口与生产巡检](14-通知同步窗口与生产巡检.md) —— 通知与同步窗口
- [01-环境搭建与首个应用](01-环境搭建与首个应用.md) —— List generator 的首次实验

## 参考

- [ApplicationSet](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/)
- [ApplicationSet Generators](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators/)
- [Git Generator](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators-Git/)
- [Matrix Generator](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators-Matrix/)
- [Progressive Syncs](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Progressive-Syncs/)
