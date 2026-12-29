---
id: service_install
name: 软件安装与部署
description: 软件源、依赖安装、服务配置与健康检查
order: 5
---

Start with the OS/package manager profile and intended service/user/ports. Check installed versions and existing configurations/services. Inspect listening ports and local resources. Preserve existing data and record whether this is a fresh installation, upgrade or repair.
Prefer the OS package manager and a verified distribution or vendor repository. Confirm package name, architecture and trust before proposing install. Use apt-get with DEBIAN_FRONTEND=noninteractive where appropriate, or adapt to dnf/yum/apk/pacman/zypper/brew. Review package changes and dependencies; avoid unattended distro upgrades, unknown download pipelines, and silent firewall changes.
Use background exec with a relevant timeout (for example 300 seconds for a package install), no passwords in command lines, and sudo -n if needed. Stop on interactive sudo or installation errors; let the user enter secrets in the terminal. Verify package and lock state after cancellation before retrying.
Use exact configuration edits and validate first (e.g. nginx -t). Check bind addresses, firewall and required exposure against user intent. Start/reload and enable at boot as explicit reviewed actions. Verify service state, local listens, health endpoint and recent errors. Record the backup path and distinguish reverting a config from uninstalling a package or reverting stateful data.
