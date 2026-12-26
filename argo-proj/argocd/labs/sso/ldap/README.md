# LDAP SSO 本地实验(ldap-lab)

配套文档:[07-SSO与Dex](../../../07-SSO与Dex.md) 6.5 和 [08-多租户RBAC](../../../08-多租户RBAC.md) 5.3。

用 `glauth/glauth` 在集群里起一个最小 LDAP 服务,验证 Dex LDAP connector、Argo CD SSO 登录、
以及 `argo-viewer` 组的只读 RBAC 映射。

> 本地实验账号:
> - `alice` → `argo-admin`
> - `bob` → `argo-viewer`
> - `serviceuser` → 搜索绑定账号
>
> `glauth.yaml` 里的 `passsha256` 是实验时临时测试密码的 SHA-256;文档不保存明文密码。
> 复现时请自行设密码并用 `printf '%s' '<password>' | shasum -a 256` 生成哈希替换。

## 文件

| 文件 | 作用 |
|------|------|
| `glauth.yaml` | Namespace、ConfigMap、Deployment、Service,启动 GLAUTH 监听 `3893` |
| `argocd-cm-ldap-patch.yaml` | 要合并进 `argocd-cm` 的 `dex.config` 的 LDAP connector 示例 |
| `rbac-ldap-bindings.csv` | 要追加到 `argocd-rbac-cm` 的 `policy.csv` 的组映射两行 |

## 1. 启动 GLAUTH

镜像需要先进入 kind 节点:

```bash
docker save glauth/glauth:latest | \
  docker exec -i argocd-control-plane ctr -n k8s.io images import -
kubectl apply -f glauth.yaml
kubectl -n ldap-lab rollout status deploy/glauth --timeout=60s
```

可用 `kubectl -n ldap-lab port-forward svc/glauth 3893:3893` 配合 `ldapsearch` 检查目录:

```bash
ldapsearch -x -H ldap://127.0.0.1:3893 \
  -D 'cn=serviceuser,ou=svcaccts,ou=users,dc=example,dc=org' -w '<serviceuser-password>' \
  -b 'ou=users,dc=example,dc=org' '(objectClass=posixGroup)' cn memberUid
```

## 2. 配置 Dex 和 RBAC

把 `bindPW` 写入 `argocd-secret`:

```bash
kubectl -n argocd patch secret argocd-secret --type merge \
  -p '{"stringData":{"dex.ldap.bindPW":"<serviceuser-password>"}}'
```

把 `argocd-cm-ldap-patch.yaml` 中的 ldap connector **合并**进现有 `argocd-cm` 的
`data.dex.config`(已有 GitHub connector 时不要整段覆盖,保留 `connectors` 列表里的两份配置)。
Dex 重载后日志应出现:

```text
config connector connector_id=github
config connector connector_id=ldap
```

再把 `rbac-ldap-bindings.csv` 的两行追加到 `argocd-rbac-cm` 的 `data.policy.csv`:

```csv
g, argo-admin, role:admin
g, argo-viewer, role:tenant-a-viewer
```

## 3. 验证

启动 port-forward:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

获取 Dex 登录页里的 LDAP 链接并提交账号密码后,Argo CD 回调会设置 `argocd.token` cookie。
可以像本次实测一样用 curl 模拟浏览器流程,然后调用 API:

```bash
argocd --auth-token <alice-token> account get-user-info
argocd --auth-token <bob-token> app list
```

预期:

- `alice` 的 `Groups: argo-admin`,能列出全部 Application 并调用 `argocd account list`;
- `bob` 的 `Groups: argo-viewer`,只能看到 team-a 的 `guestbook-dev` / `guestbook-prod`,
  `app sync --dry-run` 和访问 team-b 应用都会 `PermissionDenied`;
- `argocd-dex-server` 日志出现 `login successful ... groups=["argo-admin"]` 或
  `groups=["argo-viewer"]`;
- 错误密码返回 401,Dex 日志出现 `invalid password for user`。

## 4. 清理

```bash
# 按备份恢复 argocd-cm / argocd-secret / argocd-rbac-cm 的原有内容
# 或至少删除 dex.ldap.bindPW、ldap connector 和追加的两行 RBAC
kubectl delete namespace ldap-lab
```

> 不要直接删除 `argocd-secret`:本地 admin 密码和 TLS 证书都在这个 Secret 里;应按备份恢复或
> 只删 `dex.ldap.bindPW` 这个键。
