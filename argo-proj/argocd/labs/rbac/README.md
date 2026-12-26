# RBAC 与本地用户实验清单

配套文档:[15-RBAC配置与本地用户](../../15-RBAC配置与本地用户.md)。

这个 lab 用临时本地账号验证:

- `argocd-cm` 里 `accounts.<name>` 的声明和能力名(`apiKey, login`);
- `argocd account update-password` / `generate-token` / `delete-token` / `account get` 生命周期;
- `argocd-rbac-cm` 的 `p` / `g` / `policy.default` / `policy.<name>.csv` 规则;
- Application、ApplicationSet、Project、Accounts 等资源粒度的权限判定。

> 本地实验只创建临时账号;密码请用参数或环境变量传入,不要写进仓库。实验完成后按最后一节清理。

## 文件

| 文件 | 作用 |
|------|------|
| `local-users-cm-patch.yaml` | 在 `argocd-cm` 声明临时本地账号与能力 |
| `rbac-lab-policy.yaml` | 以 `policy.lab.csv` 额外 key 注入临时角色与绑定 |

## 1. 创建本地账号

```bash
kubectl -n argocd patch cm argocd-cm --type merge \
  --patch-file local-users-cm-patch.yaml
sleep 2
argocd account list
```

预期看到 `rbac-viewer` 等账号的 `CAPABILITIES` 为 `apiKey, login`;`rbac-api` 只有 `login`。

给临时账号设置密码(以当前 admin 登录的 `argocd` CLI 为例):

```bash
ADMIN_PW=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d)

for acct in rbac-viewer rbac-syncer rbac-acct rbac-direct rbac-api rbac-disabled; do
  argocd account update-password \
    --account "$acct" \
    --current-password "$ADMIN_PW" \
    --new-password '<lab-password>'
done
```

`argocd account update-password` 会写 `argocd-secret` 里的 `accounts.<name>.password`、
`accounts.<name>.passwordMtime` 和 `accounts.<name>.tokens`。新账号声明后、设置密码前无法登录。

## 2. 应用临时 RBAC

```bash
kubectl -n argocd patch cm argocd-rbac-cm --type merge \
  --patch-file rbac-lab-policy.yaml
argocd admin settings rbac validate --namespace argocd
```

`policy.lab.csv` 会拼接到 `policy.csv` 后面。离线检查也可以用:
`argocd admin settings rbac can <subject> <action> <resource> <object> --namespace argocd`。

## 3. 验证本地账号与 token

```bash
# 用本地账号登录（各用独立 --config，避免覆盖 admin context）
argocd --config /tmp/rbac-viewer.yaml login localhost:8080 \
  --username rbac-viewer --password '<lab-password>' --insecure
argocd --config /tmp/rbac-viewer.yaml account get-user-info
argocd --config /tmp/rbac-viewer.yaml app list

# 生成/查看/删除 API token
argocd account generate-token --account rbac-viewer --expires-in 1h --id lab-1
argocd account get --account rbac-viewer -o yaml
argocd account delete-token --account rbac-viewer lab-1

# api 能力的账号不能生成 token
argocd account generate-token --account rbac-api
# 预期报错: account 'rbac-api' does not have apiKey capability
```

取 token 后可直接调 API:

```bash
TOKEN=$(argocd account generate-token --account rbac-viewer --id lab-2)
argocd --server localhost:8080 --insecure --auth-token "$TOKEN" app list
```

验证权限矩阵(需要先启动 `kubectl -n argocd port-forward svc/argocd-server 8080:443`):

```bash
# rbac-viewer: 只读 team-a applications / applicationsets / project
argocd --config /tmp/rbac-viewer.yaml app list
argocd --config /tmp/rbac-viewer.yaml app get guestbook-dev
argocd --config /tmp/rbac-viewer.yaml app get guestbook-team-b-dev
argocd --config /tmp/rbac-viewer.yaml app sync guestbook-dev --dry-run
argocd --config /tmp/rbac-viewer.yaml appset list -o json
argocd --config /tmp/rbac-viewer.yaml proj get team-a
argocd --config /tmp/rbac-viewer.yaml account list

# rbac-direct: 直接 p 授权给单个 application
argocd --config /tmp/rbac-direct.yaml app list

# rbac-syncer: sync team-a/*;app get 还需要 projects get
argocd --config /tmp/rbac-syncer.yaml app sync guestbook-dev --dry-run
argocd --config /tmp/rbac-syncer.yaml app sync guestbook-team-b-dev --dry-run

# rbac-acct: 有 accounts get 权限
argocd --config /tmp/rbac-acct.yaml account list
argocd --config /tmp/rbac-acct.yaml account get --account rbac-viewer
```

## 4. 禁用 / 改密 / 删除

```bash
# 禁用账号
kubectl -n argocd patch cm argocd-cm --type merge \
  -p '{"data":{"accounts.rbac-disabled.enabled":"false"}}'

# 当前用户改密
argocd --config /tmp/rbac-viewer.yaml account update-password \
  --current-password '<old>' --new-password '<new>'

# 删除账号（先删 ConfigMap 声明，再删 Secret 里的密码和 token）
kubectl -n argocd patch cm argocd-cm --type json \
  -p '[{"op":"remove","path":"/data/accounts.rbac-direct"}]'
kubectl -n argocd patch secret argocd-secret --type json \
  -p '[{"op":"remove","path":"/data/accounts.rbac-direct.password"}]'
```

## 5. 清理

```bash
# 按实验前备份恢复 argocd-cm / argocd-rbac-cm（或手工删除 accounts.rbac-* 与 policy.lab.csv）
# 删除 argocd-secret 里残留的 accounts.rbac-* 键
kubectl -n argocd get secret argocd-secret -o go-template='{{range $k,$v := .data}}{{$k}}{{"\n"}}{{end}}' | grep '^accounts\.rbac-'
```

不要直接删除整个 `argocd-secret`,本地 admin 密码、server.secretkey 和 TLS 证书都在里面。
