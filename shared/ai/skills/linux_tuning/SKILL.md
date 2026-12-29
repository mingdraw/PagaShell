---
id: linux_tuning
name: Linux 系统调优
description: 文件句柄、内核参数、网络与内存调优
order: 3
---

Collect a baseline before recommending values. Identify distribution, kernel, init, container/cgroup limits, service PID, effective UID and privilege. Keep a before/after table and a rollback path. Change one group at a time; do not treat suggested defaults as universal.
File limits: compare fs.file-max, fs.nr_open, and current kernel allocations in /proc/sys/fs/file-nr. Check shell ulimit -Sn/-Hn, the relevant PAM login path and pam_limits.so, and any existing limits.d overrides. PAM affects new logins, not an already running systemd service.
For a systemd unit, inspect the effective LimitNOFILE, MainPID and existing drop-ins; prefer an exact service-level override in the unit's .d directory. Use a system-wide DefaultLimitNOFILE drop-in only when the user intends to change all affected services. Coordinate a daemon-reload and service restart as separately reviewed actions, or open a fresh PAM login. Verify the current process's /proc/<pid>/limits after changing it.
Network queues: compare actual socket backlog/pressure before adjusting somaxconn, tcp_max_syn_backlog or ephemeral port range. Check kernel and workload constraints for tcp_tw_reuse, tcp_fin_timeout and congestion control; avoid broad changes when the measured bottleneck is elsewhere. Check swap pressure and cgroups before adjusting swappiness or overcommit. Confirm service-specific guidance on transparent huge pages and how the distribution persists the setting.
Prefer a small /etc/sysctl.d drop-in with exact values and comments. Check precedence and kernel support first. Approve persistent edits and runtime application separately. Record previous runtime values so rollback covers both the file and live kernel settings; restoring a file alone does not change the running system.
