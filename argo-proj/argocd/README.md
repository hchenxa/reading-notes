# Argo CD 学习笔记

> 本目录是 [argo-proj](../README.md) 下的 Argo CD 子项目。
> 系列定位:从 GitOps 心智模型到生产落地,面向有 Kubernetes 基础、准备把 Argo CD 用到真实交付的工程师。
> 一套按序号读的 Argo CD 笔记:**00 讲概念与架构,01 讲环境、资源、YAML 和验证**,
> 02-05 再按同步机制、清单来源、多租户、生产化展开;12 是排障手册。
>
> - 版本基线:**Argo CD v3.5.6**(2026-10 当前 stable;v3.6 还在 RC,这周不跟)
> - 环境基线:macOS + colima(4 vCPU / 6 GiB)+ kind
> - 已实测:01 的安装与 `team-a` + ApplicationSet 验证、07 的 GitHub org/team SSO、08 的本地多租户 RBAC 与 LDAP SSO viewer 验证
> - 部分实测:02 的同步实验、03 的 Helm / 多源、04 的多集群与 AppProject、05 的监控与导出、06 的 CMP / OCI / Helm 仓库 / tofu-controller、07 / 08 / 09、10 的仓库拆分演练、11、12 的排障路径、13 的 ApplicationSet 实验、14 的通知与同步窗口、15 的 RBAC 规则与本地账号生命周期
> - 未实测:00、16

## 一、文件索引

| 文件 | 内容 | 状态 |
|------|------|------|
| [00-概念与架构](00-概念与架构.md) | GitOps、desired / live / reconcile、组件、对象模型、状态机、v3 差异 | 未实测 |
| [01-环境搭建与首个应用](01-环境搭建与首个应用.md) | kind / colima、安装、部署的资源清单、YAML、验证测试 | 已实测 |
| [02-同步机制](02-同步机制.md) | 状态机、漂移、auto-sync / selfHeal / prune、diff、waves / hooks | 部分实测(2026-12-26) |
| [03-清单来源与ApplicationSet](03-清单来源与ApplicationSet.md) | Helm、Kustomize、多源、ApplicationSet | 部分实测(2026-12-26) |
| [04-多集群与多租户](04-多集群与多租户.md) | Cluster Secret、AppProject、RBAC / SSO 摘要 | 部分实测(2026-12-26) |
| [05-生产化](05-生产化.md) | HA、通知、监控、备份、升级、安全清单 | 部分实测(2026-12-26) |
| [06-源类型全解与扩展](06-源类型全解与扩展.md) | Directory/Helm/Kustomize/OCI、CMP 扩展框架、Terraform/Pulumi/Ansible 的接入 | 部分实测(2026-12-26;CMP/OCI/Helm 仓库/tofu-controller 已实测) |
| [07-SSO与Dex](07-SSO与Dex.md) | Dex 原理、GitHub / LDAP 连接器、RBAC、本地 kind 实验 | 部分实测(GitHub org/team 与 LDAP 已实测) |
| [08-多租户RBAC](08-多租户RBAC.md) | AppProject 硬隔离、全局 RBAC、project roles、租户权限实验 | 部分实测(本地用户与 LDAP SSO viewer 已实测;GitHub 第二账号未测) |
| [09-CLI验证手册](09-CLI验证手册.md) | SSO / RBAC / project role / Application 的 CLI 验证命令 | 部分实测(核心命令已实测) |
| [10-仓库组织与生产布局](10-仓库组织与生产布局.md) | 应用仓 / 配置仓拆分、chart 制品、values 布放与环境晋级 | 部分实测(2026-12-26) |
| [11-ApplicationSet跨仓库删除排障](11-ApplicationSet跨仓库删除排障.md) | matrix 多仓库 generator 下,cluster 仓删/加 values.yaml 后 Application 不增删的排障记录 | 部分实测(2026-12-26) |
| [12-排障手册](12-排障手册.md) | 排障顺序、故障速查表、验证清单(从 05 拆出) | 部分实测(2026-12-26;4 条路径已实测) |
| [13-ApplicationSet生成器与渐进同步](13-ApplicationSet生成器与渐进同步.md) | Generator 参数速查、Git directories / Matrix、RollingSync 渐进同步 | 部分实测(2026-12-26) |
| [14-通知同步窗口与生产巡检](14-通知同步窗口与生产巡检.md) | 通知 webhook、AppProject 同步窗口、生产巡检清单 | 部分实测(2026-12-26) |
| [15-RBAC配置与本地用户](15-RBAC配置与本地用户.md) | 全局 RBAC 语法、资源/动作矩阵、本地账号声明与 CLI/token 生命周期、权限测试结论 | 部分实测(2026-12-26) |
| [16-GitOps-Secret管理](16-GitOps-Secret管理.md) | 应用 Secret 的 GitOps 方案:ESO、Sealed Secrets、SOPS、外部预创建与运行时注入 | 未实测(2027-01-02) |

**推荐顺序:00 → 01 → 02 → 03 → 04 → 05;排障查 12;06-11、13-16 按需查阅。** 06 是源类型扩展篇,07 是 SSO 专题,
08 是多租户 RBAC 实验,09 是 CLI 验证手册,10 是生产仓库布局,11 是 ApplicationSet 跨仓库删除排障,
13 是 ApplicationSet 生成器与渐进同步,14 是通知与同步窗口,15 是 RBAC 配置与本地用户,16 是 GitOps Secret 管理,按需查阅。

如果只有一天:先读 00 的第一至五节,再跑 01。概念没建立起来之前,不要急着做实验;
否则 `Synced / OutOfSync`、`Healthy / Degraded`、`prune / selfHeal` 很容易混。

## 二、系列大纲

**主线 6 篇(按序)**:

| 篇 | 主题 | 笔记 | 主类型 |
|----|------|------|--------|
| 1 | 概念与架构:五个对象一条链 | [00](00-概念与架构.md) | Explanation |
| 2 | 环境搭建与首个应用 | [01](01-环境搭建与首个应用.md) | Tutorial |
| 3 | 同步机制:状态、漂移、diff、waves、hooks | [02](02-同步机制.md) | Explanation |
| 4 | 清单来源与 ApplicationSet | [03](03-清单来源与ApplicationSet.md) | How-to |
| 5 | 多集群与多租户边界 | [04](04-多集群与多租户.md) | How-to |
| 6 | 生产化与排障 | [05-生产化](05-生产化.md) + [12-排障手册](12-排障手册.md) | Reference + How-to |

**进阶专题(按需查阅)**:

| 序 | 主题 | 笔记 | 主类型 | 状态 |
|----|------|------|--------|------|
| 7 | 源类型全解与扩展 | [06](06-源类型全解与扩展.md) | Reference | 部分实测 |
| 8 | SSO 与 Dex | [07](07-SSO与Dex.md) | How-to | 部分实测 |
| 9 | 多租户 RBAC | [08](08-多租户RBAC.md) | How-to | 部分实测 |
| 10 | CLI 验证手册 | [09](09-CLI验证手册.md) | Reference | 部分实测 |
| 11 | 仓库组织与生产布局 | [10](10-仓库组织与生产布局.md) | How-to | 部分实测 |
| 12 | ApplicationSet 跨仓库删除排障 | [11](11-ApplicationSet跨仓库删除排障.md) | Case study | 部分实测 |
| 13 | ApplicationSet 生成器与渐进同步 | [13](13-ApplicationSet生成器与渐进同步.md) | Reference | 部分实测 |
| 14 | 通知、同步窗口与生产巡检 | [14](14-通知同步窗口与生产巡检.md) | How-to | 部分实测 |
| 15 | RBAC 配置与本地用户 | [15](15-RBAC配置与本地用户.md) | Reference | 部分实测 |
| 16 | GitOps Secret 管理 | [16](16-GitOps-Secret管理.md) | Reference | 未实测 |

> **编号说明**:排障手册从 05 拆出后编号为 12;原计划的 ApplicationSet 生成器与通知专题顺延为 13、14,
> 现 13、14 均已完成。推进顺序是"先笔记、后文章":先把笔记按规范补实并完成实测,再从已实测笔记改编公众号文章。
> 范围只做深 Argo CD;Argo Workflows 见 [../argo-workflow/](../argo-workflow/),Rollouts / Events 暂不启动。

## 三、七天路线

| Day | 主题 | 读 / 做 |
|-----|------|--------|
| 1 | 概念 + 环境 + 第一个应用 | 00 + 01 |
| 2 | Application 生命周期与状态机 | 02 前半 |
| 3 | 同步引擎:diff / waves / hooks | 02 后半 |
| 4 | Helm / Kustomize / 多源 + ApplicationSet | 03 |
| 5 | 多集群 + AppProject / RBAC / SSO | 04 |
| 6 | 生产化:HA / 通知 / 监控 / 备份 / 升级 | 05 |
| 7 | 排障 + capstone + 自测 | 12 + 本 README 第四节 |

### 时间预算

| 时间 | 建议投入 | 说明 |
|------|---------|------|
| Day 1-2 | 每天 1.5 - 2 小时 | 概念 + 安装 + 状态机,先把主线跑通 |
| Day 3-4 | 每天 3 - 4 小时 | 同步引擎和清单来源,实验最多 |
| Day 5-6 | 每天 1.5 小时 | 多租户和生产化,读 + 小实验 |
| Day 7 | 2 - 3 小时 | 排障表 + capstone 复盘 |
| 合计 | **14 - 18 小时** | 只有 8 小时:00 + 01 + 02 必做,其余只读 |

## 四、Capstone 与自测

### 4.1 Capstone:一周综合演练

在一个 Git 仓库里完成:

1. 一个 Helm chart + dev / prod 两套 values。
2. 一个 ApplicationSet 生成两个环境的 Application。
3. 一个 AppProject 限制团队只能部署到 `team-a-*`。
4. 一个 PreSync Job 做"迁移",一个 PostSync Job 做"冒烟检查"。
5. 对 HPA 管理的 `replicas` 做 `ignoreDifferences`。
6. 一条 sync 失败通知。
7. 一个 sync window,晚上禁止自动同步,但保留手动应急。

然后故意制造故障并恢复:

- 把镜像 tag 改成不存在的 → `Degraded`,从 Git 修回。
- 把 repo 地址改错 → `ComparisonError`,修回。
- 让 PreSync Job 失败 → sync 卡住,修好 Job 再继续。
- 删除 Application,分别验证有 / 无 finalizer 的行为。

最后写一页 runbook:**这个系统怎么部署、怎么回滚、出问题先看哪。**

### 4.2 自测 20 题

1. Argo CD 的七个核心组件分别负责什么?
2. 为什么 repo-server 要独立存在,而不是让 controller 直接 clone Git?
3. 一次 reconcile 的触发条件有哪些?
4. `refresh` 和 `hard refresh` 的区别?
5. `Synced` 和 `Healthy` 分别代表什么?
6. 举出 `Synced + Degraded` 和 `OutOfSync + Healthy` 各一个场景。
7. auto-sync、selfHeal、prune 分别响应什么?
8. prune 怎么判断一个资源属于哪个 Application?
9. 为什么删除 Git 里的文件不一定会删除集群资源?
10. Argo CD 执行 Helm chart 时,`helm list` 能看到 release 吗?为什么?
11. 多源 Application 解决什么问题?
12. ApplicationSet 和 app-of-apps 的差别?
13. 怎么把一个外部集群接进 Argo CD?网络方向是什么?
14. AppProject 能限制哪些东西?
15. project role 和全局 RBAC role 的区别?
16. sync wave 的排序规则?prune 时呢?
17. 哪些情况下 hook 不会执行?
18. CRD 和 CR 同一次 sync,怎么保证顺序?
19. 删掉 Application,资源会不会一起删?由什么决定?
20. Redis 挂了会怎样?为什么它不是事实来源?

### 4.3 一周之后

- 学 Argo Rollouts,把 canary / blue-green 接进 GitOps。
- 学 Argo CD Image Updater 或 3.5 的 Source Hydrator,做镜像自动更新。
- 读 CMP 插件文档,接非 Helm / Kustomize 的渲染器。
- 研究大规模部署:controller 分片、repo-server 缓存、ApplicationSet 的 progressive sync。
- 把生产环境的 Argo CD 做成 bootstrap 仓库:Argo CD 管理自己。

## 五、这套笔记的边界

**一周能做到**:

- 解释 GitOps 的 pull 模型和 Argo CD 的组件分工;
- 从零安装、登录、卸载一套 Argo CD;
- 手写 Application / AppProject / ApplicationSet;
- 用 Helm / Kustomize / 多源仓库交付;
- 接第二个集群,按 project 做多租户;
- 拿出一份 HA / 通知 / 监控 / 备份 / 升级 checklist;
- 遇到常见 `OutOfSync` / `ComparisonError` 能按路径排查。

**这周不深入**:

- Argo Rollouts(渐进式发布)、Argo Events;Argo Workflows 已单独成篇,见 [../argo-workflow/](../argo-workflow/);
- 自定义 CMP 插件开发、Source Hydrator / Impersonation(3.5 的 beta 特性;CMP 原理和最小实验见 [06](06-源类型全解与扩展.md));
- 上万 Application 的规模调优、Argo CD Agent 的拉模式。

## 六、当前实验环境

- `kind-argocd` 单节点集群,Kubernetes v1.36.1;Argo CD v3.5.6,7 个 Pod 全部 Running。
- `team-a` AppProject + `repo-team-a` Repository Secret + `guestbook-envs` ApplicationSet。
- 生成 `guestbook-dev` / `guestbook-prod`,分别部署到 `team-a-dev` / `team-a-prod`,均 `Synced + Healthy`。
- 详细安装、资源清单、YAML 和验证输出见 [01](01-环境搭建与首个应用.md)。
- 2026-11-29 起,同一集群的 `argo` 命名空间运行 Argo Workflows v4.1.7,见 [../argo-workflow/](../argo-workflow/)。
- 2026-12-26 完成阶段 1 结构清理:00-05 补齐元信息与合规代码块,05 拆为 [05-生产化](05-生产化.md) 与
  [12-排障手册](12-排障手册.md),本 README 新增系列大纲。
- 2026-12-26 阶段 2 实测:02 的漂移 / selfHeal / prune / waves / hooks 与 03 的 Helm / 多源实验在集群内
  Gitea 仓库 `renovate/argocd-sync-lab`(源清单在 `labs/sync/`)上完成;04 用声明式 Cluster Secret 接入
  临时第二集群 `argocd-2` 并部署远程应用后清理;05 验证了 controller 指标与 `argocd admin export`;
  实验后已删除临时 Application、集群与 namespace。
- 2026-12-26 阶段 3 起步:06 的 `simple-subst` CMP 端到端已实测(清单在 `labs/sync/cmp/`),
  实验后已删除 Application / namespace 并还原 repo-server sidecar。
- 2026-12-26 阶段 3 继续:14 的通知 webhook 与同步窗口已实测(清单在 `labs/sync/notify/`),
  实验后已删除 `notify-lab` / `window-lab`、AppProject 与 notifications ConfigMap 的 data。
- 2026-12-26 阶段 3 继续:10 的两仓拆分演练已实测(Gitea `renovate/myapp` + `renovate/gitops-config`,
  源清单在 `labs/repo-layout/`);验证了 root app、跨仓多源、chart 版本晋级/回滚、env values 更新与
  AppProject 白名单;实验后已删除 root app / ApplicationSet / namespace / project。
- 2026-12-26 阶段 3 完成:13 的 Git directories / Matrix generator 与 RollingSync 渐进同步已实测
  (清单在 `labs/sync/appset/` 与 Gitea 的 `generators/`、`rolling/`);实验后已删除 ApplicationSet、
  namespace,并移除 `applicationsetcontroller.enable.progressive.syncs` 开关后重启 controller。
- 2026-12-26 阶段 3 继续:11 的跨仓库删除排障已在本机 Gitea 复现(Gitea `renovate/bootstrap` +
  `renovate/cluster-a`,清单在 `labs/cross-repo/`),验证了 refresh annotation、选项 A 的 appset webhook
  refresh 链路与选项 B2 的 repo-server 30s revision cache;实验后已删除 ApplicationSet,并恢复
  `timeout.reconciliation` 与 repo-server args。
- 2026-12-26 阶段 4 扩展实测:07/08 用 `ldap-lab` 里的 GLAUTH 验证 LDAP connector 与第二个 SSO 账号
  (`bob`/`argo-viewer`)的只读映射(清单在 `labs/sso/ldap/`);06 验证了本地 Helm 仓库 + Git values
  多源、ORAS 推送通用 OCI 制品、tofu-controller 最小 Terraform CR + Lua health check(清单在
  `labs/source-types/`);12 验证了 4 条排障路径(清单在 `labs/troubleshoot/`)。实验后恢复 Argo CD
  配置并清理临时 namespace、Application、Flux/tofu 组件与 OCI 仓库 Secret。
- 2026-12-26 RBAC 专项实测:新增 15 与 `labs/rbac/`,验证 `p`/`g` 语法、`policy.default`、glob/regex、
  `policy.<name>.csv`、资源/动作矩阵和本地账号 `apiKey`/`login`、改密、禁用、删除、Token 生命周期;
  实测发现 `u` 规则不合法、`api` 不是 `apiKey`、`argocd app get` 需要 `projects get` 等结论;
  实验后恢复 `argocd-cm`/`argocd-rbac-cm` 并清理临时账号 Secret key。
- 2027-01-02 补充 16-GitOps-Secret管理:对比 ESO、Secrets Store CSI / Vault Agent、Sealed Secrets、
  SOPS 与外部预创建 Secret 的 GitOps 边界和 Argo CD 注意事项;该篇内容基于官方文档整理,尚未实测。

## 七、官方文档地图

| 主题 | 链接 | 什么时候看 |
|------|------|-----------|
| Getting Started | [getting_started](https://argo-cd.readthedocs.io/en/stable/getting_started/) | 01 |
| Architecture | [architecture](https://argo-cd.readthedocs.io/en/stable/operator-manual/architecture/) | 00 |
| Application Specification | [application-specification](https://argo-cd.readthedocs.io/en/stable/user-guide/application-specification/) | 00 / 02 |
| Auto Sync | [auto_sync](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/) | 02 |
| Sync Waves | [sync-waves](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/) | 02 |
| Diffing | [diffing](https://argo-cd.readthedocs.io/en/stable/user-guide/diffing/) | 02 |
| Helm | [helm](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/) | 03 |
| Kustomize | [kustomize](https://argo-cd.readthedocs.io/en/stable/user-guide/kustomize/) | 03 |
| Multiple Sources | [multiple_sources](https://argo-cd.readthedocs.io/en/stable/user-guide/multiple_sources/) | 03 |
| OCI 制品源 | [oci](https://argo-cd.readthedocs.io/en/stable/user-guide/oci/) | 06 |
| Config Management Plugins | [config-management-plugins](https://argo-cd.readthedocs.io/en/stable/operator-manual/config-management-plugins/) | 06 |
| Source Hydrator | [source-hydrator](https://argo-cd.readthedocs.io/en/stable/user-guide/source-hydrator/) | 06 |
| ApplicationSet | [applicationset](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/) | 03 |
| Cluster Management | [cluster-management](https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-management/) | 04 |
| Projects | [projects](https://argo-cd.readthedocs.io/en/stable/user-guide/projects/) | 04 |
| RBAC | [rbac](https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/) | 04 |
| SSO / User Management | [user-management](https://argo-cd.readthedocs.io/en/stable/operator-manual/user-management/) | 04 |
| High Availability | [high_availability](https://argo-cd.readthedocs.io/en/stable/operator-manual/high_availability/) | 05 |
| Notifications | [notifications](https://argo-cd.readthedocs.io/en/stable/operator-manual/notifications/) | 05 |
| Metrics | [metrics](https://argo-cd.readthedocs.io/en/stable/operator-manual/metrics/) | 05 |
| Disaster Recovery | [disaster_recovery](https://argo-cd.readthedocs.io/en/stable/operator-manual/disaster_recovery/) | 05 |
| Upgrade Notes | [upgrading](https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/) | 05 |
| FAQ | [faq](https://argo-cd.readthedocs.io/en/stable/faq/) | 排障 |

> 文档左上角有版本选择器。看 `stable` 就是当前 3.5.x,不要拿 2.x 的博客当准。

## 八、相关

- [Argo 学习笔记总览](../README.md) —— Argo CD / Workflows / Rollouts / Events 的统一入口
- [Argo Workflows 学习笔记](../argo-workflow/) —— 同一个 kind 集群上的工作流实验
- [00-概念与架构](00-概念与架构.md)
- [01-环境搭建与首个应用](01-环境搭建与首个应用.md)
- [公众号文章系列](articles/README.md) —— 从已实测笔记改编的 13 篇公众号文章;排版 HTML 位于 `公众号文章/argocd/`
- [文档写作规范](../../docs/STYLE_GUIDE.md) —— 所有笔记的类型、元信息与章节格式
- [kubernetes/kind](../../kubernetes/kind/) —— kind 集群配置与节点代理修复
- [Knative](../../Knative/) —— 同样在本机 kind 上踩过资源 / 代理 / inotify 的坑
- [Istio](../../Istio/) —— 多集群、Gateway 相关笔记
