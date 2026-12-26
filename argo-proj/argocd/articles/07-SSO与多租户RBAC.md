# SSO 与多租户 RBAC：从 GitHub 登录到项目级隔离

> 上一篇文章我们把多集群接进来了，也提到了 AppProject 和 RBAC。但“能登录”和“能操作”之间，还有两层授权模型要打通：SSO 负责认人，RBAC 负责给权限，AppProject 负责划边界。这一篇把 Dex、GitHub 登录、全局角色、project role 和跨租户隔离串起来。

## 01 先看结论：认证、授权、边界是三件事

先把三个层次分清楚：

- **SSO（认证）**：用 GitHub / LDAP / 外部 OIDC 证明“你是谁”。
- **RBAC（授权）**：由 `argocd-rbac-cm` 的全局角色和 `AppProject.spec.roles` 的 project role 决定“你能看到什么、能操作什么”。
- **AppProject（硬边界）**：`sourceRepos`、`destinations`、资源白名单决定“这件事能不能做”，与用户权限无关。

一个容易踩的坑：`argocd-rbac-cm` 为空时，SSO 用户**能登录，但没有任何权限**。所以 SSO 配完只是第一步，RBAC 一定要跟上。

`policy.default` 必须是 `role:no-access`。如果保留成 `role:readonly`，所有已登录用户都能看到所有项目，租户隔离就直接失效了。

## 02 SSO 登录链路：Dex 是怎么工作的

Dex 是 Argo CD 内置的 OIDC 代理，不是独立的认证系统。登录链路大概是：

```text
浏览器 → argocd-dex-server → 上游 IdP（GitHub / LDAP / OIDC）
       ← 拿到 code / token / groups
argocd-server 校验身份 → 结合 argocd-rbac-cm 决定权限
```

和 Dex 相关的配置有两个关键点：

- **`url` 必须是浏览器地址。** 它决定 OAuth 回调地址，不能用集群内 Service 地址糊弄浏览器。
- **Secret 用引用方式。** `clientSecret` 写成 `$argocd-github-oauth:dex.github.clientSecret`，把真实值放在 Secret 里。注意 `$secret-name:key` 和内置 secret 的 `$dex.github.clientSecret` 是两种不同写法。

### GitHub 连接器

在 GitHub 上创建 OAuth App 时，回调地址写 `https://<你的 url>/api/dex/callback`。`dex.config` 的关键字段：

```yaml
connectors:
  - type: github
    id: github
    name: GitHub
    config:
      clientID: <GitHub OAuth App Client ID>
      clientSecret: $argocd-github-oauth:dex.github.clientSecret
      orgs:
        - name: your-github-org
          teams:
            - argo-admin
            - argo-viewer
      teamNameField: slug
```

GitHub connector 最容易配错的是 groups claim：

- 配了 `orgs` 时，返回的 group 是 **`org:team`** 格式，例如 `your-github-org:argo-admin`，**不会返回裸组织名**。
- 写了 `teams`，用户必须至少属于其中一个 team；不写 `teams`，组织内所有成员都能登录。
- `teamNameField` 默认是 team 的显示名，用 slug 的话要显式写 `slug`。
- OAuth App 只用于用户登录，和仓库连接凭据（PAT / SSH key / GitHub App）是两回事，不要混用。

## 03 本地 kind 实测与几个真实的坑

本地实验用的是 port-forward 地址：

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

- `url` 写 `https://localhost:8080`
- GitHub OAuth App 回调写 `https://localhost:8080/api/dex/callback`
- 浏览器提示自签证书，继续访问即可
- `localhost` 和 `127.0.0.1` 不要在浏览器、CLI、配置里混用

实测配置：`orgs: hchenxa-org` + `teams: argo-admin, argo-viewer`，`teamNameField: slug`。登录成功后 Dex 日志出现：

```text
login successful
preferred_username=hchenxa
groups=["hchenxa-org:argo-admin"]
```

`argocd-server` 日志也能看到 `Web login successful`，issuer 是 `https://localhost:8080/api/dex`。RBAC 里只保留 `g, hchenxa-org:argo-admin, role:admin` 和本地 admin；admin-only 的 `ListAccounts` 调用返回 `OK`，证明 team 映射生效。

### 坑一：Dex Pod 不会自动继承节点代理

`kind-proxy.conf` 只修了节点里的 containerd / kubelet，Dex Pod 里访问 github.com 会超时。解决方式是给 dex-server 单独注入代理环境变量：

```bash
PROXY=http://host.docker.internal:7890
NO_PROXY='localhost,127.0.0.1,.svc,.svc.cluster.local,10.0.0.0/8,10.244.0.0/16,10.96.0.0/16,172.16.0.0/12,192.168.0.0/16'

kubectl -n argocd set env deployment/argocd-dex-server \
  HTTP_PROXY="$PROXY" HTTPS_PROXY="$PROXY" http_proxy="$PROXY" https_proxy="$PROXY" \
  NO_PROXY="$NO_PROXY" no_proxy="$NO_PROXY"
```

### 坑二：新 GitHub 组织默认开启 OAuth App 访问限制

如果 Dex 报 `user not in org or application not authorized to read org data`，通常是新组织默认开启了 OAuth App access restrictions。去组织 Settings → Third-party Access → OAuth app policy 批准 OAuth App，再重新授权登录即可。

### 本地实验版的差异

本地实验里为了让任何 GitHub 用户都能登录，`dex.config` 没有配 `orgs`，RBAC 默认只读，只把自己的 GitHub login 映射成 admin。生产环境一定要加上 `orgs` / `teams` 限制。

LDAP 连接器也补上了实测：用 GLAUTH 在集群里起了一个最小 LDAP 服务，配置 `bindDN`、`userSearch`、`groupSearch` 后，`alice`（组 `argo-admin`）和 `bob`（组 `argo-viewer`）都能通过 Dex 登录。密码错误时 Dex 日志会报 `invalid password for user`，表单返回 401。

这里有一个容易踩的细节：GLAUTH 的用户和组都在 `ou=users` 下，组使用 `posixGroup` + `memberUid`，不是标准 OpenLDAP 的 `groupOfNames` + `member`；写 `groupSearch` 时 `userAttr` 要配 `uid`、`groupAttr` 配 `memberUid`。

## 04 两层授权模型：AppProject 与 RBAC

### AppProject：硬隔离

AppProject 限制的是“能不能”：

| 字段 | 作用 |
|------|------|
| `sourceRepos` | 只能从哪些仓库拉清单 |
| `destinations` | 只能部署到哪些集群和 namespace |
| `clusterResourceWhitelist` | 能创建哪些 cluster-scoped 资源 |
| `namespaceResourceWhitelist` | 能创建哪些 namespaced 资源 |
| `roles` | 项目内的 RBAC 角色 |
| `syncWindows` | 允许或禁止同步的时间窗 |

越界的 Application 会直接 `InvalidSpecError`，即使操作者是 admin 也一样——这层不依赖用户权限。

### RBAC：可见性与操作

两种角色写法：

| 写法 | 定义位置 | 绑定方式 |
|------|---------|---------|
| 全局 role | `argocd-rbac-cm` 的 `policy.csv` | `g, <user/group>, role:<name>` |
| project role | `AppProject.spec.roles` | `g, <user/group>, proj:<project>:<role>` |

project role 的 policy 前缀是 `proj:<project>:<role>`，例如：

```csv
p, proj:team-a:developer, applications, sync, team-a/*, allow
```

v3 注意两个行为变化：`update` / `delete` 权限不再自动继承到 Application 管理的子资源，需要显式加 `update/*` / `delete/*`；日志权限默认也归 RBAC 管，没有权限就看不了 Pod 日志。

## 05 多租户实验：三个本地账号的权限矩阵

实验里建了 `team-a` 和 `team-b` 两个项目，以及三个本地账号。核心 RBAC 规则：

```csv
g, admin, role:admin
g, hchenxa-org:argo-admin, role:admin

p, role:tenant-a-viewer, applications, get, team-a/*, allow
p, role:tenant-a-viewer, projects, get, team-a, allow
p, role:tenant-a-viewer, logs, get, team-a/*, allow
g, tenant-a-viewer, role:tenant-a-viewer
g, hchenxa-org:argo-viewer, role:tenant-a-viewer

g, tenant-b-viewer, proj:team-b:viewer
g, tenant-a-developer, proj:team-a:developer
```

注意 `policy.default: role:no-access`，否则 `role:readonly` 会让所有登录用户看到所有项目。

权限矩阵：

| 身份 | 全局/项目角色 | 可见应用 | 可 sync | 越权结果 |
|------|--------------|---------|--------|---------|
| `tenant-a-viewer` | 全局 `role:tenant-a-viewer` | team-a | 否 | team-b `PermissionDenied` |
| `tenant-b-viewer` | `proj:team-b:viewer` | team-b | 否 | team-a `PermissionDenied` |
| `tenant-a-developer` | `proj:team-a:developer` | team-a | 是 | team-b 无权限 |
| `hchenxa`（argo-admin） | `role:admin` | 全部 | 是 | — |

实际 CLI 结果也能对上：

- `tenant-a-viewer` 的 `app list` 只显示 team-a 的 `guestbook-dev` / `guestbook-prod`；访问 team-b 应用报 `PermissionDenied`；`app sync --dry-run` 也被拒绝。
- `tenant-b-viewer` 只能看到 `guestbook-team-b-dev`，访问 team-a 应用被拒绝。
- `tenant-a-developer` 对 team-a 应用执行 `app sync --dry-run` 成功，返回 dry-run diff：

```text
ConfigMap   team-a-dev  guestbook-config  OutOfSync  configured (dry run)
Service     team-a-dev  guestbook         OutOfSync  configured (dry run)
Deployment  team-a-dev  guestbook         OutOfSync  configured (dry run)
```

跨租户硬隔离测试：用 `team-a` project 创建指向 `team-b-dev` 的 Application，结果符合预期：

```text
InvalidSpecError: application destination server 'in-cluster' and namespace 'team-b-dev'
do not match any of the allowed destinations in project 'team-a'
```

SSO group 的映射因为缺少第二个 GitHub 账号，只做了策略校验：

```bash
argocd admin settings rbac can hchenxa-org:argo-viewer get applications team-a/guestbook-dev --namespace argocd
# Yes
argocd admin settings rbac can hchenxa-org:argo-viewer get applications team-b/guestbook-team-b-dev --namespace argocd
# No
```

第二个 SSO 账号后来用 GLAUTH LDAP 补测了：`bob` 属于 `argo-viewer`，映射到 `role:tenant-a-viewer`。登录后 `argocd account get-user-info` 显示 `Groups: argo-viewer`，`app list` 只返回 team-a 的 `guestbook-dev` 和 `guestbook-prod`；执行 `app sync guestbook-dev --dry-run` 和访问 team-b 应用都返回 `PermissionDenied`。GitHub 的第二个真实账号仍未测，但 SSO group → RBAC 的链路已经验证。

## 06 排错与生产清单

| 现象 | 原因 | 处理 |
|------|------|------|
| `user "xxx" not in required orgs or teams` | org 名写错、用户不在组织/team、OAuth App 未获组织批准、SAML token 未授权 | 检查 org/team 配置；批准 OAuth App；重新授权 |
| Dex 报 `user not in org or application not authorized to read org data` | 新组织默认开启 OAuth App 访问限制 | 组织 Settings → Third-party Access 批准 OAuth App |
| 能登录但 groups 为空 | 配了 `teams` 但值不符合 `teamNameField`，或没配 `orgs` 且 `loadAllGroups` 为 false | 统一 `teamNameField` 和 teams 值 |
| 登录超时 | Dex Pod 出不了网 | 给 dex-server 注入代理环境变量 |
| 登录成功但看不到任何应用 | `policy.default` 是 no-access 且用户没有匹配角色 | 检查 `g` 绑定和 group 名 |
| viewer 能看到所有项目 | `policy.default` 还是 `role:readonly` | 改成 `role:no-access` |
| project role 不生效 | 绑定写成了 `role:...` 或角色名不存在 | 写成 `proj:<project>:<role>` |
| `Account ... does not have login capability` | 用了 `accounts.<name>.capabilities` | 改成 `accounts.<name>: "apiKey, login"` |
| 跨租户 Application 报 `InvalidSpecError` | project 的 destinations 不允许目标 namespace | 预期结果，不要扩大 project destinations |

生产清单：

- 禁用本地 admin，或至少改密码并限制访问。
- 接入 SSO，按组映射 RBAC，给 `argo-admin` / `argo-viewer` 这类组分配明确角色。
- `policy.default: role:no-access`，按最小权限给全局角色。
- 每个团队一个 AppProject，限制 `sourceRepos`、`destinations` 和资源白名单。
- 用 CLI 做回归验证，而不是只靠 UI 点击。

## 07 收个尾

SSO 和多租户 RBAC 的关键，可以压缩成一句话：

**Dex 负责认人，RBAC 负责给权限，AppProject 负责划边界；三者各管一层，都配到位才叫隔离。**

下一篇，我们来看 Argo CD 的源类型与扩展：除了 Helm、Kustomize、Directory，还有 OCI、CMP 插件以及 Terraform 这类非 Kubernetes 工具，到底应该怎么接。

---

> 我是 {{作者名}},{{一句话简介}}。如果你觉得今天这篇有收获,欢迎**点赞、在看、转发**三连,我们下篇见。
