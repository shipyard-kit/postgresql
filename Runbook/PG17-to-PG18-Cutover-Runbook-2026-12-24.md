# prod-k3s-v6 PostgreSQL 17.12 → 18.7 最小安全切换 Runbook

> [!IMPORTANT]
> **当前状态**：已完成 **阶段 1（PG 18 镜像确认）** 与 **阶段 2a（本地隔离 PG 17.11 → 18.7 全量 Schema/函数/Exporter 演练）**。**未对线上 `prod-k3s-v6` 做任何写操作或变更。**
> 线上真实备份恢复演练（阶段 2b）与停写窗口逻辑切换（阶段 3）需由具备管理员权限的操作员在确认本 Runbook 后执行。

---

## 1. 阶段 1：PG 18 镜像验证（已完成，无需重建）

`shipyard-kit/postgresql` 的 `CI Pipeline`（Run `51512102968`，commit `9c77d517c930970f662f39b2cf58f260105e2dc4`，`2026-12-24T04:47:54Z`）**已成功构建并推送 PG 18.7 镜像**（5/5 matrix jobs `success`）：

| 字段 | 值 |
|---|---|
| Image Tag | `ghcr.io/shipyard-kit/postgresql:sha-9c77d517c930970f662f39b2cf58f260105e2dc4-pg18` |
| Immutable Digest | `sha256:9d0d0501c63b221f6da5cbb1f67c3a4b69e4cf027a54888796229e30ba67345e` |
| Base Image | `postgres:18-bookworm` (`sha256:d010eedf02d9fddccef1645e12d6ea4154b2b412606e130bc2149740613fcbc0`) |
| PG 版本 | `PG_MAJOR=18`, `PG_VERSION=18.7` |
| 扩展与工具 | `pg_jieba v2.0.1`（含 5 个 UTF-8 词典）、`pgmq v1.13.2`、`pgvector v1.0.0`、`postgresql-contrib-18`（含 `pg_stat_statements`）、`age 1.1.1-1+b3` |
| DBA 矩阵 CI（Run `51512103070`） | **PG 17 ✅ / PG 18 ✅**（PG 19 因 Docker entrypoint `initdb` 就绪竞态报 `database "appdb" does not exist`，不影响 PG 18） |

> [!NOTE]
> `ci-pipeline.yml` 中 PG 18 设置了 `allow_latest: false`，生产固定使用不可变 Digest，不依赖 `latest`。

---

## 2. 阶段 2a：本地隔离 PG 17.11 → PG 18.7 演练结果（已通过）

由于 `auditor` (read-only) 为只读账号，无权读取 `postgresql-backup-data` PVC 或 `pods/exec`，先使用线上 `shipyard-kit/accounts` `main` 最新 Schema（`migration_version: 2026122401`，**已增至 84 张业务表**）与线上完全一致的 `serverParameters` 完成了隔离演练（`PG 17.11` → `pg_dumpall --clean --if-exists | gzip -1` → `PG 18.7`）：

| 验收项 | 结果 | 实测数据 |
|---|---|---|
| 源/目标版本 | ✅ | `PostgreSQL 17.11` → `PostgreSQL 18.7` |
| 业务表数量与列表比对 | ✅ | **84 / 84** 完全一致（`diff -u` 为空） |
| 视图 / 函数 / 触发器 | ✅ | 2 视图 / 52 函数 / 42 触发器 |
| `pg_stat_statements` | ✅ | 自动安装为 `1.12`，728 条统计记录正常 |
| `pgcrypto` / `plpgsql` | ✅ | `1.4` / `1.0` |
| `expire_account_monthly_usage_reset` | ✅ | 存在且含 `audit_logs` 短路判断；空命中耗时 **1.398 ms**，无 Advisory 锁残留（`0`） |
| `pg_stat_checkpointer` PG 18 新列 | ✅ | `num_done` / `slru_written` 正常可读 |
| `dba_diag` + `postgres_exporter_queries.yaml` | ✅ | 6 组自定义查询以 `postgres_exporter` 身份全部通过 |
| 写/读/回滚回归（`public.users`） | ✅ | 含生成列 `email_verified` 与函数调用，回滚后表归零 |
| `pg_dumpall --clean` 恢复错误 | ⚠️ 2 条预期 | `ERROR: current user cannot be dropped` 与 `ERROR: role "postgres" already exists`（因目标实例自带 `postgres` 引导角色） |

---

## 3. 阶段 2b：线上真实备份离机恢复演练（待操作员执行）

> [!WARNING]
> **内存约束**：`prod-k3s-v6` 节点当前仅剩约 `~610Mi` 可用内存（`3.2Gi / 3.8Gi`），**严禁在同节点并行起临时 PG 18 实例做演练**。请把最近一次 `pg_all_databases_*.sql.gz` 拷贝到离机环境或本机执行恢复演练。

```bash
# 1) 由具备管理员 kubeconfig 的操作员导出最新每日备份（不要提交进 Git）
kubectl exec -n postgresql-prod deploy/...  # 或用挂载 postgresql-backup-data 的临时 pod 拷出最新文件
# 目标文件形如: pg_all_databases_YYYYMMDD_HHMMSS.sql.gz

# 2) 在离机/本地 PG 18.7 恢复并校验（过滤 pg_dumpall --clean 的两条预期 bootstrap 角色报错）
gunzip -c pg_all_databases_YYYYMMDD_HHMMSS.sql.gz \
  | sed -E '/^(DROP|CREATE) ROLE (IF EXISTS )?postgres;/d' \
  | /opt/homebrew/opt/postgresql@18/bin/psql -h 127.0.0.1 -p 15438 -U postgres -d postgres -v ON_ERROR_STOP=1

# 3) 记录实际 RTO、表行数对比、扩展版本与业务只读/写入回归
/opt/homebrew/opt/postgresql@18/bin/psql -h 127.0.0.1 -p 15438 -U postgres -d account -c "
  ANALYZE;
  SELECT extname, extversion FROM pg_extension ORDER BY extname;
  SELECT count(*) AS public_tables FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE';
  SELECT count(*) AS active_users FROM public.users;
  SELECT count(*) AS quota_states FROM public.account_quota_states;
  SELECT proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
   WHERE n.nspname='public' AND proname='expire_account_monthly_usage_reset';
"
```

确认通过且记录实际 **RTO**（~1 GB 逻辑库通常 1–5 分钟）后，再预约停写切换窗口。

---

## 4. 阶段 3：停写窗口逻辑切换（最小风险方案）

### 4.1 切换前需冻结的全部写入口（已从线上核对）

| 命名空间 / 工作负载 | 当前副本 | 备注 |
|---|---|---|
| `web-saas-prod/web-saas-accounts-primary` | 1 | Flagger Canary 托管，冻结前先确认无进行中发布 |
| `web-saas-prod/web-saas-billing-primary` | 1 | Flagger Canary 托管 |
| `web-saas-prod/web-saas-xconnect-controller-primary` | 1 | Flagger Canary 托管 |
| `web-saas-prod/cloudflared-pg-tunnel` | 1 | **易漏项**：通过 CF Tunnel 暴露 PG 给 Hyperdrive（`pg-xconnect-prod.svc.plus`） |
| `postgresql-prod/postgresql-daily-backup` (CronJob) | `suspend: false` | 切换前先 `suspend: true`，避免窗口内触发备份 |
| `web-saas-prod/web-saas-task-session-orchestrator` | 0 | 保持为 0 |
| `web-saas-prod/web-saas-xworkmate-profile-bridge` | 0 | 保持为 0 |

### 4.2 原地不覆盖原则（保留 PG 17 PVC 作为回滚兜底）

- **当前 PG 17 PVC**：`data-postgresql-postgresql-0`（`pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962`, `20Gi`, `local-path`）
- **当前 PV 回收策略警告**：实测 `pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962` 的 `persistentVolumeReclaimPolicy` 为 **`Delete`**（虽然 StatefulSet 为 `Retain`，但**直接删 PVC 会立即销毁底层目录** `/data/k3s/storage/<pg17-pv-dir>`）。**切换前必须先改为 `Retain`**：
  ```bash
  kubectl patch pv pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962 \
    -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
  ```
- **备份 PVC**：`postgresql-backup-data`（`pvc-67ea61fa-4853-41c8-834d-89016a1302c8`, `10Gi`, `local-path`）
- **Chart 不可变约束**：`web-saas-postgresql` 的 `StatefulSet/postgresql-postgresql` 使用了 `volumeClaimTemplates`，**不可原地改为 `existingClaim`**；直接改 `image` 会原地挂载旧 PG 17 PVC 并崩溃。
- **推荐蓝绿方案**：保留 `postgresql-postgresql`（PG 17，`replicas: 0`）与原 PVC 不动；新增独立 `PVC/data-postgresql-pg18-0`（`20Gi`, `local-path`, `PV` 创建后同样检查 `Retain`）+ `StatefulSet/postgresql-pg18`（独立标签 `app.kubernetes.io/instance: postgresql-pg18`）；数据导入验证完成后，仅用 **1 条 `postRenderers` 原子切换 `Service/postgresql-postgresql` selector**（`postgresql-postgresql-exporter` 使用 `DATA_SOURCE_URI=postgresql-postgresql:5432/account?sslmode=disable`，会自动跟随切换）。
- **禁止**在 PG 17 数据卷上原地升级大版本。

### 4.3 执行顺序

1. **暂停 Flux 自动化冲突 + 冻结写入**：
   - `kubectl patch cronjob postgresql-daily-backup -n postgresql-prod -p '{"spec":{"suspend":true}}'`
   - 暂停 `web-saas-accounts` / `web-saas-billing` / `web-saas-xconnect-controller` 写入与 `cloudflared-pg-tunnel`（按需记录原 replicas）。
   - 检查 `pg_stat_activity` 确认无业务活跃事务。
2. **最终全量逻辑导出（带校验和）**：
   - 在 PG 17 停写状态下用 `pg_dumpall --clean --if-exists | gzip -1` 导出最终快照 `pg_final_pg17_<ts>.sql.gz` 并记录 `sha256sum`。
   - 建议同时用 `pg_dump -Fc -d account` 留一份自定义格式备份以便并行/严格 `pg_restore`。
3. **停止 PG 17 并保留原卷**：
   - `kubectl scale statefulset postgresql-postgresql -n postgresql-prod --replicas=0`（释放 ~400Mi 内存，避免 OOM）。
   - **不要删除** `pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962`。
4. **通过 GitOps PR 创建 PG 18 蓝绿副本（先 `replicas: 0`，已提交 Draft PR）**：
   - **Draft PR**：`shipyard-platform/gitops#1291`（纯 YAML，**未合并**，合并前不会影响线上）：
     - 新增 `services/prod-k3s-v6/postgresql-prod/postgresql-pg18.yaml`：`PVC/data-postgresql-pg18-0`（`20Gi`, `local-path`）+ 隔离 `Service/postgresql-pg18(-headless)` + `StatefulSet/postgresql-pg18`（**初始 `replicas: 0`，0 MB 内存占用**，镜像 `ghcr.io/shipyard-kit/postgresql:sha-9c77d517c930970f662f39b2cf58f260105e2dc4-pg18@sha256:9d0d0501c63b221f6da5cbb1f67c3a4b69e4cf027a54888796229e30ba67345e`，完全相同的 `serverParameters`、`PGDATA=/var/lib/postgresql/data/pgdata`、Vault Secret 引用、资源限制与探针），标签 `app.kubernetes.io/instance: postgresql-pg18`（导入完成前不接入生产 Service）。
     - 切换时：确认两个 PV 均为 `Retain` → 停写并导出最终快照 → 停 PG 17（`replicas: 0`）→ 启动 `postgresql-pg18`（`replicas: 1`）→ 导入并校验 → 在 `helmrelease.yaml` 用 `postRenderers` 将 `StatefulSet/postgresql-postgresql` 保持 `replicas: 0`，并将 `Service/postgresql-postgresql` 的 selector `app.kubernetes.io/instance` 从 `postgresql` 切换为 `postgresql-pg18`。
     - `services/prod-k3s-v6/postgresql-prod/backup-cronjob.yaml`：同步更新 `postgres-backup` 镜像 Digest，恢复 `suspend: false`。
5. **导入数据 + `ANALYZE` + 基础验证**：
   - 过滤掉 `DROP/CREATE ROLE (IF EXISTS )?postgres;` 后导入 `pg_final_pg17_<ts>.sql.gz`，执行 `ANALYZE;`。
   - 验证：表数（84+ 与源库一致）、核心表行数与源库一致、`pg_stat_statements`（`1.12`）、`expire_account_monthly_usage_reset` 短路存在且无锁等待、`postgres-exporter:v0.19.1` 抓取无报错。
6. **恢复业务服务与隧道**：
   - 依次恢复 `cloudflared-pg-tunnel`、`web-saas-accounts-primary`、`web-saas-billing-primary`、`web-saas-xconnect-controller-primary` 与 `postgresql-daily-backup`。
   - 验收：`console.svc.plus` / `accounts.svc.plus` / `xconnect.svc.plus` 健康检查 + Grafana PG 面板 + `pg_stat_activity` 无慢/锁堆积 + 次日 `postgresql-daily-backup` 成功。

### 4.4 原子切换 `postRenderers` 补丁（仅切换窗口合入）

将以下 3 条 RFC 6902 patch 追加到 `services/prod-k3s-v6/postgresql-prod/helmrelease.yaml` 的 `spec.postRenderers[0].kustomize.patches`（同时把 `postgresql-pg18.yaml` 的 `replicas` 改为 `1`、更新 `backup-cronjob.yaml` 镜像 Digest）：

```yaml
- target:
    group: apps
    version: v1
    kind: StatefulSet
    name: postgresql-postgresql
  patch: |-
    - op: replace
      path: /spec/replicas
      value: 0
- target:
    version: v1
    kind: Service
    name: postgresql-postgresql
  patch: |-
    - op: replace
      path: /spec/selector/app.kubernetes.io~1instance
      value: postgresql-pg18
- target:
    version: v1
    kind: Service
    name: postgresql-postgresql-headless
  patch: |-
    - op: replace
      path: /spec/selector/app.kubernetes.io~1instance
      value: postgresql-pg18
```

> [!TIP]
> **回滚前无需碰任何 PVC**：在 PG 18 尚未接受新写入前，仅需移除上述 3 条 patch 并恢复 `backup-cronjob.yaml` 原 PG 17 镜像 Digest，`postgresql-postgresql` 会立即恢复 `replicas: 1` 并重新挂回原 PG 17 PVC。

---

## 5. 快速回滚方案（观察期保留 PG 17 PVC）

- **在 PG 18 尚未接受新写入前（或允许回退至停写点时）**：
  1. 停止业务写入与 PG 18 StatefulSet。
  2. 将 GitOps `helmrelease.yaml` & `backup-cronjob.yaml` 回退到原 PG 17 镜像（`v2026.11.19-r2@sha256:d523ce772d4e9586afbbdb79090cf5441346c477cf8f8921cf7159cd2577b3af`）并重新挂载原 PG 17 PVC `data-postgresql-postgresql-0`（`pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962`）。
  3. 恢复业务服务。
- **若 PG 18 已产生新业务写入**：切回旧 PG 17 卷会丢失切换后的新写入数据；必须先对 PG 18 做逻辑导出或在独立实例上对账修复。
- **观察期结束后**：仅在连续稳定观察（建议 ≥ 7 天）且完成至少一次 PG 18 每日备份恢复抽检后，再经显式批准删除旧 PG 17 PVC。

---

## 6. 顺带发现（非阻塞）

- `shipyard-kit/postgresql` 的 `test-dba-observability-backup.yml` 在 `PG 19` 上偶发 `database "appdb" does not exist`（Docker `pg_isready` 在 `initdb` 临时服务期间提前返回 0）→ **已通过 `shipyard-kit/postgresql#18` 修复并合入 `main`**（CI 11/11 全绿：PG 17 / PG 18 / PG 19 全部通过）。

---

## 7. 实时执行日志（2026-12-24 实操记录）

| 时间 (UTC+8) | 步骤 | 状态 | 实测证据 / 关键发现 |
|---|---|---|---|
| 18:57 | root SSH 与节点预检 | ✅ | `prod-k3s-v6` (`v1.37.1+k3s1`) `Ready`，可用内存 `694 MB`，`/` 剩余 `64G` (`16%`) |
| 18:57 | PG 17 PV 改 `Retain` | ✅ | `pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962`: `Delete` → **`Retain`** |
| 18:58 | 备份完整性核验 | ✅ | `pg_all_databases_20261223_110001.sql.gz` (`93M`), `gzip -t` OK, SHA-256 `9c5fd72328f33808acebf3a7597a78e9600587eefcebb093179b391f88134cbc` |
| 18:58 | 线上 PG 17 基线采集 | ✅ | `account` 库 **`1131 MB`**，**81** 张 `public` 表；额外 schema：`accounts_migration_api`、`pgmq`；活跃扩展：`pg_stat_statements 1.11`、`pgcrypto 1.3`、**`pgmq 1.8.0`**（含队列 `billing_events`，表 owner=`root`）；`expire_account_monthly_usage_reset` 短路=`t` |
| 18:58 | Top 业务表行数估算 | ✅ | `billing_ledger`: `1,661,923`；`traffic_minute_buckets`: `1,660,265`；`overlay_enrollment_sessions`: `2,994`；`users`: `125`；`account_quota_states`: `124`；`account_billing_profiles`: `124` |
| 18:58 | 合入休眠蓝绿 PR | ✅ | `shipyard-platform/gitops#1291`（`f943983a`，`--squash --delete-branch`）；`local-path` 为 `WaitForFirstConsumer`，`replicas: 0` 零内存占用 |
| 18:59 | PG 18.7 镜像预拉取与扩展校验 | ✅ | 实测镜像内含 `PostgreSQL 18.7 (Debian 18.7-1.pgdg12+5)` 与 `pgcrypto`/`pg_jieba`/`pgmq`/`pg_stat_statements`/`vector` `.control` |
| 18:59 | `pgmq 1.8.0` → `1.13.2` 结构比对 | ✅ | `pgmq.meta` 与 `pgmq.notify_insert_throttle` 列完全兼容 |
| 19:02 | 停写冻结 + 双格式最终导出 | ✅ | `CUTOVER_TS=20261224_110208`，暂停 Flux `postgresql-prod`/`HelmRelease`/`CronJob` 与 5 个 `web-saas-prod` 写入端；`pg_final_pg17_20261224_110208.sql.gz`（`89M`, SHA-256 `7e848ef0...`）+ `account_final_pg17_20261224_110208.dump`（`76M`, SHA-256 `8a4a14d2...`），耗时 `89s`；PG 17 优雅停止，可用内存升至 `1171 MB` |
| 19:04 | 启动 PG 18.7 并设新 PV `Retain` | ✅ | `postgresql-pg18-0` 就绪；新 PV `pvc-48ab872e-7576-4e2f-963e-d7dca6335b12` 改为 **`Retain`** |
| 19:07 | 严格导入 + `ANALYZE` | ✅ | 仅角色（1–77 行）`ON_ERROR_STOP=1` 零报错；`pg_restore --exit-on-error` **EXIT=0**；总耗时 `134s`；库体积由 `1131 MB` 收敛至 **`1007 MB`（`-124 MB`）** |
| 19:09 | 扩展与逐表精确行数验收 | ✅ | `pg_stat_statements 1.12` / `pgcrypto 1.4` / `pgmq 1.13.2` / `plpgsql 1.0`；`81` 张 `public` 表；`accounts_migration_api` & `pgmq`（`billing_events` 15 行）完整；`expire_account_monthly_usage_reset` 短路=`t`；**14/14 关键表精确行数 diff 为空**（`billing_ledger=1,661,945`、`traffic_minute_buckets=1,660,304`、`users=125`、`sessions=430`） |
| 19:09 | 原子切换 Service + 恢复服务 | ✅ | `Service/postgresql-postgresql` & headless → `<pg18-pod-ip>:5432`；`postgres_exporter:v0.19.1` 识别 `18.7.0`、`pg_up=1`；5 个 `web-saas-prod` Deployment 全部滚动恢复；`waiting_locks=0`；可用内存 **`963 MB`**（高于切换前 `694 MB`） |
| 19:10 | 公网边缘与业务 API 验收 | ✅ | `svc.plus`/`console.svc.plus` `307`、`accounts.svc.plus/healthz` `200`、`xconnect.svc.plus` `200`；`accounts`/`billing`/`xconnect-controller` 业务请求 `200/204`；`cloudflared-pg-tunnel` 切换后零报错；`pg_stat_statements` 已采集 `1272` 条 |
| 19:11 | GitOps 持久化 PR 合入 | ✅ | `shipyard-platform/gitops#1294`（`ea2fcc9a`，CI 2/2 全绿，`--squash --delete-branch`）：`postgresql-pg18.yaml` `replicas: 1`、`helmrelease.yaml` `postRenderers`、`backup-cronjob.yaml` PG 18.7 Digest |
| 19:13 | 恢复 Flux 对账与终态验收 | ✅ | `Kustomization/postgresql-prod` `Ready=True`（`ea2fcc9a`）；`HelmRelease/postgresql` `Ready=True`（`v8`）；`postgresql-pg18` `1/1 Running`（注：`resume` 短暂应用 `4eb399c1` 导致 `postgresql-pg18-0` 重建一次后立即恢复，**无数据丢失**）；`postgresql-postgresql` `0/0`；`CronJob/postgresql-daily-backup` `SUSPEND=False`；**双 PV 均为 `Retain`**；**4/4 Canaries `Succeeded`** |

> [!NOTE]
> **回滚兜底保留中**：原 PG 17 PVC `data-postgresql-postgresql-0`（`pvc-f5a098a4-1d1a-45ec-ae3e-cbb414a9f962`，已设为 **`Retain`**）与停写点双格式最终备份 `pg_final_pg17_20261224_110208.sql.gz` / `account_final_pg17_20261224_110208.dump` 均完好保留。观察 ≥ 7 天且完成一次 PG 18 每日备份恢复抽检后，再经显式批准清理旧卷。
