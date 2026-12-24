# 监控与慢查询观测 (PostgreSQL 17 / 18 / 19)

## Helm + Prometheus

Helm Chart 内置可选的 `postgres-exporter`（兼容 PG 17 / 18 / 19）：

```bash
helm upgrade --install postgresql <path-to-artifacts>/oci/charts/open-platform/standalone/postgresql \
  --set metrics.enabled=true
```

默认会暴露 `9187` 端口并添加 Prometheus 注解。在 PG 17+ 上建议额外启用 `--collector.stat_checkpointer` 并挂载自定义查询配置。

## 自定义 Exporter 查询与告警规则

- **Custom Exporter Queries**: [`monitoring/prometheus/postgres_exporter_queries.yaml`](../../monitoring/prometheus/postgres_exporter_queries.yaml)
  - 使用 PG17+ `pg_stat_checkpointer`（不依赖已在 PG17 移除的 `pg_stat_bgwriter.checkpoints_*`）
  - 采集 `pg_stat_statements` Top-N 慢查询与磁盘读热点、Advisory Lock 等待堆积、无效/未使用/缺失外键索引、表死元组膨胀率及长事务指标
- **Prometheus Alerting Rules**: [`monitoring/prometheus/postgresql-alerts.yaml`](../../monitoring/prometheus/postgresql-alerts.yaml)
  - 覆盖 sustained advisory lock wait、低 buffer cache hit ratio、慢查询平均延迟突增、磁盘读热点、无效索引、高表膨胀率、长事务与高 requested checkpoint 比例告警

## 慢查询与只读 DBA 诊断工具箱

- **只读诊断脚本**: [`scripts/diagnostics/README.md`](../../scripts/diagnostics/README.md)（零 DDL 一键体检或安装 `dba_diag.*` 视图）
- **只读 DBA MCP 接入**: [`mcp/README.md`](../../mcp/README.md)（专用 `dba_mcp_ro` 最小权限只读角色 + Crystal DBA `postgres-mcp --access-mode=restricted`）

## Compose 场景

`deploy/docker/docker-compose.yml` 内置 `postgres-exporter`（`127.0.0.1:9187`）与 `deploy/docker/postgresql.conf` 中的 `pg_stat_statements` + `auto_explain` 配置。
