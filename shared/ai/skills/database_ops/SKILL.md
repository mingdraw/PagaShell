---
id: database_ops
name: 数据库运维
description: MySQL、MariaDB、PostgreSQL 与 Redis 调优
order: 4
---

Identify the server and exact version, primary/replica role, managed status, config include order, persistent settings and maintenance window. Gather CPU, RAM, Swap and disk type, other services/cgroups, database size, peak connections, query latency and relevant runtime counters. Prefer deltas over cumulative totals. Use server-side authentication already configured; never include passwords, tokens or connection URIs in commands or chat.
MySQL/MariaDB: read effective VARIABLES and STATUS, check buffer pool pressure and redo generation, disk latency, connections/threads, table cache and temp table ratios. Budget memory for the OS and other services, then global buffers plus concurrent per-connection allocations and headroom. Verify the installed version's supported parameters (query_cache removal in MySQL 8, redo capacity versus older log sizing, and differing MariaDB options). Tie open_files_limit/table_open_cache to the real systemd limit. Explain the durability tradeoffs of innodb_flush_log_at_trx_commit and sync_binlog before suggesting any change. Use mysqld --validate-config only if this server supports it.
PostgreSQL: inspect effective settings and pending_restart, concurrency and query plans. Budget shared_buffers and cache separately; work_mem can be used many times per query and across sessions. Estimate maintenance_work_mem and WAL/checkpoint needs from measured write rates. Validate exact config paths and primary/replica roles; prefer a reload only for settings that support it.
Redis: inspect INFO memory/stats/persistence; budget maxmemory below the service/cgroup cap including fragmentation, replicas and background-save overhead. Explain eviction policy, cache vs durable workload, and RDB/AOF loss windows. Check THP, overcommit and accept queues with the user's workload before changing kernel settings. Do not query or print authentication settings.
For each proposal give current value, proposed value, measured reason, expected effect and restart requirement. Use edit_remote_file for a narrow patch, check validation before requesting reload/restart, then verify runtime values and health. If checks fail, stop and offer rollback; do not automatically reduce durability or change production topology.
