# 能部署什么、怎么扩展？Argo CD 源类型全解与 CMP 实测

> Helm 和 Kustomize 只是最常见的一小部分。Argo CD 还能部署纯目录、OCI 制品，甚至通过 CMP 插件接入自己写的渲染器；而 Terraform、Pulumi、Ansible 到底算不算“源类型”？这一篇把所有能作为 Application 源的东西一次列全，并亲手跑通一个 CMP 插件。

## 01 先看结论：Argo CD 只认 Kubernetes 清单

在讨论“支持什么源类型”之前，先记住五条速查：

- **Argo CD 只会 apply Kubernetes 清单。** 任何源类型最终都必须产出 K8s YAML/JSON。
- **原生类型只有 4 个**：Helm、Kustomize、Directory、Plugin；外加一个 OCI 制品源，它解包后仍按前四种之一渲染。
- **扩展框架只有一个**：CMP（Config Management Plugin），以 repo-server sidecar 形式安装，不需要改 Argo CD 代码。
- **Terraform / OpenTofu / Pulumi / Ansible 不是源类型。** 它们不产出 K8s 清单，只能通过 CRD 控制器间接纳入，或者留在独立流水线里。
- **ApplicationSet 不是源类型**，它生成 Application；Source Hydrator 也不是源类型，它是“先渲染、再提交、后同步”的工作流。

按接入方式可以分成四层：

| 层级 | 机制 | 谁在做事 | 例子 |
|------|------|---------|------|
| L1 原生 | repo-server 内置渲染器 | Argo CD | Helm、Kustomize、Directory、Jsonnet、OCI 制品 |
| L2 扩展 | CMP sidecar（`init` / `generate`） | 插件进程 | Helmfile、Tanka、CUE、KCL、ytt、kpt、自研模板 |
| L3 间接 | 部署 CRD，控制器负责集群外资源 | 另一个 operator | Crossplane、tofu-controller、Pulumi Operator、AWX Operator |
| L0 外部 | Argo CD 完全不参与 | CI / Terraform SaaS | Atlantis、Spacelift、TFC、普通 CI |

所以判断一个工具能不能作为源，只有一个问题：**它的输出能不能被稳定地渲染成 Kubernetes 清单？**

## 02 四类原生源：各管一段

- **Directory**：目录里的 YAML / JSON / Jsonnet 直接当清单用，最简单也最容易被低估。
- **Helm**：repo-server 执行 `helm template`，支持 Helm 仓库、Git 里的 chart、OCI chart 三种取法。
- **Kustomize**：根据 `kustomization.yaml` 渲染，适合 overlay、多环境覆盖。
- **Plugin**：执行 `plugin.yaml` 里的 `init` / `generate` 命令，stdout 必须是 Kubernetes 清单——这就是 CMP。

> 注意：目录里如果同时存在 `Chart.yaml` 和 `kustomization.yaml`，容易出现类型判定冲突；只留一种，或者在 Application 里显式指定类型。

Helm 仓库源也做了本机实测：用 nginx 托管一个公开 HTTP Helm 仓库，`valuesObject` 和 `parameters` 同时出现时后者覆盖前者；chart 在 Helm 仓库、values 在 Git 仓库的多源组合也能正常渲染，`status.sync.revisions` 的第一位是 chart 版本 `0.1.0`，第二位是 Git commit。

## 03 OCI 制品：把任何清单打成镜像

OCI 制品源从 Argo CD 2.13 起支持，3.5 仍在。它不是一个独立的渲染类型：**解包后按普通目录规则探测**（Kustomize / `Chart.yaml` / 纯清单 / CMP）。

```yaml
spec:
  source:
    repoURL: oci://registry-1.docker.io/some-user/my-manifests
    targetRevision: 1.16.1        # tag 或 digest
    path: .                       # 制品内相对路径，根用 "."
```

它的约束：

- registry 必须 OCI 兼容。
- 制品必须是**单层**，默认接受的 media type 包括 `application/vnd.oci.image.layer.v1.tar+gzip` 和 Helm chart 的 `application/vnd.cncf.helm.chart.content.v1.tar+gzip`；其他类型需要在 repo-server 配 `ARGOCD_REPO_SERVER_OCI_LAYER_MEDIA_TYPES`。
- 打包工具推荐 ORAS：`oras push registry.example.com/guestbook:v1 .`
- 私有仓库用 `argocd repo add oci://... --type oci --username u --password p` 添加凭据。

这部分后来在本机跑通了：用 ORAS 1.5.0 把 `labs/guestbook` 打成单层 tar.gz 制品推到本地 `registry:2`，Application 用 `oci://oci-registry.oci-lab.svc:5000/guestbook`、`targetRevision: v1`、`path: .`，同步后创建了 ConfigMap、Service 和 Deployment，状态为 `Synced + Healthy`，`status.sync.revision` 是 OCI manifest 的 digest。

有一个和 HTTPS 有关的坑值得单独记一下：Argo CD 默认用 HTTPS 访问 OCI registry，本地 HTTP registry 会直接报 `http: server gave HTTP response to HTTPS client`。需要声明一个类型为 `oci` 的 Repository Secret，并打开 `insecureOCIForceHttp`：

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: oci-lab-repo
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  url: oci://oci-registry.oci-lab.svc:5000/guestbook
  type: oci
  insecureOCIForceHttp: "true"
```

这个开关只建议用于本地实验和测试环境，生产还是用 HTTPS registry。

OCI 制品适合 CI 产出不可变制品、air-gapped 环境、多集群分发同一份清单等场景。

## 04 CMP：唯一受支持的扩展框架

CMP 是 Argo CD 官方的“自定义源类型”机制：

- 一个 sidecar 容器跑在 `argocd-repo-server` 里，入口固定为 `argocd-cmp-server`；
- 配置写在 sidecar 内的 `/home/argocd/cmp-server/config/plugin.yaml`；
- 它不是 CRD，`ConfigManagementPlugin` 只是长得像 Kubernetes 对象的配置文件；
- `plugin.yaml` 里的 `init` / `generate` 命令在源码目录执行，stdout 必须是 K8s 清单；
- 老的 `argocd-cm` 内联插件在 v2.8 已彻底移除，**sidecar 是唯一受支持方式**。

一个 `plugin.yaml` 的关键字段：

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ConfigManagementPlugin
metadata:
  name: my-plugin
spec:
  version: v1.0
  init:
    command: [sh]
    args: [-c, 'echo preparing']
  generate:
    command: [sh, -c]
    args: ['my-tool render .']
  discover:
    fileName: "app.yaml"
  parameters:
    static:
      - name: image
        string: nginx:1.27
```

`discover` 有三种方式，只取第一个匹配的：`fileName`、`find.glob`、`find.command`。省略 `discover` 的话，只能在 Application 里显式写 `plugin.name` 调用。

## 05 CMP 最小实验：simple-subst

不用一上来就写复杂插件，我做的实验只干一件事：把 `app.yaml` 里的 `__IMAGE__` 替换成环境变量里的镜像名。

`plugin.yaml`：

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ConfigManagementPlugin
metadata:
  name: simple-subst
spec:
  generate:
    command: [sh, -c, 'sed "s|__IMAGE__|${ARGOCD_ENV_IMAGE}|g" app.yaml']
  discover:
    fileName: "app.yaml"
```

仓库里的 `app.yaml`：

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: demo
spec:
  replicas: 1
  selector:
    matchLabels: { app: demo }
  template:
    metadata:
      labels: { app: demo }
    spec:
      containers:
        - name: demo
          image: __IMAGE__
```

Application 里引用插件并传入参数：

```yaml
spec:
  source:
    repoURL: https://github.com/example/plugin-demo.git
    targetRevision: main
    path: apps/demo
    plugin:
      name: simple-subst
      env:
        - name: IMAGE
          value: nginx:1.27
```

### 安装 sidecar

默认的 `argocd-repo-server` 已经由 initContainer 把 `argocd-cmp-server` 复制到了 `/var/run/argocd/`，sidecar 直接复用即可。核心 patch 结构：

```yaml
spec:
  template:
    spec:
      containers:
        - name: my-plugin
          image: alpine:3.20
          command: ["/var/run/argocd/argocd-cmp-server"]
          securityContext:
            runAsNonRoot: true
            runAsUser: 999
          volumeMounts:
            - { name: var-files, mountPath: /var/run/argocd }
            - { name: plugins, mountPath: /home/argocd/cmp-server/plugins }
            - { name: my-plugin-config, mountPath: /home/argocd/cmp-server/config/plugin.yaml, subPath: plugin.yaml }
            - { name: my-plugin-tmp, mountPath: /tmp }
      volumes:
        - name: my-plugin-config
          configMap: { name: my-plugin-config }
        - name: my-plugin-tmp
          emptyDir: {}
```

> 注意：不要和 repo-server 共用同一个 `/tmp`，独立 emptyDir 可以缓解路径穿越风险。

### 实测结果

先把 `alpine:3.20` 和 `nginx:1.27` 镜像导入 kind 节点，然后创建 ConfigMap、patch repo-server、创建 Application：

```bash
kubectl apply -f simple-subst-configmap.yaml
kubectl -n argocd patch deployment argocd-repo-server --patch-file repo-server-patch.yaml
kubectl -n argocd rollout status deploy/argocd-repo-server
kubectl apply -f application.yaml
argocd app get demo-cmp --hard-refresh
argocd app manifests demo-cmp
```

sidecar 日志确认插件注册成功：

```text
ArgoCD ConfigManagementPlugin Server is starting
argocd-cmp-server v3.5.6 serving on /home/argocd/cmp-server/plugins/simple-subst.sock
```

`argocd app manifests demo-cmp` 输出里的镜像变成了 `image: nginx:1.27`（占位符已替换）；同步后 `demo-cmp` 为 `Synced + Healthy`，`cmp-lab` 中的 Pod 以 `nginx:1.27` 运行。

把 `generate` 换成 `helmfile template` / `tk show` / `ytt -f .` / `kcl run` / `kpt fn render` / `timoni build` / `cdk8s synth`，就是对应工具的支持方式。

## 06 Terraform / Pulumi / Ansible 怎么接

先明确一个结论：**它们不是 Argo CD 的源类型**。Argo CD 不认 Terraform state，不认云 API，也不认 Ansible inventory。

如果想把基础设施也纳入 GitOps 视图，有两条路：

- **路线 A：CRD 控制器（推荐）**——在集群里装一个控制器（Crossplane、tofu-controller、Pulumi Kubernetes Operator、AWX Operator 等），Argo CD 只负责部署对应的 CR。由控制器去执行 Terraform / Pulumi / Ansible，并把状态写回 CR。
- **路线 B：独立流水线**——Terraform 继续走 Atlantis / Spacelift / TFC / 普通 CI，Argo CD 完全不参与云资源。

还有一条“预渲染”路线：在 CI 里先把模板渲染成 Kubernetes 清单，提交到 Git 再由 Argo CD 同步；Source Hydrator 则是 v3.5 beta 的“先渲染、再提交、后同步”工作流。

选型时可以用这个判断顺序：

```text
产物是 K8s 清单吗？
├─ 否 → 想纳入 GitOps 视图吗？
│        ├─ 是 → CRD 控制器（Crossplane / tofu-controller / ...）
│        └─ 否 → 独立流水线（Atlantis / Spacelift / TFC / CI）
└─ 是 → 需要模板 / 参数化吗？
         ├─ 不需要 → Directory
         ├─ 用 Helm → Helm chart / 仓库 / OCI
         ├─ 用 Kustomize → Kustomize
         └─ 都不是 → 有现成 CMP 就用，没有就自己写 CMP sidecar
```

这条路线也做了最小验证：在集群里装了 Flux `source-controller` 和 `tofu-controller`，由 Argo CD 同步 `GitRepository` 和 `Terraform` 两个 CR；tofu-controller 起 runner Pod 完成 plan/apply，用内置的 `terraform_data` 资源把 output 写入 Secret `iac-lab-outputs`。加上第 06 节那段 Lua health check 后，Argo CD 里 Terraform 资源的 HEALTH 从空白变成 `Healthy`。注意 apply 过程中 `Ready` condition 可能短暂是 `Unknown`，apply 完成后才变成 `True`。

这次没有碰真实云 provider 和远程 state，也没有验证 Crossplane、Pulumi Operator 等其他控制器；真实云场景需要额外处理 state 后端、provider 凭据和 runner 网络。

## 07 常见坑速查

| 现象 | 原因 | 正确做法 |
|------|------|---------|
| Helm 仓库源写了 `valueFiles` | 纯 Helm 仓库源没有本地文件可读 | 改用 `valuesObject` / `parameters`，或用多源 |
| 目录里同时有 `Chart.yaml` 和 `kustomization.yaml` | 类型判定冲突 | 只留一种，或显式写类型 |
| CMP 的 discover 规则太宽，抢走普通目录 | `fileName` / `glob` 范围过大 | 收紧规则，或显式写 `plugin.name` |
| 把 `kustomize.buildOptions` 写进 Application | 它不是 Application 字段 | 配到 `argocd-cm` 全局配置，重启 repo-server |
| Helm 模板里用随机函数 / `lookup` | 每次渲染结果不同 | 固定参数，不依赖集群查询 |
| 多源里带 `ref` 的源还写了 `path` | 该目录也会被渲染成资源 | 只要 values 就别写 `path` |
| OCI 源用了多层或多架构制品 | 只接受单层和允许列表里的 media type | 打成单层制品，必要时配置允许的 media type |
| CMP 日志打到 stdout | stdout 只能是清单 | 日志写 stderr |
| CMP sidecar 与 repo-server 共用 `/tmp` | 安全风险 | 独立 emptyDir |
| 在 CMP `generate` 里跑 `terraform apply` | generate 会被反复调用，且有副作用 | 用 CRD 控制器或独立流水线 |

## 08 收个尾

这一篇可以压缩成四句话：

- **Argo CD 只认 Kubernetes 清单**，所有源类型最终都要产出 K8s YAML/JSON。
- **原生四类源 + OCI 制品**覆盖了绝大多数模板化场景。
- **自定义渲染器用 CMP sidecar**，`discover` 和 `generate` 是两个核心；stdout 只放清单，日志写 stderr。
- **Terraform / Pulumi / Ansible 不是源类型**，要么用 CRD 控制器间接纳入，要么交给独立流水线。

下一篇，我们聊生产落地里最容易被低估的问题：仓库怎么组织、Application 和 values 放哪里、环境怎么晋级和回滚。

---

> 我是 {{作者名}},{{一句话简介}}。如果你觉得今天这篇有收获,欢迎**点赞、在看、转发**三连,我们下篇见。
