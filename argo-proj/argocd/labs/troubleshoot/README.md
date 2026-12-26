# 排障手册实验清单

配套文档:[12-排障手册](../../12-排障手册.md) 第五节。

| 文件 | 复现的现象 | 预期观察 |
|------|-----------|---------|
| `application-bad-path.yaml` | `ComparisonError` | condition 报 `does-not-exist: app path does not exist`;改回 `guestbook` 后 condition 消失 |
| `application-invalid-spec.yaml` | `InvalidSpecError` | `team-a` 项目不允许部署到 `team-b-dev` |
| `application-bad-image.yaml` | `Degraded` | Pod `ErrImagePull` / `ImagePullBackOff`,events 报镜像不存在 |
| `application-stuck-hook.yaml` | sync 卡在 PreSync hook | `operationState.phase=Running`,Job/Pod 仍在 Running |

后两个用例的源清单放在 Gitea `renovate/iac-lab` 仓库的 `troubleshoot/` 下,本地镜像目录在
`gitea-src/`。

## 使用

```bash
kubectl apply -f application-bad-path.yaml -f application-invalid-spec.yaml
argocd app get troubleshoot-bad-path
kubectl -n argocd get appproject team-a -o jsonpath='{.spec.destinations}'

kubectl apply -f application-bad-image.yaml
argocd app sync troubleshoot-bad-image
kubectl -n troubleshoot-bad-image describe pod bad-image

kubectl apply -f application-stuck-hook.yaml
argocd app sync troubleshoot-stuck-hook --async
kubectl -n argocd get app troubleshoot-stuck-hook -o jsonpath='{.status.operationState.phase}{"\n"}'
kubectl -n troubleshoot-stuck-hook get jobs,pods
```

## 清理

```bash
kubectl -n argocd delete application troubleshoot-bad-path troubleshoot-invalid-spec \
  troubleshoot-bad-image troubleshoot-stuck-hook --ignore-not-found
kubectl delete namespace troubleshoot-bad-path troubleshoot-bad-image troubleshoot-stuck-hook --ignore-not-found
```
