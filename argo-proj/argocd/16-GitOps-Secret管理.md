# 16-GitOps Secret 管理:应用 Secret 怎么放进 GitOps 流程

> 应用启动需要数据库密码、API Token 或 TLS 证书,但这些内容不能明文放进 Git。
> 这一篇把常见方案放在一起比较:Git 里放什么、真正的 Secret 由谁生成、Argo CD
> 需要注意什么,以及怎样选择适合自己团队的方案。
>
> **类型**:Reference(参考)
> **状态**:未实测(2027-01-02;方案与配置示例基于官方文档和公开实践整理,本机尚未部署 ESO / Sealed Secrets / SOPS 实验)
> **版本基线**:Argo CD v3.5.6,Kubernetes v1.36.1;ESO / Sealed Secrets / SOPS 版本以实际安装为准
> **适用**:在 Argo CD GitOps 流程中部署需要 Secret 的应用,选择 Secret 管理方案
> **不覆盖**:Argo CD 自身的 `argocd-secret` / Repository Secret / Cluster Secret(见 [00-概念与架构](00-概念与架构.md) 与 [04-多集群与多租户](04-多集群与多租户.md))、TLS 原理(见 [TLS 笔记](../../TLS/README.md))

## 一、结论与速查

先记住四条:

- **Argo CD 不负责保存或加密业务 Secret。** 它只负责同步 Kubernetes 资源;`Secret` 的
  `data` 只是 Base64,不是加密。
- **Git 里不能放明文 Secret。** Git 里应放“如何获取 Secret”的声明(`ExternalSecret`、
  `SecretProviderClass`)或加密后的密文(`SealedSecret`、SOPS 加密文件)。
- **真正的 Secret 由集群内控制器或外部系统生成/注入。** Argo CD 部署工作负载和引用关系,
  Secret 的实际值不进入 Git。
- **启动依赖问题要单独设计。** Secret 不存在时 Pod 可能停在 `CreateContainerConfigError`
  或挂卷失败;用 sync-wave、健康检查或控制器重试保证顺序。

| 方案 | Git 里放什么 | 真正的 Secret 在哪里 | 适用与注意 |
|------|-------------|---------------------|-----------|
| External Secrets Operator(ESO) | `ExternalSecret` CR | Vault / 云 Secret Manager 同步到 K8s Secret | 适合集中式 Secret 管理、轮换、多集群;需要 ESO 的访问身份 |
| Secrets Store CSI / Vault Agent | `SecretProviderClass` 或 Pod annotation | 运行时挂载/注入到 Pod | 适合 Vault / 云 Secret Manager;依赖 CSI 驱动或 sidecar |
| Sealed Secrets | `SealedSecret` CR(密文) | 集群 controller 解密成 Secret | K8s-only、小团队、静态 Secret;密钥与集群绑定 |
| SOPS(+ ksops / helm-secrets) | SOPS 加密后的 YAML | repo-server CMP 插件或 CI 解密 | 希望密文和配置都在 Git;Argo CD 不原生解密 |
| 外部预创建 Secret | Deployment 等,只引用 Secret 名 | CI / Vault / Terraform 提前创建 | 临时过渡、bootstrap、遗留系统;不属于完全 GitOps |

推荐顺序:

1. 有 Vault 或云 Secret Manager、需要轮换和多集群:优先 **ESO**;需要运行时注入可选
   **Secrets Store CSI / Vault Agent**。
2. 小团队、K8s-only、只有少量静态 Secret:**Sealed Secrets** 或 **SOPS**。
3. 仅用于初始化/应急:先由外部系统创建 Secret,Argo CD 只部署引用它的工作负载。

## 二、先分清两类 Secret

这个问题里最容易混淆的是两类不同的对象:

| 类型 | 例子 | 谁管理 | 和 GitOps 的关系 |
|------|------|--------|-----------------|
| Argo CD 自身 Secret | `argocd-secret`、Repository Secret、Cluster Secret | Argo CD 安装者和平台管理员 | 用来让 Argo CD 拉仓库、连集群、做认证 |
| 业务应用 Secret | 应用数据库密码、外部 API Token、License | 应用和平台/安全团队 | Git 里只保存引用或加密内容,实际值不进入 Git |

本篇讨论的是**业务应用 Secret**。不要因为 Argo CD 可以创建 Repository Secret,
就把应用的数据库密码也塞进 Argo CD 的配置 Secret 里;两者的权限边界和审计对象不同。

## 三、External Secrets Operator(ESO)

### 3.1 工作原理

ESO 在集群里运行控制器,持续读取 Git 中的 `ExternalSecret` 声明,从外部 Secret
Manager(Vault、AWS Secrets Manager、GCP Secret Manager、Azure Key Vault 等)拉取值,
然后创建或更新 Kubernetes `Secret`。

```text
Git: ExternalSecret CR
        │
        ▼
ESO controller ──读取──▶ 外部 Secret Manager(Vault / 云 Secret Manager)
        │
        ▼
Kubernetes Secret(由控制器生成) ◀── 被 Deployment / Pod 引用
```

Git 里只有“从哪里取哪个 key、放到哪个 Kubernetes Secret 的哪个字段”,没有密码本身。

### 3.2 最小示例

以下示例中的 `apiVersion`、字段名和 SecretStore 配置需要按实际安装的 ESO 版本确认:

```yaml
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: myapp-secret
  namespace: myapp
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: vault-backend
    kind: ClusterSecretStore
  target:
    name: myapp-secret
    creationPolicy: Owner
  data:
    - secretKey: DB_PASSWORD
      remoteRef:
        key: prod/myapp/db
        property: password
```

应用 Deployment 只引用生成的 Secret 名称:

```yaml
env:
  - name: DB_PASSWORD
    valueFrom:
      secretKeyRef:
        name: myapp-secret
        key: DB_PASSWORD
```

要点:

- `target.name` 是生成的 Kubernetes Secret 名称,`secretKey` 是 Secret 里的 key。
- `refreshInterval` 控制轮换同步周期;实际值变化后,挂载卷可能更新,环境变量通常需要重启 Pod。
- `creationPolicy: Owner` 让 Secret 跟随 `ExternalSecret` 生命周期;不要同时在 Git 里提交一个
  同名 `Secret`,否则 Argo CD 和 ESO 会争抢同一个对象。
- 外部 Secret Manager 的访问身份用 Workload Identity、IRSA、Vault Auth 等机制提供;
  bootstrap 的凭据或角色本身不要放进应用 Git。

### 3.3 约束与注意

- ESO 需要 `ExternalSecret`、`SecretStore` 等 CRD 和对应控制器,不属于 Argo CD 原生功能。
- `ExternalSecret` 的 Ready 状态不是 Argo CD 默认能理解的任意 CR 健康状态;若应用在
  Secret 未生成前启动失败,可配合 `sync-wave: "-1"`、自定义 health check 或 Pod 重试。
- 多集群需要每个集群各自部署 ESO 和配置访问身份;外部 Secret Manager 中的路径/权限
  应按集群和环境隔离。
- 审计和轮换主要在外部 Secret Manager 里完成;Argo CD 的 diff 只展示 `ExternalSecret` 声明。

## 四、Sealed Secrets

### 4.1 工作原理

Sealed Secrets 由控制器和 `kubeseal` CLI 组成:

1. 用 controller 的公钥把 Kubernetes Secret 加密成 `SealedSecret` CR;
2. 把 `SealedSecret` 提交到 Git;
3. 集群里的 controller 用私钥解密并创建普通 `Secret`。

Git 里保存的是密文,不是 Base64 明文。代价是密文与集群 controller 的私钥绑定:
换集群或重新生成 controller key 后,旧的 `SealedSecret` 需要重新加密。

### 4.2 最小示例

```bash
kubectl create secret generic myapp-secret \
  --namespace myapp \
  --from-literal=DB_PASSWORD='<password>' \
  --dry-run=client -o yaml > /tmp/myapp-secret.yaml

kubeseal --format yaml < /tmp/myapp-secret.yaml > myapp-sealed-secret.yaml
```

生成的 `SealedSecret` 类似:

```yaml
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: myapp-secret
  namespace: myapp
spec:
  encryptedData:
    DB_PASSWORD: <加密后的密文>
```

`kubeseal` 的命令和 `scope` 选择会影响密文可解密的 namespace/name;生产要固定 scope
策略,避免把窄 scope 的密文复制到其他 namespace 后无法解密。

### 4.3 约束与注意

- **备份 controller 私钥。** 私钥丢失后,已有的 `SealedSecret` 无法解密;备份本身要按最高
  敏感级别保存,不要放进同一个 Git 仓库。
- **轮换需要重新加密并提交新密文。** 它适合静态 Secret,不是集中式 Secret Manager 的替代品。
- **集群隔离。** 不同集群的 controller key 不同;多集群场景要为每个集群生成各自的密文。
- 明文 Secret 只在本地临时文件或管道里出现,不要提交到 Git 或留在构建日志中。

## 五、SOPS(+ ksops / helm-secrets)

### 5.1 工作原理

SOPS 用 age、KMS、Vault Transit 等密钥对 YAML/JSON 的指定字段加密,加密后的文件可以
提交到 Git。它只解决“密文存入 Git”,**Argo CD 不会原生解密 SOPS 文件**。

常见接法有两种:

- **CMP 插件:** 在 repo-server 安装 ksops 或 helm-secrets 等插件,在渲染阶段解密;需要让
  repo-server 能访问密钥(例如 KMS、Vault 或挂载的 age key)。
- **CI 预解密:** CI 在部署前解密并创建 Secret,Argo CD 只部署引用 Secret 的工作负载;
  这会把 Secret 交付从 GitOps 中分出一部分,但密钥不需要进入集群。

### 5.2 加密示例

```bash
sops --encrypt --age '<age-public-key>' secret.yaml > secret.enc.yaml
```

加密后的文件可以提交到 Git,但解密密钥(age 私钥、KMS 权限、Vault token)必须通过
Secret/Workload Identity 提供,不能提交到 Git。

### 5.3 约束与注意

- Argo CD 里要使用 ksops/helm-secrets 时,通常需要自定义 repo-server 或 CMP sidecar,
  并验证插件镜像和密钥访问方式。
- 解密后的内容会出现在集群对象的 `Secret` 中;谁能读集群 Secret 仍然是权限边界。
- SOPS 适合“所有配置和密文都在 Git”的团队;如果团队已经有 Vault/云 Secret Manager,
  ESO 往往更便于集中轮换和审计。

## 六、外部预创建 Secret / 运行时注入

### 6.1 外部预创建 Secret

最简单的方式是让 Secret 完全不进入 Git:

1. CI、Vault、Terraform 或运维脚本提前在目标 namespace 创建 Secret;
2. Git 里只有 Deployment/Service 等资源,通过 `secretKeyRef` 或 `secretName` 引用;
3. Argo CD 管理这些工作负载,不管理 Secret。

适合 bootstrap、临时迁移和外部平台已经负责 Secret 生命周期的场景。缺点是 Secret
不在 Git 中可审计,且每个集群/namespace 都要保证 Secret 已提前存在;轮换后要确保
Pod 重启或触发滚动更新。

### 6.2 运行时注入:CSI / Vault Agent

如果使用 Vault,可以让 Pod 在启动时获取 Secret,而不是先落一个 Kubernetes Secret:

- **Secrets Store CSI Driver:** Git 里放 `SecretProviderClass` 和 Deployment;CSI 驱动
  把 Secret 挂载为卷。
- **Vault Agent Injector:** Git 里放带 Vault annotation 的 Deployment;注入的 init/sidecar
  负责获取 Secret。

这类方案减少了集群里持久化的 Secret 数量,但依赖 CSI 驱动或 sidecar,并且需要配置
Vault 认证、网络访问和 Kubernetes ServiceAccount 权限。

## 七、Argo CD 同步与生产注意事项

### 7.1 启动顺序与健康检查

- **不要让 Deployment 比 Secret 更早启动。** 对 ESO、Sealed Secrets 生成的资源,可以用
  `argocd.argoproj.io/sync-wave: "-1"` 把 `ExternalSecret` / `SealedSecret` 声明放在
  Deployment 前面(同步波次原语见 [02-同步机制](02-同步机制.md))。
- **Argo CD 不会自动等待任意 CRD 的 Ready。** 如果业务不能接受启动失败重试,给
  `ExternalSecret` 等 CR 配自定义 health check,或者把 Secret 初始化拆成独立的
  bootstrap Application。
- **只在一个地方管理同一个 Secret。** 同一 namespace 下不要让 Git 的 `Secret`、
  ESO 的 `ExternalSecret` 和 Sealed Secrets controller 同时管理同名 Secret。
- **不要把 `helm lookup` 或渲染时查询集群当成 Secret 交付方案。** Argo CD 的 Helm
  渲染主要在 repo-server 完成,不应依赖它读取集群里的 Secret;这类方案也不利于审计。

### 7.2 权限、备份与轮换

- AppProject 的 `sourceRepos`、`destinations`、资源白名单要限制谁能部署 Secret 相关 CR。
- 读取 Kubernetes Secret 的 RBAC 权限要收紧;`argocd admin export` 的结果包含 Secret,
  备份文件按敏感数据保管(见 [05-生产化](05-生产化.md))。
- Secret 轮换后,环境变量型引用通常需要触发 Deployment 滚动更新;卷挂载的更新行为取决于
  挂载方式和 Secret 类型,需要验证。
- 外部预创建 Secret 没有 Git 审计记录,应额外记录创建者、更新时间、轮换流程和告警。

### 7.3 常见坑

| 现象 | 原因 | 处理 |
|------|------|------|
| Git 里出现明文 Secret 或 Base64 密码 | 把 `Secret` 的 `data` 当成了安全存储 | 改用 ESO、Sealed Secrets、SOPS 或外部创建;Base64 不是加密 |
| ESO 创建了 Secret,Argo CD 却把同名 Secret 当成漂移资源 | Git 里也提交了同名 `Secret` | Git 只保留 `ExternalSecret`;不要跟踪生成的 Secret |
| Pod 启动时 `CreateContainerConfigError` | Secret 还没创建,Deployment 已先启动 | 调整 sync-wave、健康检查或控制器重试;也可以让 Pod 延迟启动 |
| `SealedSecret` 在其他集群无法解密 | 密文绑定 controller key 或 scope | 每个集群用自己的 key 生成密文,固定 scope 策略并备份私钥 |
| SOPS 加密文件提交后 Argo CD 输出乱码/解析失败 | Argo CD 不原生解密 SOPS,缺少 CMP 插件 | 配置 ksops / helm-secrets 或改在 CI 预解密 |
| 轮换 Secret 后应用仍使用旧密码 | 环境变量只在容器启动时读取 | 触发 Deployment 重启/滚动更新;评估是否改为卷挂载 |
| Vault/云 Secret Manager 的凭据被提交到 Git | 把 ESO controller 或 bootstrap 凭据当成应用配置 | 使用 Workload Identity、IRSA、Vault Auth;bootstrap 凭据放集群外安全位置 |

## 八、验证清单与下一步

在真实集群落地前,按下面清单验证(当前笔记尚未执行这些实验,标为待实测):

- [ ] 应用 Git 中没有明文 Secret;`git grep` 和 CI 密钥扫描均通过。
- [ ] 目标 namespace 的 Secret 由唯一控制器/外部系统管理,Argo CD 不同时跟踪同名 Secret。
- [ ] 删除并重新同步应用后,控制器能在 Deployment 启动前/失败重试后恢复 Secret。
- [ ] Secret 轮换后,应用能获取新值,且旧值按预期失效。
- [ ] 控制器/bootstrap 密钥已备份并验证恢复流程;备份访问权限最小化。
- [ ] 审计日志能回答“谁在什么时候更新了 Secret 的值/声明”。

下一步可以按团队现状选一套做最小实验:

- 有 Vault 或云 Secret Manager:部署 ESO,先验证 `ExternalSecret → Secret → Deployment`。
- 小团队、只关心 K8s:部署 Sealed Secrets controller,验证 `kubeseal → SealedSecret → Secret`。
- 已经使用 Git + CI 加密流程:验证 SOPS + ksops/helm-secrets 的 CMP 解密链路。

## 九、参考

- [Argo CD Secret Management](https://argo-cd.readthedocs.io/en/stable/operator-manual/secret-management/)
- [External Secrets Operator 文档](https://external-secrets.io/latest/)
- [Sealed Secrets 文档](https://github.com/bitnami-labs/sealed-secrets)
- [SOPS 文档](https://github.com/getsops/sops)
- [Secrets Store CSI Driver](https://secrets-store-csi-driver.sigs.k8s.io/)
- [Vault Agent Injector](https://developer.hashicorp.com/vault/docs/platform/k8s/injector)
- [05-生产化](05-生产化.md) / [02-同步机制](02-同步机制.md)
