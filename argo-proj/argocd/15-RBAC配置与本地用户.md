# 15-RBAC 配置与本地用户:规则语法、CLI 管理与权限测试结论

> 08 用两个租户验证了 AppProject / project role;这一篇把 Argo CD 自身的 RBAC 语法和
> 本地账号体系系统拆开:规则怎么写、资源/动作有哪些、全局与项目角色怎样配合、
> 本地用户怎样声明和用 CLI 管理,以及哪些结论是本机实测过的。
>
> **类型**:Reference(参考)
> **状态**:部分实测(2026-12-26;RBAC 规则语法、资源/动作矩阵、本地账号生命周期与 Token 已实测;匿名访问、SSO email scope 与 UI 点击未测)
> **版本基线**:Argo CD v3.5.6
> **适用**:设计 Argo CD RBAC、创建本地用户/API token、排查 permission denied
> **不覆盖**:SSO / Dex 配置(见 [07-SSO与Dex](07-SSO与Dex.md))、多租户 AppProject 实验(见 [08-多租户RBAC](08-多租户RBAC.md))、CLI 综合排障(见 [09-CLI验证手册](09-CLI验证手册.md))

---

## 一、先看结论

- **Argo CD RBAC 基于 Casbin,只有 `p` 和 `g` 两种规则。** `g` 把用户或组绑定到角色;`p` 给角色、用户或组授予权限。
- **没有 `u` 规则。** v3.5.6 写 `u, alice, role:...` 会直接触发 `policy syntax error`;用户和组都用 `g, <subject>, <role>` 绑定。本地用户也可以直接用 `p, <username>, ...` 授权。
- **角色名必须带 `role:` 前缀。** `g, user, role:reader` 生效;`g, user, reader` 会被当成未定义角色,`rbac validate` 会警告 `user defined roles not found`。
- **`p` 的语法是 `p, <role/user/group>, <resource>, <action>, <object>, <effect>`。** `effect` 是 `allow` 或 `deny`;`deny` 优先于 `allow`,与规则出现顺序无关。
- **粒度有资源、动作、对象三层。** `applications` 有 `get/create/update/delete/sync/action/override`;`applicationsets` 只有 `get/create/update/delete`;还有 `projects`、`clusters`、`repositories`、`logs`、`exec`、`accounts`、`extensions` 等。
- **`applications` 和 `applicationsets` 的对象格式是 `<project>/<name>`。** 支持 `*` / `team-a/*` 通配;`applications` 还能细到 `delete/*/Pod/*/*` 这种子资源动作。
- **`policy.default` 是所有已认证用户的最低权限。** 它先于用户自己的策略评估,命中后**不能再用 `deny` 覆盖**;`role:no-access` 不是魔法,只是一个约定名称,如果 `policy.csv` 真的定义了同名角色,它就会生效。
- **本地用户不是用 `argocd account create` 创建的。** 先把 `accounts.<name>: apiKey, login` 写进 `argocd-cm`,再用 `argocd account update-password` 设密码、用 `argocd account generate-token` 生成 token。
- **能力名不是 `api`。** v3.5.6 里 `accounts.<name>: "api, login"` 只识别 `login`,`account list` 只显示 `login`,生成 token 会报 `does not have apiKey capability`;正确写法是 `apiKey, login`。
- **本地账号没有 groups。** 想要组和复杂 SSO 能力要用 Dex / OIDC;本地账号适合小团队和自动化 API 账号。

---

## 二、配置位置与关键字段

### 2.1 全局 RBAC:`argocd-rbac-cm`

| 字段 | 作用 | 默认 / 说明 |
|------|------|-------------|
| `policy.csv` | 主策略,CSV 格式 | `p` 和 `g` 规则 |
| `policy.default` | 所有已认证用户的默认角色 | 常用 `role:readonly` 或自定义最小角色;`role:no-access` 只是约定名 |
| `scopes` | SSO 用户哪些 claim 参与 RBAC | 默认 `[groups]`;可写 `[groups, email]` 等 |
| `policy.matchMode` | 匹配模式 | `glob`(默认)或 `regex` |
| `policy.<name>.csv` | 额外策略文件 | 按 key 名排序后拼接到 `policy.csv` 后面 |

`policy.<name>.csv` 的拼接能力在本机实测过:只加 `policy.lab.csv`,不改 `policy.csv`,
`argocd admin settings rbac can ... --namespace argocd` 就能看到新角色/绑定,真实登录用户也获得了权限。

### 2.2 本地账号相关:`argocd-cm`

| 字段 | 作用 | 示例 |
|------|------|------|
| `accounts.<name>` | 声明本地账号及其能力 | `accounts.alice: "apiKey, login"` |
| `accounts.<name>.enabled` | 是否启用账号;默认启用 | `accounts.alice.enabled: "false"` |
| `admin.enabled` | 是否允许内置 `admin` 登录 | `admin.enabled: "false"` |
| `users.anonymous.enabled` | 是否启用匿名访问 | 本篇未实测 |

能力只有两个:

| 能力 | 含义 | 未开启时的表现 |
|------|------|----------------|
| `login` | 可以用 `argocd login` / UI 登录 | 登录报 `Account ... does not have login capability` |
| `apiKey` | 可以生成 API token | `argocd account generate-token` 报 `account ... does not have apiKey capability` |

> 注意:旧的 `accounts.<name>.capabilities` 键不是 v3.5.6 的账号声明方式;实测 `accounts.<name>: "api, login"` 的账号只显示 `login` 能力。新配置统一写 `apiKey, login`。

### 2.3 密码与 Token 存储:`argocd-secret`

`argocd account update-password` 会在 `argocd-secret` 中写:

- `accounts.<name>.password`(bcrypt hash)
- `accounts.<name>.passwordMtime`
- `accounts.<name>.tokens`(账号 token 列表/元数据)

`argocd account get --account <name> -o yaml` 会显示能力、启用状态和 token 的 `id` / `issuedAt` / `expiresAt`。
不要直接 `kubectl apply` 整个 `argocd-secret`;里面有 `admin.password`、`server.secretkey` 和 TLS 证书。删除本地账号时按第 4.5 节删指定 key。

### 2.4 内置角色

Argo CD 内置两个角色,来自 `assets/builtin-policy.csv`:

| 角色 | 权限 |
|------|------|
| `role:readonly` | 读取 applications、applicationsets、clusters、projects、repositories、certificates、accounts、gpgkeys、logs 等 |
| `role:admin` | 所有资源读写,包括 applications sync/ override / action、project / cluster / repository / account / gpgkey / exec 等;并继承 `role:readonly` |

内置策略默认也会参与评估;内置策略里还包含 `write-repositories` 资源,但 CLI 的严格校验不把它当公开资源名,日常用 `repositories` 授权即可。

---

## 三、规则语法详解

### 3.1 `g`:绑定用户/组到角色

```text
g, <user/group>, <role>
```

- `<user/group>`:本地用户名、SSO 用户名(来自 token 的 `federated_claims.user_id`),或 SSO groups claim 里的组名。
- `<role>`:必须以 `role:` 开头,例如 `role:admin`、`role:team-viewer`。
- 可以写角色到角色的继承:`g, role:writer, role:reader`,这样 `role:writer` 同时拥有 `reader` 的权限。
- **没有 `u` 规则的替代写法**:用户和组都写成普通 subject;用户也可以不经过 `g`,直接用 `p, <username>, ...`。

```csv
p, role:reader, applications, get, team-a/*, allow
p, role:writer, applications, sync, team-a/*, allow
g, role:writer, role:reader
g, alice, role:writer
g, my-sso-group, role:reader
p, bob, applications, get, team-a/guestbook-dev, allow
```

本机实测结论:

| 写法 | 结果 |
|------|------|
| `g, local-alice, role:app-reader` | 可以 get `team-a` 的 Application,不能 get `team-b` |
| `g, sso-team-a, role:app-reader` | 以 subject 名测试可以匹配;真实 SSO 组在 07 的 LDAP 实验中也验证过 |
| `g, role:writer, role:reader` | `writer` 自动继承 `reader` 的 get 权限 |
| `p, local-carol, applications, get, team-a/guestbook-dev, allow` | 本地用户直接 `p`,不需要 `g`,只对该 Application 生效 |
| `g, local-bob, reader` | 不生效;缺少 `role:` 前缀 |
| `u, alice, role:u-test` | `rbac validate` 报 `Policy is invalid: <nil>`,`rbac can` 报 `invalid user policy: policy syntax error` |

> SSO 组注意:如果直接用 `p, <group>, ...` 而不先用 `g, <group>, role:...`,官方文档明确说明该策略不会被考虑;给组授权时始终先 `g` 再 `p`。

### 3.2 `p`:权限策略

```text
p, <role/user/group>, <resource>, <action>, <object>, <effect>
```

`effect` 是 `allow` 或 `deny`。`deny` 优先于 `allow`,规则顺序不影响结果。

```csv
p, role:ops, applications, get, team-a/*, allow
p, role:ops, applications, delete, team-a/guestbook-dev, deny
p, role:ops, applications, sync, team-a/*, allow
```

本机实测:

- `role:ops` 允许 `team-a/*` 的所有 applications 动作,但显式 deny `team-a/guestbook-dev` 的 delete:
  - delete `team-a/guestbook-dev` → `No`
  - delete `team-a/guestbook-prod` → `Yes`
- 把 `deny` 行放在 `allow` 行前面,结果一样是 `No`,说明规则顺序无影响。
- `p, local-carol, applications, get, team-a/guestbook-dev, allow`:gate 只匹配 `guestbook-dev`,对 `guestbook-prod` 是 `No`。

### 3.3 资源与动作矩阵

v3.5.6 文档给出的合法组合:

| 资源 \ 动作 | get | create | update | delete | sync | action | override | invoke |
|-------------|:---:|:------:|:------:|:------:|:----:|:------:|:--------:|:------:|
| `applications` | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| `applicationsets` | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ |
| `clusters` | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ |
| `projects` | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ |
| `repositories` | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ |
| `accounts` | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `certificates` | ✅ | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ | ❌ |
| `gpgkeys` | ✅ | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ | ❌ |
| `logs` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `exec` | ❌ | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `extensions` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |

本机 `argocd admin settings rbac can` 实测结论:

| 资源 / 动作 | 结果 |
|------------|------|
| `applicationsets get team-a/guestbook-envs` | `Yes`;`team-b/guestbook-envs` 为 `No` |
| `applicationsets sync` | 直接报错:`'sync' is not a valid action for applicationsets` |
| `applicationsets get/create/update/delete`(策略文件包含四项) | 均为 `Yes`;`sync` 报非法动作 |
| `projects get team-a` | `Yes`;`team-b` 为 `No` |
| `clusters get in-cluster` | `Yes` |
| `repositories get some-repo` | `Yes` |
| `logs get team-a/guestbook-dev` | `Yes`;`team-a/guestbook-prod` 为 `No` |
| `exec create team-a/guestbook-dev` | `Yes` |
| `extensions invoke httpbin` | `Yes` |
| `applications override team-a/guestbook-dev` | `Yes` |
| `applications action//Pod/maintenance-off team-a/guestbook-dev` | `Yes` |
| `accounts update tenant-a-viewer` | `Yes` |
| `accounts get`(CLI 严格模式) | 报错:`'get' is not a valid action for accounts`;加 `--strict=false` 返回 `Yes`;真实服务器行为见 6.4 |

> `applicationsets` 的 `<object>` 是 `<app-project>/<app-name>`,其中 `<app-project>` 表示该 ApplicationSet 有权创建 Application 的项目;不是 ApplicationSet 自己所在的项目。

### 3.4 Application 细粒度动作

`update` / `delete` 默认只作用于 Application 对象本身(从 v3.0 起不再自动继承到子资源)。要允许操作子资源,写成:

```text
<action>/<group>/<kind>/<ns>/<name>
```

示例:

```csv
p, role:pod-deleter, applications, delete/*/Pod/*/*, team-a/guestbook-dev, allow
p, role:all-updater, applications, update/*, team-a/guestbook-dev, allow
p, role:no-sub-update, applications, update, team-a/guestbook-dev, allow
p, role:no-sub-update, applications, update/*, team-a/guestbook-dev, deny
```

`action` 的格式是 `action/<group>/<kind>/<action-name>`,例如 `action/extensions/DaemonSet/restart`、core group 的 `action//Pod/maintenance-off`。
`override` 允许用本地 manifest 或不同 revision 做 override sync;生产建议在 `argocd-cm` 打开 `application.sync.requireOverridePrivilegeForRevisionSync: "true"`。

本机实测:

- `p, role:pod-deleter, applications, delete/*/Pod/*/*, team-a/guestbook-dev, allow`:
  - `delete` Application 本身 → `No`
  - `delete/*/Pod/*/*` → `Yes`
- `action//Pod/maintenance-off` → `Yes`
- `override` → `Yes`

### 3.5 `policy.default` 与匿名访问

- `policy.default` 给**所有已认证用户**兜底权限,在用户/组策略之前评估。
- 一旦默认策略命中(allow 或 deny),后续用户策略不再改变结果;也就是说,**默认角色给的 allow 不能用用户的 `deny` 覆盖**(本机实测:默认 `role:readonly` + 用户显式 deny get,结果仍是 `Yes`)。
- 因此不要把 `policy.default` 设成 `role:readonly` 后再指望 deny 收回;应使用自定义的最小默认角色(例如 `role:authenticated`)。
- `role:no-access` 不是内置角色,只是常见命名。本机实测:如果 `policy.default: role:no-access` 且 `policy.csv` 定义 `p, role:no-access, projects, get, team-a, allow`,默认用户就能 get `team-a`;没有定义时才是无权限。所以用这个名字时不要再给它写策略。
- 匿名访问由 `argocd-cm` 的 `users.anonymous.enabled` 开启,匿名用户使用 `policy.default`;本篇未做匿名访问实验。

### 3.6 glob 与 regex

`policy.matchMode` 默认 `glob`。glob 模式下 `/` 不是分隔符,`*` 可以跨 `/`;需要严格正则时切到 `regex`。

本机实测:

| 模式 | 策略 object | 请求 object | 结果 |
|------|-------------|-------------|------|
| `glob` | `team-*/guestbook-*` | `team-a/guestbook-dev` | Yes |
| `glob` | `team-[ab]/.*` | `team-a/guestbook-dev` | No |
| `regex` | `team-[ab]/.*` | `team-a/guestbook-dev` | Yes |

### 3.7 策略拼接:`policy.<name>.csv`

在 `argocd-rbac-cm` 中新增任意 `policy.<name>.csv` key,Argo CD 会按 key 名排序并把内容拼接到主 `policy.csv` 之后。适合 Kustomize/Helm overlay 或按团队拆策略;本机用 `policy.lab.csv` 实测有效。

---

## 四、本地用户与 CLI 管理

### 4.1 基本限制

- Argo CD 只有一个内置用户 `admin`(superuser)。
- 本地账号没有 groups、登录历史等高级功能;小团队或自动化 API 账号可以用,复杂权限和组映射推荐 SSO。
- 用户名最长 32 个字符。
- 本地账号创建后必须配置 RBAC,否则会落到 `policy.default`。

### 4.2 第一步:在 `argocd-cm` 声明账号

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-cm
  namespace: argocd
data:
  accounts.rbac-viewer: "apiKey, login"
  accounts.rbac-viewer.enabled: "true"
```

- `apiKey` 允许生成 API token;`login` 允许 CLI/UI 登录。
- 禁用账号写 `accounts.<name>.enabled: "false"`;实测登录会报 `Account <name> is disabled`。
- 不需要也不应该写 `accounts.<name>.capabilities`(v3.5.6 的声明值就是 `accounts.<name>`)。
- 旧写法 `accounts.<name>: "api, login"` 在本机只得到 `login` 能力;`account list`/`account get` 看不到 `apiKey`,`generate-token` 失败。

### 4.3 第二步:CLI 管理命令

v3.5.6 的 `argocd account` 子命令里**没有 `create`**:创建账号要先修改 `argocd-cm`,CLI 负责设置密码、生成/删除 token、查询状态。

| 命令 | 作用 | 实测 |
|------|------|------|
| `argocd account list` | 列出账号 | admin 或拥有 `accounts get *` 权限的用户看到全部;普通用户只看到自己 |
| `argocd account get --account <name> -o yaml` | 查看账号能力/启用状态/tokens | 实测输出 `capabilities`、`enabled`、`tokens` |
| `argocd account get-user-info` | 查看当前登录身份 | 本地账号输出 `Username`、`Issuer: argocd`、`Groups` 为空;SSO 用户带 groups |
| `argocd account update-password` | 修改自己的密码;带 `--account` 可让有权限的管理员/账号修改其他本地账号密码 | 管理员改他人密码和自己的旧/新密码都实测成功 |
| `argocd account generate-token --account <name>` | 生成 API token;支持 `--expires-in`、`--id` | `apiKey` 账号成功;`api` 账号失败 |
| `argocd account delete-token --account <name> <id>` | 删除指定 token | 删除后旧 token 调用 API 返回 `Logged In: false` |
| `argocd account bcrypt` | 生成 bcrypt hash(用于手工 patch `argocd-secret`) | 命令存在;本实验主要走 `update-password` |
| `argocd account session-token` | 输出当前会话 token | 命令可用;可配 `--output json` |
| `argocd account can-i <action> <resource> <object>` | 以当前用户身份检查权限(会考虑 project role) | 实测 `get applications` -> yes、`sync applications` -> no |

### 4.4 完整创建流程

```bash
# 1. 声明账号(或直接 patch argocd-cm)
kubectl -n argocd patch cm argocd-cm --type merge \
  -p '{"data":{"accounts.rbac-viewer":"apiKey, login"}}'

# 2. 管理员设置密码
ADMIN_PW=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d)
argocd account update-password \
  --account rbac-viewer \
  --current-password "$ADMIN_PW" \
  --new-password '<lab-password>'

# 3. 用户登录
argocd --config /tmp/rbac-viewer.yaml login localhost:8080 \
  --username rbac-viewer --password '<lab-password>' --insecure

# 4. 生成 API token
argocd account generate-token --account rbac-viewer --expires-in 1h --id lab-1
argocd account get --account rbac-viewer -o yaml

# 5. 给账号配 RBAC(用额外 key,避免整段覆盖已有 policy.csv)
kubectl -n argocd patch cm argocd-rbac-cm --type merge \
  -p '{"data":{"policy.rbac-lab.csv":"p, role:app-reader, applications, get, team-a/*, allow\ng, rbac-viewer, role:app-reader\n"}}'
```

如果不用 `update-password`,也可以 `argocd account bcrypt --password '<password>'` 生成 hash 后 patch 到 `argocd-secret` 的 `accounts.<name>.password`;两条路最终都写入同一个 Secret。

Token 使用:

```bash
TOKEN=$(argocd account generate-token --account rbac-viewer --id lab-2)
argocd --server localhost:8080 --insecure --auth-token "$TOKEN" app list
```

实测 token 的元数据出现在 `account get` 的 `tokens` 列表(含 `id`、`issuedAt`、`expiresAt`);`delete-token` 后旧 token 失效。

### 4.5 禁用、删除与安全注意

```bash
# 禁用账号
kubectl -n argocd patch cm argocd-cm --type merge \
  -p '{"data":{"accounts.rbac-disabled.enabled":"false"}}'

# 删除账号声明
kubectl -n argocd patch cm argocd-cm --type json \
  -p '[{"op":"remove","path":"/data/accounts.rbac-direct"}]'

# 删除对应密码/token(按实际存在的 key 操作)
kubectl -n argocd patch secret argocd-secret --type json \
  -p '[{"op":"remove","path":"/data/accounts.rbac-direct.password"}]'
```

- 删除 `argocd-cm` 声明后账号立即无法登录,建议同步清理 `argocd-secret` 中残留 key。
- 有本地账号后建议设置 `admin.enabled: "false"` 禁用内置 admin。
- 本地用户和 SSO 同时使用时,**不要用 `g, <local-user>, role:...`** 绑定本地用户:如果某个 SSO 用户的 groups/scope 恰好与本地用户名相同,会产生权限串号;应直接写 `p, <local-user>, ...`。
- 登录失败次数限制由环境变量控制:`ARGOCD_SESSION_FAILURE_MAX_FAIL_COUNT`(默认 5)、`ARGOCD_SESSION_FAILURE_WINDOW_SECONDS`(默认 300)等,详见官方 user management 文档。

---

## 五、实践:临时账号与真实 API 权限矩阵

实验清单:[`labs/rbac/`](labs/rbac/README.md)

### 5.1 账号能力实测

| 账号配置 | `account list` 显示能力 | 登录 | 生成 token |
|---------|------------------------|------|-----------|
| `accounts.rbac-viewer: "apiKey, login"` | `apiKey, login` | 成功 | 成功 |
| `accounts.rbac-api: "api, login"` | `login` | 成功 | 失败:`does not have apiKey capability` |
| 既有 `accounts.tenant-a-viewer: "api, login"` | `login` | 成功 | 失败:`does not have apiKey capability` |

### 5.2 真实账号权限矩阵

使用两个已有的基线应用 `guestbook-dev` / `guestbook-prod`(team-a)、`guestbook-team-b-dev`(team-b)和 ApplicationSet `guestbook-envs`(template project=team-a):

| 账号 / 策略 | `app list` | `app get` | `app sync --dry-run` | `appset` | `proj get team-a` | `account list` |
|------------|-----------|----------|--------------------|----------|-------------------|---------------|
| `rbac-viewer`:app/appset/project read team-a | 只见 team-a 两个 App | 成功 | 拒绝:`applications, sync, ...` | list/get 均可 | 成功 | 只见自己 |
| `rbac-direct`:直接 `p` 授权 `team-a/guestbook-dev` | 只见 `guestbook-dev` | 拒绝:`projects, get, team-a` | 拒绝 | 拒绝 | 拒绝 | 只见自己 |
| `rbac-syncer`:sync team-a/* + 继承 reader | — | 拒绝:`projects, get, team-a` | team-a 成功;team-b 拒绝 | — | 拒绝 | — |
| `rbac-acct`:`accounts get *` | 空列表 | — | — | — | — | 看到全部账号 |
| `rbac-disabled`:`enabled: "false"` | 登录失败:`Account rbac-disabled is disabled` | — | — | — | — | — |

关键观察:

- **`argocd app get <app>` 不只检查 applications get**:`rbac-direct`/`rbac-syncer` 即使有 application get,因缺少 `projects get team-a`,`app get` 仍返回 `PermissionDenied desc = permission denied: projects, get, team-a`。要给用户完整查看应用详情,记得同时授予所属 project 的 `get`。
- `app sync --dry-run` 只需要 `applications sync`;`rbac-syncer` 没有 project get 也能成功 dry-run team-a,但访问 team-b 仍被拒绝。
- `argocd account list` 的可见性受 `accounts get` 影响:没有该权限的普通用户看到的是自己的账号;有 `accounts get *` 的 `rbac-acct` 能看到全部账号。
- ApplicationSet 的权限按 template project 归属:给 `applicationsets get team-a/*`,可以 get `guestbook-envs`(template `project: team-a`),但对 `team-b/*` 为 `No`。

---

## 六、测试结论汇总

### 6.1 规则语义(离线 `argocd admin settings rbac can --policy-file`)

| 测试 | 结果 | 结论 |
|------|------|------|
| `g, local-alice, role:app-reader` | team-a Yes / team-b No | 用户可通过 `g` 绑定角色 |
| `g, sso-team-a, role:app-reader` | Yes | 同一个 subject 匹配机制可承载 SSO 组名 |
| `g, local-bob, reader` | No;validate 警告未定义角色 | 角色名必须有 `role:` 前缀 |
| `u, alice, role:u-test` | 语法错误 | v3.5.6 不支持 `u` 规则 |
| `p, local-carol, applications, get, team-a/guestbook-dev, allow` | 仅对应 App Yes | 本地用户可绕过角色直接 `p` 授权 |
| `g, role:writer, role:reader` | writer 拥有 reader 的 get | 支持角色继承 |
| allow+deny / deny+allow | 均 No | deny 优先,顺序无关 |
| `policy.default: role:readonly` + 显式 deny get | 仍 Yes | 默认角色 allow 不能被 deny 覆盖 |
| `policy.default: role:no-access` + 定义同名 role | 允许对应 project | `role:no-access` 只是普通角色名 |
| regex `team-[ab]/.*` | regex 模式 Yes;glob 模式 No | `policy.matchMode` 生效 |
| glob `team-*/guestbook-*` | Yes | glob 默认可用,`*` 不做斜杠分隔 |

### 6.2 资源/动作与策略校验

| 测试 | 结果 | 结论 |
|------|------|------|
| `applicationsets get/create/update/delete` | 均 Yes | ApplicationSet 细粒度动作有效 |
| `applicationsets sync` | 非法动作错误 | ApplicationSet 不支持 sync 权限 |
| `applications` 的 `delete/*/Pod/*/*` | 子资源动作 Yes;删 Application 本身 No | 细粒度动作可精确控制子资源 |
| `applications override` / `action//Pod/maintenance-off` | Yes | override 与资源 action 可分别授权 |
| `logs get` / `exec create` | Yes | 日志和执行分别由 logs/exec 控制 |
| `extensions invoke` | Yes | 扩展调用用 `extensions invoke` |
| `rollback applications ...` | 非法动作错误 | v3.5.6 CLI 严格校验不接受 rollback |
| `validate` 包含 `applicationsets sync` / `accounts create` | 仍显示 `Policy is valid` | `validate` 只检查语法,不检查动作/资源是否合法;要测语义用 `rbac can` 或真实登录 |
| `policy.lab.csv` 额外 key | 真实用户获得权限 | `policy.<name>.csv` 组合生效 |
| `accounts get` 在 `rbac can --strict` | 严格模式报错;`--strict=false` Yes;真实 `account can-i`/`account list` 通过 | CLI 的严格校验名单与服务器实际支持有差异,以真实 API/`account can-i` 为准 |

### 6.3 本地账号与 CLI

| 测试 | 结果 | 结论 |
|------|------|------|
| `account list` / `account get` | 显示能力、enabled、tokens | 账号状态可查 |
| `account update-password --account <name>`(admin) | `Password updated` | 管理员可设置他人密码 |
| 用户自己 `account update-password --current-password ... --new-password ...` | 旧密码失效、新密码可登录 | 支持自助改密 |
| `accounts.<name>.enabled: "false"` | 登录报 `Account ... is disabled` | 可禁用本地账号 |
| 删除 `accounts.<name>` | 账号从列表消失,登录失败 | 删除声明即可失效;再清理 Secret |
| `generate-token --expires-in 1h --id lab-1` | 返回 token,`account get` 显示 id/时间 | Token 带过期时间和 id |
| 删除 token 后使用旧 token | `Logged In: false` | 删除立即生效 |
| `apiKey, login` vs `api, login` | 前者可生成 token;后者只显示 login | 能力名必须写 `apiKey` |

### 6.4 本次未覆盖

- 匿名访问(`users.anonymous.enabled`)与匿名角色。
- SSO 的 `scopes: '[groups, email]'` 中 email claim 的实际授权。
- Argo CD UI 的点击路径(本篇验证走 CLI/API)。
- `server.rbac.disableApplicationFineGrainedRBACInheritance` 的兼容模式(从 v2 升到 v3 的旧行为)。
- `applicationsets` 的实时 create/update/delete 调用(只验证了权限判定)。

---

## 七、常见坑速查

| 现象 | 原因 | 处理 |
|------|------|------|
| 策略校验报 `invalid user policy: policy syntax error` | 写了 `u, ...` 或字段不足 | 用 `g, <user/group>, role:<role>`;检查 `p` 的 6 个字段 |
| `user defined roles not found in policies: reader` | 角色缺少 `role:` 前缀或角色未定义 | 写 `role:reader`,并确保有 `p, role:reader, ...` |
| 策略通过了 validate 但用户没有权限 | `validate` 只做语法检查;动作/资源名或 object 不匹配 | 用 `rbac can <subject> ...` 或实际账号 `account can-i` 验证 |
| `argocd account create` 不存在 | v3.5.6 没有该子命令 | 先 patch `argocd-cm`,再 `account update-password` / `generate-token` |
| `generate-token` 报 `does not have apiKey capability` | 账号能力写成了 `api` 或缺少 `apiKey` | 改成 `accounts.<name>: "apiKey, login"` |
| `Account ... does not have login capability` | 账号缺少 `login`,或用了 `.capabilities` 键 | 写 `accounts.<name>: "apiKey, login"` |
| 普通用户 `account list` 只看到自己 | 缺少 `accounts get` 权限 | 给对应角色 `p, role:..., accounts, get, *, allow`;注意这能看到全部账号元数据 |
| `argocd app get` 报 `permission denied: projects, get, <project>` | 只授予了 applications get,没授予 project get | 补充 `p, role:..., projects, get, <project>, allow` |
| 给 SSO 组写 `p, group, ...` 不生效 | 没有先用 `g, group, role:...` 绑定角色 | 先 `g`,再把 `p` 写给角色 |
| 默认角色是 `role:readonly`,想用 deny 收回某些权限 | 默认策略一旦 allow 不可被 deny 覆盖 | 改为最小自定义默认角色,或用 `role:no-access` 且不要定义同名策略 |
| 本地用户和 SSO 组同名导致权限串号 | 本地用户用 `g` 绑角色,SSO 组的 scope 与用户名冲突 | 本地用户直接写 `p, <username>, ...` |

---

## 八、下一步

- 结合 [07-SSO与Dex](07-SSO与Dex.md) 验证真实 SSO group 的 `scopes` 与 `g` 绑定。
- 结合 [08-多租户RBAC](08-多租户RBAC.md) 设计 AppProject + project role 的租户边界。
- 结合 [09-CLI验证手册](09-CLI验证手册.md) 把权限矩阵写进回归脚本。
- 本地账号创建、密码、token 的完整操作清单见 [`labs/rbac/README.md`](labs/rbac/README.md)。
- 生产上把本地账号主要用于自动化 API 账号,并关闭 `admin.enabled`;人工用户优先走 SSO。

## 九、参考

- [Argo CD RBAC Configuration](https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/)
- [Argo CD User Management](https://argo-cd.readthedocs.io/en/stable/operator-manual/user-management/)
- [Argo CD Projects(RBAC)](https://argo-cd.readthedocs.io/en/stable/user-guide/projects/)
- [builtin-policy.csv](https://github.com/argoproj/argo-cd/blob/master/assets/builtin-policy.csv)
- [08-多租户RBAC](08-多租户RBAC.md)
- [09-CLI验证手册](09-CLI验证手册.md)
- [RBAC 与本地用户实验清单](labs/rbac/README.md)
