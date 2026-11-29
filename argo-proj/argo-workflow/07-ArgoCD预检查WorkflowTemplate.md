# Argo CD 预检查 WorkflowTemplate:用法

> **类型**:How-to(操作指南)
> **状态**:部分实测(2026-11-29)
> **版本基线**:Argo Workflows v4.1.7 / Argo CD v3.5.6 / kubeconform v0.8.0
> **适用**:在自己的 Argo CD 资源仓库里引用 `argocd-validate-v1`,做 merge 前的渲染、schema 校验和可选 live diff
> **不覆盖**:GitHub webhook/状态回报、ApplicationSet PR Generator 预览环境、CRD 自定义 schema

## 一、目标与适用场景

- **目标**:把 Argo CD 仓库的变更在 merge 前跑一遍校验:checkout → 渲染 → schema 校验 → 可选 `argocd app diff`。
- **适用**:仓库里是 Kustomize / Helm / 纯 YAML 的 Kubernetes 或 Argo CD 资源,希望在 PR 阶段发现渲染错误、字段错误和与 live 集群的差异。
- **不适用**:需要实际部署到 preview 集群(要配合 ApplicationSet PR Generator);需要对自定义 CRD 做完整 schema 校验(要提供 schema)。

模板文件:[labs/07-argocd-validation/argocd-validate-workflowtemplate.yaml](labs/07-argocd-validation/argocd-validate-workflowtemplate.yaml)。

## 二、前置条件

- 已安装 Argo Workflows,版本基线 v4.1.7。
- 已配置默认 artifact repository(quick-start 的 MinIO 即可);模板用 artifacts 在任务间传源码和渲染结果。
- 集群能拉取以下镜像,或已预加载:

| 镜像 | 用途 |
|------|------|
| `quay.io/argoproj/argocd:v3.5.6` | checkout、kustomize/helm 渲染、argocd CLI |
| `ghcr.io/yannh/kubeconform:v0.8.0` | schema 校验 |

- 如果要访问私有仓库,准备 HTTPS token 或 SSH deploy key(见第四节)。
- 如果要跑可选的 `argocd app diff`,准备 Argo CD 专用账号 token 和全局 RBAC(见 4.3)。

## 三、安装模板

模板是 `ClusterWorkflowTemplate`,安装一次,所有 namespace 都能引用:

```bash
kubectl apply -f argo-proj/argo-workflow/labs/07-argocd-validation/argocd-validate-workflowtemplate.yaml
kubectl get clusterworkflowtemplate argocd-validate-v1
```

预期输出:

```text
clusterworkflowtemplate.argoproj.io/argocd-validate-v1 created
NAME                  AGE
argocd-validate-v1    5s
```

模板的入口模板名是 `validate`;引用时 `name` 是 `argocd-validate-v1`,`template` 是 `validate`,`clusterScope: true`。

## 四、准备 Git 凭据

模板支持两种方式,按你的网络环境选择;两者都不需要时(公开仓库、HTTPS 可直连),可以跳过。

### 4.1 HTTPS token

创建一个 `git-creds` Secret,key 为 `token`:

```bash
kubectl -n argo create secret generic git-creds \
  --from-literal=token='<github-token>'
```

模板会把 `https://github.com/` 重写成带 token 的 URL。注意:

- token 需要目标仓库的只读权限;
- 目前只重写 `github.com`;GitHub Enterprise 用 SSH,或自行改模板;
- 不要把 token 写进 Workflow YAML。

### 4.2 SSH deploy key(HTTPS 被拦时推荐)

生成一把只读 deploy key:

```bash
ssh-keygen -t ed25519 -C "argo-ci" -f ./argo-ci
ssh-keyscan github.com > known_hosts

kubectl -n argo create secret generic git-ssh \
  --from-file=id_ed25519=./argo-ci \
  --from-file=known_hosts=./known_hosts
```

把 `argo-ci.pub` 加到目标仓库的 Deploy keys(只读)。Workflow 里的 `repo-url` 写 SSH 形式:

```text
git@github.com:<org>/<repo>.git
```

模板会自动:

- 优先使用 `/etc/git-ssh/id_ed25519`,没有则用 `id_rsa`;
- 把私钥复制到 `/tmp` 并 `chmod 600`(Secret 卷是只读的,ssh 不接受 0644 的私钥);
- 有 `known_hosts` 就使用;没有就对 repo host 跑 `ssh-keyscan` 生成临时 known_hosts;
- 设置 `GIT_SSH_COMMAND`,不影响 HTTPS 路径。

本机验证:镜像自带 OpenSSH 10.2,Pod 到 `github.com:22` 可连通;没有 deploy key 时预期报
`Permission denied (publickey)`。SSH clone 的端到端需要你在自己仓库加 key 后验证。

### 4.3 Argo CD token(可选,仅 diff 步骤需要)

`argocd app diff` 需要读 Application、cluster 和 repository。**project role 不能授 `clusters, get`**,
必须在全局 RBAC 里给专用账号:

```yaml
# argocd-cm
data:
  accounts.ci: apiKey, login
```

```csv
# argocd-rbac-cm
p, role:ci-validate, applications, get, default/*, allow
p, role:ci-validate, clusters, get, https://kubernetes.default.svc, allow
p, role:ci-validate, repositories, get, *, allow
g, ci, role:ci-validate
```

生成 token 并存入 Secret:

```bash
argocd account generate-token --account ci > ./ci-token
kubectl -n argo create secret generic argocd-ci-token \
  --from-file=token=./ci-token
rm -f ./ci-token
```

> **未实测**:本机只验证了 `argocd app diff --local` 命令本身(用 admin CLI),没有在 Workflow 里完成
> token 注入和全局 RBAC 配置。上面的账号/RBAC 是官方文档推荐的模式,落地前请在你的 Argo CD 上先验证。

## 五、在 Argo CD 仓库里引用

在你的 Workflow 里用 `templateRef` 引用;业务仓库只需要写参数:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  generateName: argocd-validate-
  namespace: argo
spec:
  entrypoint: validate
  templates:
    - name: validate
      steps:
        - - name: validate
            templateRef:
              name: argocd-validate-v1
              template: validate
              clusterScope: true
            arguments:
              parameters:
                - name: repo-url
                  value: https://github.com/<org>/<repo>.git
                - name: revision
                  value: main
                - name: path
                  value: clusters/prod
                - name: renderer
                  value: kustomize
                - name: argocd-app
                  value: none
                - name: argocd-server
                  value: none
```

SSH 版本只需把 `repo-url` 换成 `git@github.com:<org>/<repo>.git`,并确保 `git-ssh` Secret 存在:

```yaml
- name: repo-url
  value: git@github.com:<org>/<repo>.git
```

### 5.1 参数表

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `repo-url` | 必填 | Git URL;HTTPS 或 `git@host:org/repo.git` |
| `revision` | `HEAD` | 分支、tag 或可 fetch 的 commit SHA;fork PR 用 `refs/pull/<n>/head` |
| `path` | `.` | 仓库内路径;Kustomize 目录、Helm chart 或 YAML 目录 |
| `renderer` | `kustomize` | `kustomize` / `helm` / `raw` |
| `helm-values` | 空 | Helm values 文件,逗号分隔,相对仓库根目录 |
| `kube-version` | `1.36.0` | kubeconform 使用的 Kubernetes 版本 |
| `argocd-app` | `none` | 可选;Argo CD Application 名;`none` 表示跳过 diff |
| `argocd-server` | `none` | 可选;Argo CD server 的 `host:port`,不要带 `https://` |
| `argocd-insecure` | `true` | 是否跳过 Argo CD server 证书校验 |

### 5.2 三种渲染方式

| renderer | 命令 | 适用 |
|----------|------|------|
| `kustomize` | `kustomize build <path>` | 有 `kustomization.yaml` 的目录 |
| `helm` | `helm template argocd-validate <path> -f <values>` | Helm chart |
| `raw` | 拼接 `<path>` 下的 `*.yaml` / `*.yml` | 纯 YAML 目录,或没有 kustomization 的示例仓库 |

`helm-values` 示例:

```yaml
- name: renderer
  value: helm
- name: path
  value: charts/my-app
- name: helm-values
  value: values.yaml,values-prod.yaml
```

> **注意**:`helm` 分支在本机只做了字段和命令检查,没有跑过真实 chart;第一次使用请先在测试 Workflow 里验证。

## 六、运行与查看

```bash
argo submit -n argo argo-proj/argo-workflow/labs/07-argocd-validation/argocd-validate-example.yaml
argo wait -n argo @latest
argo get -n argo @latest
argo logs -n argo @latest
```

本机静态校验的实测结果(使用 in-cluster git daemon 作为源,`renderer: kustomize`):

```text
Status:              Succeeded
Progress:            3/3

STEP                            TEMPLATE                     PODNAME
 ✔ argocd-validate-local-xxx    validate
 └───✔ validate                 argocd-validate-v1/validate
     ├─✔ checkout(0)            checkout
     ├─✔ render                 render
     ├─○ argocd-diff            argocd-diff     when '...' evaluated false
     └─✔ schema-validate        schema-validate
```

```text
Summary: 2 resources found in 1 file - Valid: 2, Invalid: 0, Errors: 0, Skipped: 0
```

`argocd-diff` 显示为 `○`,是因为示例里 `argocd-app` / `argocd-server` 都是 `none`,被 `when` 跳过。

## 七、可选的 Argo CD diff

设置 `argocd-app`、`argocd-server`(host:port)并挂好 `argocd-ci-token` 后,diff 步骤会执行:

```text
argocd app diff <app> \
  --local /tmp/local \
  --local-repo-root / \
  --server <host:port> \
  --exit-code [--insecure]
```

模板会先把渲染结果复制到 `/tmp/local/manifests.yaml`,再传目录给 `--local`;**`--local` 不接受单个文件**。

行为说明:

- 有差异时 `--exit-code` 让命令返回非零,Workflow 失败,PR 检查可以据此阻断;
- 只想要提示、不想阻断时,把模板里的 `--exit-code` 去掉;
- Argo CD v3.5.6 会打印 "local diff without --server-side-generate is deprecated" 警告;本地 diff 仍可用,但在有 CMP/插件时可能不工作;
- 没有 `argocd-ci-token` 或权限不足会报 `PermissionDenied`;先按 4.3 配全局 RBAC;
- `argocd-server` 写 `argocd-server.argocd.svc:443`,不要写 `https://...`(会报 `unknown port`)。

## 八、验证

- [ ] `kubectl get clusterworkflowtemplate argocd-validate-v1` 存在。
- [ ] checkout 日志里能看到 `git fetch` 和 commit SHA。
- [ ] render 日志里有 `wc -l /tmp/manifests.yaml` 的非零行数。
- [ ] kubeconform 输出 `Valid` 且 `Invalid: 0`、`Errors: 0`。
- [ ] 故意写错一个字段,确认 Workflow 失败、`argo logs` 能定位到资源名和行号。
- [ ] 如果启用 diff,确认 `argocd app diff` 的退出码和差异输出符合预期。

## 九、回滚与清理

删除模板和凭据:

```bash
kubectl delete clusterworkflowtemplate argocd-validate-v1
kubectl -n argo delete secret git-creds git-ssh argocd-ci-token --ignore-not-found
```

删除某次运行:

```bash
argo delete -n argo <workflow-name>
```

> **注意**:删除模板不会删除已经完成的 Workflow;正在运行的 Workflow 如果还没解析到模板,可能受影响。

## 十、排错

| 现象 | 原因 | 解决 |
|------|------|------|
| `ImagePullBackOff` | 节点拉不到 argocd/kubeconform 镜像 | 预加载镜像;检查节点代理 |
| `artifact repository not configured` | 没有默认制品仓库 | 配置 `artifact-repositories` |
| `GnuTLS recv error` / TLS 连接被断 | HTTPS 被中间层打断 | 改用 SSH deploy key |
| `Permission denied (publickey)` | deploy key 没加到仓库,或 secret key 名不对 | 检查 `git-ssh` 的 `id_ed25519`/`id_rsa` |
| `template reference not found` | `name`/`template` 拼错,或漏 `clusterScope` | 对齐 `argocd-validate-v1` / `validate` / `true` |
| `unable to find one of 'kustomization.yaml'` | 目录不是 Kustomize | 改用 `renderer: raw` 或 `helm` |
| `helm template` values 找不到 | `helm-values` 相对仓库根目录,不是 chart 目录 | 调整路径 |
| kubeconform 跳过 CRD | `-ignore-missing-schemas` | 提供自定义 schema,或用 preview 集群做 server dry-run |
| `argocd app diff` 报 `PermissionDenied` | 账号缺 `clusters, get` 等全局权限 | 按 4.3 配 `argocd-rbac-cm` |
| `stat .../.argocd-source.yaml: not a directory` | `--local` 传了单文件 | 模板已改为传目录;不要改回文件 |
| `unknown port` | `argocd-server` 带了 `https://` | 改成 `host:port` |
| diff 返回非零 | 有差异,`--exit-code` 生效 | 预期行为;确认差异是否符合预期 |

## 十一、参考

- [Argo CD 预检查模板](labs/07-argocd-validation/argocd-validate-workflowtemplate.yaml)
- [示例 Workflow](labs/07-argocd-validation/argocd-validate-example.yaml)
- [SSH 示例](labs/07-argocd-validation/argocd-validate-example-ssh.yaml)
- [Argo CD RBAC](https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/)(v3.5.6)
- [kubeconform](https://github.com/yannh/kubeconform)
- [06-CI与ArgoCD集成设计](06-CI与ArgoCD集成设计.md) —— 四种需求的整体方案
