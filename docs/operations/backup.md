# 备份与恢复 (PostgreSQL 17 / 18 / 19)

## 加密 S3 备份与 Vault KV 密钥分离（推荐）

生产环境推荐使用基于 `age` 非对称公钥加密的流式备份方案，备份任务仅持有公钥（无法解密），解密私钥独立托管在 Vault KV 私有路径并仅限应急恢复角色按需拉取：

- 架构、Vault KV 路径、策略 HCL、密钥轮换 SOP 与 PG 17/18/19 跨大版本注意事项：
  [`docs/operations/encrypted-s3-backup-vault.md`](encrypted-s3-backup-vault.md)
- 加密备份脚本：[`scripts/backup/backup-s3-encrypted.sh`](../../scripts/backup/backup-s3-encrypted.sh)
- 校验与恢复脚本：[`scripts/backup/restore-s3-encrypted.sh`](../../scripts/backup/restore-s3-encrypted.sh)
- Kubernetes `ExternalSecret` + 非 root `CronJob` 示例：[`scripts/backup/k8s-cronjob-encrypted-backup.example.yaml`](../../scripts/backup/k8s-cronjob-encrypted-backup.example.yaml)

## 主机一键定时备份与演练

参见仓库根目录 `README.md` 中的 [`scripts/setup-pg-backup.sh`](../../scripts/setup-pg-backup.sh) 与 [`scripts/restore-drill.sh`](../../scripts/restore-drill.sh)。

## Docker Compose 手动备份

```bash
# 备份（PG17/18/19 跨版本迁移请使用目标大版本的 pg_dump / pg_dumpall）
PGOPTIONS="-c statement_timeout=0" pg_dump -h 127.0.0.1 -U postgres -d postgres -Fc > backup.dump

# 恢复
PGOPTIONS="-c statement_timeout=0" pg_restore -h 127.0.0.1 -U postgres -d postgres --clean --if-exists backup.dump
```

如使用 stunnel 客户端，请连接 `127.0.0.1:15432`。

## 注意

- 备份策略应结合业务 SLA 设置频率、保留周期及定期 `--verify-only` / 隔离容器恢复演练。
- PG 18 / PG 19 使用 `/var/lib/postgresql/<major>/docker` 数据目录布局且要求 `SCRAM-SHA-256` 认证，跨大版本恢复请使用全新 PVC 与目标大版本客户端工具。
