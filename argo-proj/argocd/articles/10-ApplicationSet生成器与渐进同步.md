# 从 List 到 Matrix，再到 RollingSync：ApplicationSet 进阶实战

> 上一篇讲仓库布局时，我们用 List generator 生成了 dev / staging / prod 三个环境的 Application。但 ApplicationSet 的能力远不止手写列表：Git 目录、文件、集群、PR 都能当生成器，Matrix 还能把它们组合起来；再配合 RollingSync，还能做到 dev 健康后再发 prod。这一篇把生成器和渐进同步拆开讲透。

## 01 先看结论：生成器决定生成什么，strategy 决定怎么发

ApplicationSet 可以理解成两个独立的部分：

- **generators**：算出一组参数（环境、集群、目录、PR……）。
- **template**：把参数填进 Application 模板，创建 / 更新 / 删除 Application CR。

而 `spec.strategy` 决定这些生成出来的 Application 怎么被同步。默认是一次性处理；要分批上线，就用 `RollingSync`。

几个最常打交道的字段：

| 字段 | 取值 / 默认值 | 说明 |
|------|--------------|------|
| `spec.generators` | 必填 | generator 列表；Matrix / Merge 内再嵌套 generators |
| `spec.template` | 必填 | Application 模板；`metadata.name` 等字段按参数渲染 |
| `spec.goTemplate` | 建议显式 `true` | 使用 Go template 语法，如 `{{.path.basename}}` |
| `spec.strategy.type` | 默认一次性同步；渐进同步用 `RollingSync` | `RollingSync` 为 Beta 特性，需要显式开启 |
| `spec.strategy.rollingSync.steps` | 有序列表 | 每步有 `matchExpressions`，可选 `maxUpdate` |
| `spec.strategy.rollingSync.deletionOrder` | 默认 `AllAtOnce`；可选 `Reverse` | `Reverse` 按步反序删除 Application |
| `maxUpdate` | 默认 100% | 限制单步内并发更新的 Application 数量 |

## 02 生成器速查

| 生成器 | 输入 | 典型输出参数 | 适用 |
|--------|------|-------------|------|
| List | 手写 `elements` | 元素里的自定义键（如 `.env`） | 少量固定环境 |
| Git（directories） | 仓库内目录 glob | `.path.path`、`.path.basename` | 每个目录一个 Application |
| Git（files） | 匹配的 values / 配置文件 | 文件路径与解析出的参数 | 每个文件一个 Application |
| Cluster | 注册到 Argo CD 的集群与 label | 集群 name / server / labels | 每个集群一套 |
| SCMProvider | GitHub / GitLab 组织下的仓库 | 仓库列表 | 每个仓库一个应用 |
| PullRequest | PR 列表 | PR 编号 / 分支信息 | 每个 PR 一套预览环境 |
| Matrix | 多个 generator 的笛卡尔积 | 各 generator 参数组合 | cluster × env、目录 × 环境 |
| Merge | 按指定 key 合并多个 generator | 合并后的参数 | 需要补充字段而非乘积 |
| Plugin | 自定义程序输出参数 | 自定义 | 内置 generator 不够 |

本轮实测过的是 List、Git directories 和 Matrix；Cluster、SCMProvider、PullRequest、Merge、Plugin 等生成器未实测，使用前请对照官方文档确认字段。

## 03 Git directories 与 Matrix 实测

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

应用后实测生成 2 个 Application：

```text
gitgen-app1   OutOfSync   Missing
gitgen-app2   OutOfSync   Missing
```

这里两个参数要分清：

- `.path.path` 是目录相对仓库根的路径，直接给 `source.path`。
- `.path.basename` 是目录名，适合拼 Application 名和 namespace。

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

注意 **Matrix 是笛卡尔积**：元素一多，生成数量会迅速膨胀。如果只是需要给同一个元素补充字段，而不是做乘法，应该考虑 Merge generator。

## 04 RollingSync 的几个前提

RollingSync 的思路很直接：按 step 分批同步，前一步全部 Healthy 后再推进下一步。但它有几个前提，不满足就不会按预期工作：

- **必须先开启开关。** Progressive Syncs 在 v3.5.6 还是 Beta，需要在 `argocd-cmd-params-cm` 设置 `applicationsetcontroller.enable.progressive.syncs: "true"`，或给 controller 设环境变量 `ARGOCD_APPLICATIONSET_CONTROLLER_ENABLE_PROGRESSIVE_SYNCS=true`，然后重启 `argocd-applicationset-controller`。
- **按 Application 的 label 分步。** `matchExpressions` 读的是生成出来的 Application label；同一 step 内多个表达式是 AND，`In` / `NotIn` 列表内是 OR；不匹配任何 step 的 Application 不会被渐进同步，只能手动 sync。
- **上一步必须全部 Healthy。** RollingSync 只等待 Application 的健康状态，不等 Rollout 控制器；前一步任何一个 Application 不 Healthy，后续步骤都不会被触发。
- **不要给模板配 `automated` 同步。** RollingSync 会强制生成的应用关闭自动同步并打警告；同步由 ApplicationSet controller 写 Application 的 `operation` 字段触发。
- **Git generator 是周期评估。** 改 Git 后 controller 按自身周期重新评估；本轮实验通过给 ApplicationSet 加 `argocd.argoproj.io/refresh: hard` 注解触发重新生成。

## 05 RollingSync 实验：dev 不健康，prod 不推进

先开启开关并重启 controller：

```bash
kubectl -n argocd patch cm argocd-cmd-params-cm --type=merge \
  -p '{"data":{"applicationsetcontroller.enable.progressive.syncs":"true"}}'
kubectl -n argocd rollout restart deployment/argocd-applicationset-controller
kubectl -n argocd rollout status deployment/argocd-applicationset-controller --timeout=120s
```

然后定义带 strategy 的 ApplicationSet：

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

至于 `maxUpdate`、`deletionOrder: Reverse` 这些进阶字段，官方文档有说明，我这次没有单独验证。

## 06 常见错误

| 现象 | 原因 | 正确做法 |
|------|------|---------|
| 配了 `RollingSync` 但应用不会自动 sync | progressive syncs 开关未开启，或 controller 未重启 | patch `argocd-cmd-params-cm` 的 key 后 `rollout restart` controller |
| 生成的 Application 上 `automated` 同步被禁用 | RollingSync 特性会强制关闭自动同步 | 模板里去掉 `syncPolicy.automated`，交给 controller 触发 |
| 第二步一直不开始 | 第一步里有 Application 不是 Healthy（探针失败、镜像拉不到等） | `argocd app get` 查上一步健康状态，修好再等 controller 重新评估 |
| 某个 Application 从不参与渐进同步 | label 不匹配任何 step 的 `matchExpressions` | 检查模板 `metadata.labels` 和 steps；不匹配的只能手动 sync |
| Git generator 生成数量和预期不一致 | glob 写错，或 `goTemplate` 没开 | 看 ApplicationSet 的 status / `kubectl -n argocd get applications`；显式设 `goTemplate: true` |
| 改 Git 后生成结果没更新 | ApplicationSet controller 还没重新评估 | 等待重新评估周期，或加 `argocd.argoproj.io/refresh: hard` 注解 |
| Matrix 生成的 Application 过多 | Matrix 是笛卡尔积 | 控制两个 generator 的元素数量；需要补充字段时考虑 Merge |

## 07 收个尾

ApplicationSet 进阶的要点可以收成四句话：

- **生成器决定“有几个 Application”**：List、Git、Cluster、PR、Matrix、Merge、Plugin 各有适用场景；
- **`goTemplate: true`** 让参数写法更直观，`.path.path` 与 `.path.basename` 不要混；
- **Matrix 是笛卡尔积**，元素数量要先算清楚；
- **RollingSync 要显式开启**，按 label 分步、等待 Healthy，且模板不要写 `automated`。

下一篇，我们看一个更真实、也更隐蔽的排障案例：ApplicationSet 用 matrix 跨多个仓库时，为什么删掉 cluster 仓的 `values.yaml` 之后，Application 就是不消失？

---

> 我是 {{作者名}},{{一句话简介}}。如果你觉得今天这篇有收获,欢迎**点赞、在看、转发**三连,我们下篇见。
