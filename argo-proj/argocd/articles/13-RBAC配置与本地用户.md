# Argo CD RBAC 配置全解：从 p/g 语法、资源粒度到本地用户管理

> 配过 Argo CD 的人多少都踩过 RBAC 的坑：想按人授权却听说要写 `u`，想给 ApplicationSet 授权却发现 `sync` 不合法，想建个本地账号又在 CLI 里找不到 `account create`。这一篇把 Argo CD v3.5.6 的 RBAC 规则和本地用户管理拆开讲清，并给出本机实测的权限矩阵和结论。

## 01 先看结论：RBAC 只有 p 和 g，本地用户要先声明

- **Argo CD RBAC 基于 Casbin，只有 `p` 和 `g` 两种规则。** 没有 `u` 规则；`u, alice, role:...` 在 v3.5.6 会直接报语法错误。
- **用户和组都用 `g` 绑定角色。** 本地用户、SSO 用户、SSO 组都写成普通 subject；本地用户还可以直接写 `p, <username>, ...` 授权。
- **角色名必须带 `role:` 前缀。** 也支持角色继承：`g, role:writer, role:reader`。
- **权限粒度是「资源 + 动作 + 对象」。** `applications` 支持 get/create/update/delete/sync/action/override；`applicationsets` 只支持 get/create/update/delete；对象通常是 `<project>/<name>`。
- **`policy.default` 是所有已认证用户的兜底权限。** 默认策略的 allow 不能被用户的 `deny` 覆盖；`role:no-access` 不是魔法，只是约定名。
- **本地用户不是用 `argocd account create` 创建的。** 先在 `argocd-cm` 写 `accounts.<name>: apiKey, login`，再用 CLI 设密码、生成 Token。
- **能力名是 `apiKey`，不是 `api`。** 实测 `api, login` 只得到 login 能力，生成 Token 会报 `does not have apiKey capability`。

## 02 规则语法：g 绑定，p 授权

### `g` 规则

```text
g, <user/group>, <role>
```

- 第二个字段可以是本地用户名、SSO 用户名，或 SSO groups claim 里的组名。
- 第三个字段是角色，必须带 `role:` 前缀。
- 角色可以继承角色，例如 `g, role:writer, role:reader`。

```csv
p, role:reader, applications, get, team-a/*, allow
p, role:writer, applications, sync, team-a/*, allow
g, role:writer, role:reader
g, alice, role:writer
g, my-sso-group, role:reader
p, bob, applications, get, team-a/guestbook-dev, allow
```

几个容易写错的点：

- **没有 `u` 规则。** 我实测写 `u, alice, role:u-test`，`rbac validate` 报 `Policy is invalid`，`rbac can` 直接报 `invalid user policy: policy syntax error`。
- **漏写 `role:` 前缀不会报错，但不会生效。** `g, alice, reader` 会被当成未定义角色，校验时提示 `user defined roles not found in policies: reader`。
- **直接给本地用户写 `p` 可以。** 上面例子里的 `p, bob, applications, get, team-a/guestbook-dev, allow` 不需要经过 `g`。
- **给 SSO 组授权时，先 `g` 再 `p`。** 官方文档明确说明：如果不先用 `g` 把组绑定到角色，直接写 `p, <group>, ...` 可能不会被考虑。

### `p` 规则

```text
p, <role/user/group>, <resource>, <action>, <object>, <effect>
```

`effect` 是 `allow` 或 `deny`。实测 `deny` 优先于 `allow`，而且和规则在文件里的先后顺序无关：

```csv
p, role:ops, applications, *, team-a/*, allow
p, role:ops, applications, delete, team-a/guestbook-dev, deny
```

- `ops` 删除 `team-a/guestbook-dev`：拒绝。
- `ops` 删除 `team-a/guestbook-prod`：允许。
- 把 `deny` 放到 `allow` 前面，结果仍然是拒绝。

## 03 资源与动作：粒度能细到什么程度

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

几个关键细节：

- **对象格式是 `<project>/<name>`。** 例如 `p, role:reader, applications, get, team-a/*, allow`。`applicationsets` 里的 `<project>` 指的是它有权创建 Application 的项目。
- **ApplicationSet 不支持 sync。** 实测写 `applicationsets sync` 会报 `'sync' is not a valid action for applicationsets`；`get/create/update/delete` 才有效。
- **Application 支持细粒度子资源动作。** 格式是 `<action>/<group>/<kind>/<ns>/<name>`，例如只允许删 Pod：

```csv
p, role:pod-deleter, applications, delete/*/Pod/*/*, team-a/guestbook-dev, allow
p, role:updater, applications, update/*, team-a/guestbook-dev, allow
p, role:action-user, applications, action//Pod/maintenance-off, team-a/*, allow
p, role:override-user, applications, override, team-a/guestbook-dev, allow
```

- 实测只给 `delete/*/Pod/*/*` 时，删除 Pod 的权限判定是 Yes，删除 Application 本身是 No。
- `logs get` 控制看日志，`exec create` 控制进入容器，`extensions invoke` 控制调用扩展。
- `override` 允许用本地 manifest 或不同 revision 做 override sync，属于高风险权限。

## 04 策略评估：default、deny、匹配模式与拼接

### `policy.default` 的边界

`policy.default` 给所有已认证用户兜底权限，并且先于用户策略评估。一个实测结论很值得记住：

```text
policy.default: role:readonly
p, default-user, applications, get, team-a/guestbook-dev, deny
```

即使给某个用户显式写了 deny，只要查询命中默认 `role:readonly` 的 allow，结果仍然是 Yes。**默认角色给的权限不能用 deny 收回。**

所以生产上不要粗暴地把 `policy.default` 设成 `role:readonly`，而是定义一个最小权限的默认角色，再按需给用户加角色。

另外，`role:no-access` 不是内置角色，只是大家习惯用的名字。实测如果 `policy.default: role:no-access`，同时又在 `policy.csv` 里定义了 `p, role:no-access, projects, get, team-a, allow`，默认用户就真的能得到这个权限。使用这个名字时，不要再给它写策略。

### glob 与 regex

`policy.matchMode` 默认是 `glob`，也可以切到 `regex`。glob 模式下斜杠 `/` 不是分隔符，`*` 可以匹配整段字符串。

| 模式 | 策略 object | 请求 object | 结果 |
|------|-------------|-------------|------|
| `glob` | `team-*/guestbook-*` | `team-a/guestbook-dev` | Yes |
| `glob` | `team-[ab]/.*` | `team-a/guestbook-dev` | No |
| `regex` | `team-[ab]/.*` | `team-a/guestbook-dev` | Yes |

### 策略拼接

`argocd-rbac-cm` 里除了主 `policy.csv`，还可以加任意 `policy.<name>.csv` key。Argo CD 会按 key 名排序，把内容拼接到主策略后面。实测只加一个 `policy.lab.csv`，不改原有 `policy.csv`，新角色和绑定就生效了。

## 05 本地用户：从声明到 Token 的完整生命周期

### 本地用户是什么

Argo CD 只有一个内置用户 `admin`（superuser）。本地账号适合小团队和自动化 API 账号，但没有 groups、登录历史等高级能力；需要组映射还是用 SSO 更合适。本地用户名最长 32 个字符。

### 第一步：在 `argocd-cm` 声明账号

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

两个能力：

| 能力 | 作用 | 没开启时 |
|------|------|---------|
| `login` | 允许 CLI / UI 登录 | 报 `Account ... does not have login capability` |
| `apiKey` | 允许生成 API Token | 报 `account ... does not have apiKey capability` |

实测对比：

| 配置 | `account list` 显示 | 能否生成 Token |
|------|--------------------|----------------|
| `accounts.rbac-viewer: "apiKey, login"` | `apiKey, login` | 可以 |
| `accounts.rbac-api: "api, login"` | `login` | 失败：`does not have apiKey capability` |

另外，能力要写在 `accounts.<name>` 的值里，不是 `accounts.<name>.capabilities`。

### 第二步：用 CLI 管理密码和 Token

v3.5.6 的 `argocd account` 子命令里没有 `create`。创建账号靠改 `argocd-cm`，CLI 负责后续管理：

| 命令 | 作用 |
|------|------|
| `argocd account list` | 列出账号 |
| `argocd account get --account <name> -o yaml` | 查看能力、启用状态、Token 元数据 |
| `argocd account get-user-info` | 查看当前登录身份 |
| `argocd account update-password` | 修改密码；带 `--account` 可改其他本地账号密码 |
| `argocd account generate-token --account <name> --expires-in 1h --id <id>` | 生成 API Token |
| `argocd account delete-token --account <name> <id>` | 删除 Token |
| `argocd account bcrypt` | 生成 bcrypt hash（手工写 Secret 时用） |
| `argocd account can-i <action> <resource> <object>` | 检查当前用户是否有权限 |

完整流程：

```bash
# 1. 声明账号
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

# 4. 生成 Token
argocd account generate-token --account rbac-viewer --expires-in 1h --id lab-1
argocd account get --account rbac-viewer -o yaml
```

`argocd account update-password` 会在 `argocd-secret` 里写 `accounts.<name>.password`、`passwordMtime` 和 `tokens`。新账号声明后、设置密码前无法登录。

生成 Token 后会返回一长串 token 字符串，`account get` 能看到 `id`、`issuedAt`、`expiresAt`；删除 Token 后再拿旧 Token 调 API，会返回 `Logged In: false`。

### 禁用、删除与安全建议

```bash
# 禁用
kubectl -n argocd patch cm argocd-cm --type merge \
  -p '{"data":{"accounts.rbac-disabled.enabled":"false"}}'

# 删除账号声明
kubectl -n argocd patch cm argocd-cm --type json \
  -p '[{"op":"remove","path":"/data/accounts.rbac-direct"}]'
```

实测禁用后登录报 `Account rbac-disabled is disabled`；删除 `argocd-cm` 声明后账号从列表消失、登录失败，建议同步删掉 `argocd-secret` 里对应的 `accounts.<name>.password` 等 key。

安全上还有几点：

- 有本地账号后建议设置 `admin.enabled: "false"` 关闭内置 admin。
- 同时开启 SSO 时，不要用 `g, <local-user>, role:...` 绑定本地用户，直接用 `p, <local-user>, ...`，避免某个 SSO 用户的 scope 恰好与本地用户名相同造成权限串号。
- 不要把整个 `argocd-secret` 覆盖掉，里面有 admin 密码、`server.secretkey` 和 TLS 证书。

## 06 实测：权限矩阵里最容易踩的几个点

实验里创建了临时本地账号和临时策略，用真实登录和 Token 调用 API，结果如下：

| 账号 / 策略 | `app list` | `app get` | `app sync --dry-run` | `appset` | `proj get team-a` | `account list` |
|------------|-----------|----------|--------------------|----------|-------------------|---------------|
| `rbac-viewer`：app/appset/project 只读 team-a | 只见 team-a 两个应用 | 成功 | 拒绝 | list/get 均可 | 成功 | 只见自己 |
| `rbac-direct`：直接 `p` 授权单个 app | 只见 `guestbook-dev` | 拒绝 | 拒绝 | 拒绝 | 拒绝 | 只见自己 |
| `rbac-syncer`：sync team-a/* + 继承 reader | — | 拒绝 | team-a 成功、team-b 拒绝 | — | 拒绝 | — |
| `rbac-acct`：`accounts get *` | 空列表 | — | — | — | — | 看到全部账号 |
| `rbac-disabled`：`enabled: "false"` | 登录失败 | — | — | — | — | — |

几个结论：

- **`argocd app get` 不只需要 applications 的 get。** `rbac-direct` 虽然有 `applications get team-a/guestbook-dev`，但缺少 `projects get team-a`，`app get` 仍报 `PermissionDenied desc = permission denied: projects, get, team-a`。要给用户完整查看应用详情，记得同时授予 project 的 get。
- **`app sync --dry-run` 和 `app get` 的权限要求不同。** `rbac-syncer` 没有 project get 也能 dry-run team-a，但 `app get` 被拒绝。
- **`account list` 受 `accounts get` 影响。** 没有该权限的普通用户只看到自己的账号；有 `accounts get *` 的账号能看到全部账号。
- **ApplicationSet 按 template project 归属。** 给 `applicationsets get team-a/*` 可以访问 `guestbook-envs`（template project=team-a），访问 team-b 为 No。

还有一个工具层面的小坑：`argocd admin settings rbac validate` 只检查语法，不检查动作和资源名。实测把 `applicationsets sync` 和 `accounts create` 写进策略，`validate` 仍显示 `Policy is valid.`，但用 `rbac can` 或真实登录时会失败。另外 `rbac can` 的严格模式对 `accounts get` 会报 `'get' is not a valid action for accounts`，加 `--strict=false` 才返回 Yes；真实服务器上的 `account list` 和 `account can-i` 是支持 `accounts get` 的。

## 07 常见坑速查

| 现象 | 原因 | 处理 |
|------|------|------|
| `invalid user policy: policy syntax error` | 写了 `u, ...` 或字段不足 | 用 `g, <user/group>, role:<role>` |
| `user defined roles not found in policies: reader` | 角色缺少 `role:` 前缀或没定义 | 写 `role:reader` 并补 `p, role:reader, ...` |
| 校验通过但用户仍没权限 | `validate` 只查语法；资源/动作/对象不匹配 | 用 `rbac can` 或真实 `account can-i` 验证 |
| 找不到 `argocd account create` | v3.5.6 没有这个命令 | 先 patch `argocd-cm`，再 `update-password` / `generate-token` |
| `does not have apiKey capability` | 账号能力写成了 `api` | 改成 `accounts.<name>: "apiKey, login"` |
| 普通用户 `account list` 只看到自己 | 缺少 `accounts get` | 给角色补 `p, role:..., accounts, get, *, allow` |
| `argocd app get` 报 `projects, get, <project>` 被拒 | 只授予了 applications get | 补 `p, role:..., projects, get, <project>, allow` |
| 给 SSO 组直接写 `p` 不生效 | 没有先用 `g` 绑定角色 | 先 `g, group, role:...`，再把 `p` 写给角色 |
| 默认角色是 `role:readonly`，deny 收不回权限 | 默认策略先评估，allow 不能被 deny 覆盖 | 改为最小自定义默认角色；`role:no-access` 不要定义同名策略 |
| 本地用户和 SSO 组同名导致权限串号 | 本地用户用 `g` 绑角色 | 本地用户直接写 `p, <username>, ...` |

## 08 收个尾

Argo CD 的 RBAC 可以浓缩成几句话：

- **规则只有 `p` 和 `g`**：`g` 把人或组绑到带 `role:` 前缀的角色，`p` 按资源、动作、对象授权，没有 `u`。
- **粒度比很多人想得更细**：Application、ApplicationSet、Project、Cluster、Repository、Logs、Exec、Extensions 都有各自的动作；Application 还能细到 `delete/*/Pod/*/*`。
- **`deny` 很硬，但默认角色更硬**：`policy.default` 的 allow 不能靠 deny 收回，默认策略要最小化。
- **本地用户是声明式 + CLI 管理**：先写 `accounts.<name>: apiKey, login`，再用 `argocd account update-password`、`generate-token`、`delete-token` 管理密码和 Token；CLI 本身没有 `account create`。
- **权限验证不要只看 validate**：语法通过不代表动作合法，最终要用 `rbac can` 或真实账号的 `account can-i` 和 API 调用确认。

---

> 我是 {{作者名}},{{一句话简介}}。如果你觉得今天这篇有收获,欢迎**点赞、在看、转发**三连,我们下篇见。
