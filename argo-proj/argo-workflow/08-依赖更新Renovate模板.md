# 依赖更新模板:用 Argo Workflows 定时跑 Renovate

> **类型**:How-to(操作指南)
> **状态**:部分实测(2026-11-29)
> **版本基线**:Argo Workflows v4.1.7 / Renovate 45.4.0
> **适用**:在 Argo Workflows 上定时或手动运行 Renovate,做类似 Dependabot 的依赖更新 PR
> **不覆盖**:Renovate 的完整规则语法、GitHub App 鉴权、私有 registry 的认证配置

## 一、目标与适用场景

- **目标**:让 Argo Workflows 定时运行 Renovate,Renovate 负责发现依赖、修改文件、开 PR;Argo 负责调度、执行、重试和日志。
- **适用**:GitHub / GitLab / Gitea 仓库;需要批量管理多个仓库的依赖更新;GitHub Actions / Dependabot 不可用。
- **不适用**:希望 Argo Workflows 自己解析依赖图。它不是依赖机器人,真正的依赖分析和 PR 由 Renovate 完成。

一句话:**Renovate 做 bot 的工作,Argo Workflows 做“定时器 + 运行器 + 观测面”。**

## 二、前置条件

- 已安装 Argo Workflows v4.1.7,`argo` 命名空间可用。
- 一个 GitHub token 或 bot 账号 token,能读写目标仓库的代码、Issue、PR。
- 目标仓库列表,或确认可以用 token 自动发现。
- 集群能拉取 `ghcr.io/renovatebot/renovate:45.4.0`;如果节点拉不到,先预加载:

```bash
export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"
docker pull ghcr.io/renovatebot/renovate:45.4.0
docker save ghcr.io/renovatebot/renovate:45.4.0 \
  | docker exec -i argocd-control-plane ctr -n k8s.io images import -
```

> **注意**:Renovate 需要访问 GitHub API 和 Git 仓库。本机 kind 节点上 GitHub HTTPS git clone 不稳定;
> 上线前先用 `dry-run=lookup` 验证目标集群的网络和 clone 能力。

## 三、安装

### 3.1 创建 Renovate 配置

```bash
kubectl apply -f argo-proj/argo-workflow/labs/08-renovate/renovate-configmap.yaml
```

`renovate-config` ConfigMap 里的 `config.js`:

```js
module.exports = {
  onboarding: false,
  requireConfig: 'optional',
  dependencyDashboard: true,
  rangeStrategy: 'bump',
  prConcurrentLimit: 5,
  prHourlyLimit: 2,
  // 先不要自动合并;CI 稳定后再按 packageRules 打开
  packageRules: [],
};
```

`onboarding: false` 表示不给每个仓库先开 onboarding PR;`requireConfig: 'optional'` 允许仓库没有自己的 Renovate 配置。
如果要自动合并 patch 版本,后续可以加:

```js
packageRules: [
  { matchUpdateTypes: ['patch', 'digest'], automerge: true },
],
```

### 3.2 创建 token Secret

```bash
kubectl -n argo create secret generic renovate-token \
  --from-literal=token='<platform-token>'
```

不要把 token 写进 YAML 或 Git。模板通过 `secretKeyRef` 注入 `RENOVATE_TOKEN`。

### 3.3 安装 WorkflowTemplate

```bash
kubectl apply -f argo-proj/argo-workflow/labs/08-renovate/renovate-workflowtemplate.yaml
kubectl get clusterworkflowtemplate renovate-v1
```

模板参数:

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `repositories` | 空 | 逗号分隔的 `org/repo`;`autodiscover=false` 时必须填 |
| `autodiscover` | `false` | `true` 时让 Renovate 扫描 token 可见的仓库 |
| `dry-run` | `false` | `false` / `lookup` / `full`;第一次建议 `lookup` |
| `log-level` | `info` | `debug` 可看详细请求 |
| `endpoint` | `https://api.github.com/` | GitHub Enterprise / Gitea / GitLab 的 API 地址 |
| `platform` | `github` | `github` / `gitea` / `gitlab` |

模板固定使用 `renovate-config` ConfigMap 和 `renovate-token` Secret;它们必须在 Workflow 所在的 namespace。

### 3.4 创建 CronWorkflow

```bash
kubectl apply -f argo-proj/argo-workflow/labs/08-renovate/renovate-cronworkflow.yaml
```

示例每天 02:17(Asia/Shanghai)运行,且 `concurrencyPolicy: Forbid` 防止重叠:

```yaml
spec:
  schedules:
    - "17 2 * * *"
  timezone: "Asia/Shanghai"
  concurrencyPolicy: Forbid
  workflowSpec:
    entrypoint: renovate
    templates:
      - name: renovate
        steps:
          - - name: renovate
              templateRef:
                name: renovate-v1
                template: renovate
                clusterScope: true
              arguments:
                parameters:
                  - name: repositories
                    value: "org/repo1,org/repo2"
```

> **v4 注意**:CronWorkflow 的字段是 `spec.schedules`(列表),不是旧版的 `spec.schedule`。
> 写错会报 `strict decoding error: unknown field "spec.schedule"`。

## 四、先 dry-run 一次

把 `labs/08-renovate/renovate-once.yaml` 里的 `org/repo1` 换成你的仓库,保持 `dry-run: lookup`:

```bash
argo submit -n argo argo-proj/argo-workflow/labs/08-renovate/renovate-once.yaml
argo wait -n argo @latest
argo logs -n argo @latest
```

`lookup` 只查询可更新的依赖,不会改文件、不会开 PR。确认日志里没有认证错误、clone 错误,再改成 `dry-run: false`。

> **实测说明**:本机用 `docker run` + dummy token 验证了 Renovate 45.4.0 的镜像启动和 `config.js` 解析;
> 另外用集群内的临时 Gitea 做了端到端验证:`platform=gitea`、`dry-run=lookup` 成功识别 npm 依赖,
> 再 `dry-run=false` 创建了分支 `renovate/lodash-4.x` 和 PR #1
> `Update dependency lodash to v4.18.1`,PR 分支里的 `package.json` 已从 `4.17.20` 更新到 `4.18.1`。
> GitHub 真实 token 开 PR 仍未实测。

也可以手动触发 CronWorkflow(需要先创建它):

```bash
argo submit -n argo --from cronwf/renovate
```

## 五、定时运行与观测

```bash
kubectl -n argo get cronworkflow renovate
argo list -n argo
argo logs -n argo @latest
```

- `concurrencyPolicy: Forbid` 保证同一时间只有一次 Renovate;
- `successfulJobsHistoryLimit` / `failedJobsHistoryLimit` 控制历史保留;
- Renovate 的日志里会显示每个仓库的 `Repository started`、发现的更新、创建的 PR;
- 失败时先看 `argo logs`,再看 `kubectl -n argo describe pod <pod>` 的 Events。

## 六、Token 权限与安全

**GitHub classic PAT**:

- `repo`(私有仓库读写);
- 如果 Renovate 要更新 GitHub Actions workflow 文件,还需要 `workflow`。

**Fine-grained token**:

- Contents: Read and write;
- Pull requests: Read and write;
- Issues: Read and write;
- Metadata: Read;
- Workflows: Read and write(仅当更新 `.github/workflows`)。

**Gitea**:

Renovate 访问 Gitea API 需要这些 scope(本机实测缺一个就会 403):

```text
read:organization, read:issue, write:issue, write:repository, write:user, read:user
```

**建议**:

- 用专用 bot 账号的 token,不要用个人 token;
- 先 `autodiscover=false` + 明确仓库列表,确认行为后再考虑自动发现;
- 先 `dry-run=lookup`,再 `dry-run=false`;
- 一开始不要开 automerge,先让 PR 跑过 CI;
- 分支保护规则要允许 bot 推送分支/开 PR,但不允许直接推 main;
- token 只放在 Secret 里,不写进 ConfigMap/Workflow YAML。

## 七、验证

- [ ] `kubectl -n argo get clusterworkflowtemplate renovate-v1` 存在。
- [ ] `kubectl -n argo get secret renovate-token` 存在,且 key 是 `token`。
- [ ] `kubectl -n argo get cm renovate-config` 存在,且 `config.js` 能被 Renovate 解析。
- [ ] `dry-run=lookup` 的 Workflow 成功,日志里没有 401/403。
- [ ] 改成 `dry-run=false` 后,目标仓库出现 Renovate 的 PR。
- [ ] CronWorkflow 的 `LAST SCHEDULE` 和 `ACTIVE` 符合预期。

## 八、回滚与清理

```bash
kubectl -n argo delete cronworkflow renovate --ignore-not-found
kubectl delete clusterworkflowtemplate renovate-v1 --ignore-not-found
kubectl -n argo delete cm renovate-config --ignore-not-found
kubectl -n argo delete secret renovate-token --ignore-not-found
argo list -n argo
argo delete -n argo <workflow-name>
```

> **注意**:删除 CronWorkflow 不会删除已经创建的 PR;需要到 GitHub 手动关闭或让 Renovate 的 dependency dashboard 处理。

## 九、排错

| 现象 | 原因 | 解决 |
|------|------|------|
| `CreateContainerConfigError` | `renovate-token` Secret 不存在或 key 不是 `token` | 检查 Secret 名称和 key |
| `401 Unauthorized` | token 无效/过期/权限不足 | 重新生成 token;检查 repo 权限 |
| `403 Forbidden` | 组织 SSO 未授权、rate limit、分支保护 | 授权 token;看响应头;检查分支保护 |
| Gitea 报 `token does not have ... scope(s)` | token scope 不足 | 补 `read:organization` / `read:issue` / `write:issue` 等 |
| `config.js` 解析失败 | `RENOVATE_CONFIG_FILE` 指向的文件不存在或语法错误 | 检查 ConfigMap mount 和 JS 语法 |
| `No repositories found` | `repositories` 为空且 `autodiscover=false` | 填 `repositories` 或开 `autodiscover` |
| `unknown field "spec.schedule"` | v4 用 `schedules` | 改成 `schedules: ["..."]` |
| Renovate 卡在 clone | 节点到 GitHub 的 HTTPS/git 不通 | 先用 `lookup` 验证;修网络或换可访问的 Git 端点 |
| 没有开 PR | `dry-run` 还是 `lookup`;或 PR 限额/分支保护 | 改 `dry-run=false`;检查 `prConcurrentLimit`/`prHourlyLimit` |
| 同一时间跑了多次 | 没设 `concurrencyPolicy` | 设为 `Forbid` |
| 自动合并了不该合并的 | `packageRules` 的 automerge 太宽 | 收紧规则;先关 automerge |

## 十、参考

- [Renovate 文档](https://docs.renovatebot.com/)(v45.4.0)
- [Renovate 自托管配置](https://docs.renovatebot.com/self-hosted-configuration/)
- [Renovate GitHub 权限](https://docs.renovatebot.com/modules/platform/github/)
- [Argo Workflows CronWorkflow](https://argo-workflows.readthedocs.io/en/stable/cron-workflows/)(v4.1.7)
- [06-CI与ArgoCD集成设计](06-CI与ArgoCD集成设计.md) —— 依赖更新在整体 CI 方案中的位置
