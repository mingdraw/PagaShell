import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ai/command_classifier.dart';

void main() {
  test('only literal, allowlisted diagnostics are automatic', () {
    for (final command in [
      'uname -a',
      'df -h',
      'ss -lntp',
      'sudo -n sysctl -n fs.file-max',
      'systemctl show mysql.service -pLimitNOFILE',
      'cat /proc/901/limits | grep -i "open files"',
      "mysql -e 'SHOW GLOBAL STATUS'",
      'redis-cli INFO memory',
    ]) {
      expect(
        classifyShellCommand(command),
        AgentCommandRisk.readOnly,
        reason: command,
      );
    }
    for (final command in [
      'systemctl show mysql.service',
      'sysctl -w vm.swappiness=0',
      'cat /etc/shadow',
      'cat /proc/self/environ',
      'uname -a > system.txt',
      'uname -a && touch system.txt',
      'uname -a\nls',
      r'uname $(date)',
      'df -h | sort -o result.txt',
      'ps -ef',
      'docker inspect app',
      "mysql -e 'SELECT * FROM users'",
      'redis-cli CONFIG GET "*"',
      'sudo --stdin uname -a',
      'sudo uname -a',
    ]) {
      expect(
        classifyShellCommand(command),
        isNot(AgentCommandRisk.readOnly),
        reason: command,
      );
    }
  });

  test(
    'destructive commands and config validators are separately recognized',
    () {
      for (final command in [
        'sudo -n rm -rf /tmp/folder',
        'shutdown -r now',
        'systemctl stop sshd',
        'redis-cli FLUSHALL',
      ]) {
        expect(
          classifyShellCommand(command),
          AgentCommandRisk.highRisk,
          reason: command,
        );
      }
      expect(isAgentValidationCommand('sudo -n nginx -t'), isTrue);
      expect(isAgentValidationCommand('mysqld --validate-config'), isTrue);
      expect(isAgentValidationCommand('nginx -t | head'), isFalse);
      expect(isAgentValidationCommand('nginx -T'), isFalse);
      expect(
        isAgentValidationCommand('nginx -t && systemctl restart nginx'),
        isFalse,
      );
    },
  );

  test('本地不能确定的命令统一进入模型复核，MCP 仍使用原规则', () {
    for (final command in [
      'unknown-tool --read-only',
      '/opt/bin/cluster-report --summary',
      'find /var/log -maxdepth 2 -name "*.log" | head -n 20',
      'find /var/log -name "-delete" -print',
      'find /srv/app -iname "-fprint" | head -10',
      'git --no-optional-locks status --short',
      'du -sh /srv/* 2>/dev/null | sort -hr | head -20',
      'docker system df 2>&1',
      "free -m | awk 'NR == 2 {print \$3}'",
      'df -h /srv | grep (admin)',
      'df -h /srv | head --help',
      'df -h /srv | bash',
      r'ls /srv/$(whoami)',
      'ls "`whoami`"',
      'ls /srv || pwd',
      'ls /srv &&',
      'ls /srv && && pwd',
      'bash -c "ls /srv"',
      'python3 check.py',
      'make test',
      'pwd && pwd && pwd && pwd && pwd',
      'ls ${'a' * 2048}',
      'pwd\nuptime',
      'nginx -t && pwd',
      "cd /work && mysql -e 'SHOW STATUS'",
      'journalctl -u nginx -n 8000',
      'journalctl -u nginx -n 50 -f',
      'journalctl -u nginx',
      'iostat -xz 1',
      'vmstat 1 5000',
      'ls //proc/1',
      'ps -ef',
      'ps -eo user,args',
      'docker inspect app',
      'docker exec app ls',
      'docker stats',
      'pwd',
      'hostname -I',
      'date -u',
      'ls -lat /srv/app',
      'cd /srv/app && du -sh .',
      'df -h /srv/app | head -n 3',
      'stat /var/log',
      'cat /etc/hostname /etc/hosts',
      'tail -n 10 /proc/diskstats',
      'grep -i cpu /proc/cpuinfo',
      'ip -br addr show',
      'systemctl status nginx --no-pager',
      'vmstat 1 3 && iostat -xz 1 2',
      'docker stats --no-stream',
      'docker system df && df -h /srv/app',
      'df -h /srv/app && systemctl --failed --no-legend',
      'cd /srv/app && docker system df',
      'apt-cache show nginx',
      'dpkg -s nginx',
    ]) {
      expect(
        assessAgentDiagnostic(command),
        AgentDiagnosticCheck.reviewWithModel,
        reason: command,
      );
      expect(
        classifyAgentCommand(command),
        AgentCommandRisk.unverified,
        reason: command,
      );
      expect(
        classifyShellCommand(command),
        AgentCommandRisk.mutating,
        reason: command,
      );
    }
  });

  test('带参数的远端 Bash 不能仅凭脚本的本地结果放行', () {
    expect(assessAgentDiagnostic('df -h'), AgentDiagnosticCheck.readOnly);
    expect(
      assessAgentDiagnostic('df -h', arguments: ['extra']),
      AgentDiagnosticCheck.reviewWithModel,
    );
    expect(
      assessAgentDiagnostic(r'wc -l "$1"', arguments: ['/etc/shadow']),
      AgentDiagnosticCheck.requireApproval,
    );
    expect(
      assessAgentDiagnostic(r'wc -l "$1"', arguments: ['server log.txt']),
      AgentDiagnosticCheck.reviewWithModel,
    );
  });

  test('服务、日志、进程、容器巡检支持选项换序和常用简写，MCP 保持原权限', () {
    for (final query in [
      'systemctl --failed --no-legend',
      'systemctl --no-pager --failed --plain',
      'systemctl list-units --state=failed --type=service --no-legend',
      'systemctl --type service --state failed list-units --no-pager',
      'systemctl list-unit-files -t service --state=enabled | wc -l',
      'journalctl -u nginx -n 50 --no-pager',
      'journalctl -k --since "1 hour ago" --lines=20',
      'journalctl -p err -b -n 20 --no-pager',
      'journalctl --no-pager -n50 -p3 -b',
      'journalctl -b -1 --priority=err --lines=20',
      'journalctl --boot=-1 --priority warning --unit=nginx --lines 100',
      'journalctl -p 0..3 -n 500 --reverse --no-hostname',
      'journalctl -p err..alert --since "1 hour ago" -n 20',
      'ps -o pid,ppid,rss,etime,comm -p 1244293,3463660,3886887',
      'ps -eo pid,comm,%cpu,%mem | head -n 10',
      'ps -p 123,456 -o pid=,user=,comm= --no-headers',
      'ps -p "123 456" -o pid,rss,comm',
      'ps -p123,456 -opid,ppid,stat,time,comm',
      'ps --pid=12,34 --format=pid,pmem,rss,comm',
      'ps -ww -A -o pid= -o user= -o pcpu= -o rss= -o time= -o lstart= -o comm=',
      'ps -eo pid,comm,%cpu,%mem --sort=-%cpu | head -n 10',
      'ps -Ao pid,rss,comm --sort -rss | head -n5',
      'docker system df',
      'docker system df -v',
      'docker system df --verbose | head -20',
      'docker ps -a',
      'docker container ls --all --quiet',
      'docker image ls -q',
      'ss -H -4 -l -n -t -u -p',
      'lsblk -b -J -p -o NAME,KNAME,PKNAME,TYPE,SIZE,LABEL,UUID',
      'lsblk -bdn -o NAME,SIZE,ROTA,TYPE',
      'df -Pk -l -x tmpfs -x devtmpfs -x squashfs',
      'systemctl --failed --no-legend && docker system df',
    ]) {
      expect(
        assessAgentDiagnostic(query),
        AgentDiagnosticCheck.readOnly,
        reason: query,
      );
      expect(
        classifyAgentCommand(query),
        AgentCommandRisk.readOnly,
        reason: query,
      );
      expect(
        classifyShellCommand(query),
        isNot(AgentCommandRisk.readOnly),
        reason: query,
      );
    }
  });

  test('不在本地规则内的选项和管道不能在未经复核的情况下放行', () {
    for (final command in [
      'systemctl --failed --no-legend restart nginx',
      'systemctl --no-pager reset-failed',
      'systemctl enable --now nginx',
      'systemctl --failed --state=failed disable sshd',
      'systemctl list-units --output=/tmp/result',
      'journalctl -p err -b -n 20 --vacuum-time=2d',
      'journalctl -p err -n 20 --rotate',
      'journalctl -p err -n 20 --flush',
      'journalctl -p err -n 20 -f',
      'journalctl --priority=err -n 501',
      'journalctl -n 20 -p nonsense',
      'journalctl -p err -b',
      'journalctl -p err -n 20 --lines=all',
      'journalctl -p err -n 20 --file=/tmp/a',
      'journalctl -p err -n 20 -u',
      'ps -p 42 -o pid,ppid,args',
      'ps -p 42 -o comm -o command',
      'ps -eo pid,cmd --sort=-rss',
      'ps -eo pid,user,comm e',
      'ps -p 1,foo -o pid,comm',
      'ps -p 1,,2 -o pid,comm',
      'ps -p -1 -o comm',
      'ps --pid=11 --format pid,comm --sort=command',
      'ps -o pid,comm -p 42 | head -n5 /etc/shadow',
      'docker system prune -f',
      'docker system df --verbose --host tcp://host',
      'docker system df && docker system prune',
      'docker system df && df -h /srv/app && docker system prune',
      'docker system df | tee /tmp/result',
      'docker system df > /tmp/result',
      'ss -H -K -t',
      'lsblk -o NAME,TYPE --sysroot /other',
      'df -x tmpfs --output=file > /tmp/disk',
    ]) {
      expect(
        classifyAgentCommand(command),
        isNot(AgentCommandRisk.readOnly),
        reason: command,
      );
      expect(
        assessAgentDiagnostic(command),
        isNot(AgentDiagnosticCheck.readOnly),
        reason: command,
      );
    }
  });

  test('卡片区分明确变更、高风险和未能验证只读的命令', () {
    for (final command in [
      'systemctl restart nginx',
      'systemctl --no-pager reset-failed',
      'journalctl --vacuum-size=1G',
      'docker system prune -f',
      'docker system df && docker system prune',
      'systemctl --failed --no-legend && systemctl restart nginx',
      'journalctl -p err -b -n 20 --no-pager >> "/tmp/service log"',
      'docker system df > /tmp/result',
      'docker system df | tee /tmp/result',
      'sudo -n systemctl reload nginx',
    ]) {
      expect(
        classifyAgentCommand(command),
        AgentCommandRisk.mutating,
        reason: command,
      );
      expect(
        assessAgentDiagnostic(command),
        AgentDiagnosticCheck.requireApproval,
        reason: command,
      );
    }
    for (final command in [
      'custom-inspect',
      'ps -ef',
      'df -h /srv/app',
      'docker inspect app',
      'docker system df 2>&1',
      'docker system df 2>/dev/null',
      'docker system df | tee /dev/null',
      'kill -0 1234',
      'docker system df | grep "size > 0"',
      'docker system df | grep "a && docker system prune && b"',
    ]) {
      expect(
        classifyAgentCommand(command),
        AgentCommandRisk.unverified,
        reason: command,
      );
    }
    expect(
      classifyAgentCommand('systemctl stop sshd'),
      AgentCommandRisk.highRisk,
    );
  });

  test('明确变更、高风险、敏感路径、提权仍须手动确认，模型不能覆盖', () {
    for (final command in [
      '',
      '   ',
      'ls ${'a' * 8000}',
      'sudo -n ls /srv',
      'sudo -n systemctl restart nginx',
      'sudo -n df -h && pwd',
      'sudo -n cat /etc/os-release',
      'systemctl stop postgres',
      'systemctl status nginx && systemctl restart nginx',
      'hostname newname',
      'date -s now',
      'journalctl --rotate -u nginx -n 20',
      'ss -H -K -t',
      'find /var/log -name "*.log" -delete',
      'find /var/log -name "-delete" -delete',
      'find /var/log -name "*.log" -fprint /tmp/list',
      'docker system df | sort --output /tmp/result',
      'df -h /srv; systemctl restart nginx 2>&1',
      'docker system df >/tmp/report 2>&1',
      'ls /var/log/*.log && touch /tmp/result',
      'pwd\ntouch /tmp/result',
      'cat /etc/shadow',
      'cat /proc/1/environ',
      'ls /home/test/.ssh',
      'stat /etc/app/.env.local',
      'cat ~/.ssh/id_ed25519',
      'cat "/etc/shadow" | head',
      'cat /proc/self/environ',
      'cat /home/test/credentials.json',
      'sudo -n custom-report --status',
      'ls /srv; touch /tmp/x',
      'ls /srv\nrm /tmp/x',
      'ls -l /srv > /tmp/log',
      'ls /srv | tee /tmp/log',
      'df -h /srv | sort -o /tmp/log',
      'df -h /srv | grep -f /etc/shadow',
    ]) {
      expect(
        assessAgentDiagnostic(command),
        AgentDiagnosticCheck.requireApproval,
        reason: command,
      );
      if (classifyShellCommand(command) != AgentCommandRisk.readOnly) {
        expect(
          classifyAgentCommand(command),
          isNot(AgentCommandRisk.readOnly),
          reason: command,
        );
      }
    }
  });
}
