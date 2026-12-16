import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/session/crontab_controller.dart';
import 'package:pagashell/application/session/firewall_controller.dart';
import 'package:pagashell/application/session/operations_controller.dart';
import 'package:pagashell/domain/ssh/crontab.dart';
import 'package:pagashell/domain/ssh/firewall.dart';

class _Source extends Fake implements CrontabSource, FirewallSource {}

void main() {
  test('追加搜索词复用结果和已有顺序，退格、换排序和就地修改都会失效', () {
    final rows = PanelRows<String>()..addAll(['xa', 'abc', 'ab', 'z']);
    var visits = 0;
    var comparisons = 0;
    List<String> search(String term, {bool reverse = false}) => rows.filtered(
      term,
      (row) {
        visits++;
        return row.contains(term);
      },
      options: reverse,
      compare: (a, b) {
        comparisons++;
        return reverse ? b.compareTo(a) : a.compareTo(b);
      },
    );
    final first = search('a');
    expect(first, ['ab', 'abc', 'xa']);
    expect(search('a'), same(first));
    expect(() => first.clear(), throwsUnsupportedError);
    visits = comparisons = 0;
    expect(search('ab'), ['ab', 'abc']);
    expect(visits, 3);
    expect(comparisons, 0);
    expect(search('ab', reverse: true), ['abc', 'ab']);
    expect(search('a'), first);
    rows[3] = 'aba';
    expect(search('ab'), ['ab', 'aba', 'abc']);
    rows.removeAt(2);
    expect(search('ab'), ['aba', 'abc']);
    rows.value = ['abracadabra'];
    expect(search('ab'), ['abracadabra']);
  });

  test('定时任务按快照缓存，切换数据时同一搜索词也重新筛选', () {
    final cron = CrontabController(_Source(), endpoint: 'test');
    addTearDown(cron.onClose);
    CrontabSnapshot table(String name) => CrontabSnapshot(
      content: '@daily /bin/Backup-$name\n0 * * * * echo test\n',
      login: 'test',
      serverTime: DateTime.utc(2026),
      zone: 'UTC',
    );
    cron.snapshot.value = table('old');
    cron.query.value = ' Backup ';
    final old = cron.visibleJobs;
    expect(old.single.command, '/bin/Backup-old');
    cron.query.value = 'backup';
    expect(cron.visibleJobs, same(old));
    cron.snapshot.value = table('new');
    expect(cron.visibleJobs.single.command, '/bin/Backup-new');
    cron.query.value = '';
    expect(cron.visibleJobs, same(cron.snapshot.value!.jobs));
    cron.query.value = '0 *';
    expect(cron.visibleJobs.single.command, 'echo test');
  });

  test('防火墙精确端口与协议、动作、快照分别参与筛选', () {
    final firewall = FirewallController(source: _Source());
    addTearDown(firewall.onClose);
    const rule = FirewallRule(
      id: 'test',
      backend: FirewallBackend.ufw,
      action: FirewallAction.allow,
      protocol: FirewallProtocol.tcp,
      port: '8000-9000',
      source: '::/0',
      family: FirewallAddressFamily.ipv6,
      usedProcesses: [FirewallUsedProcess(port: 8543, name: 'web')],
    );
    firewall.snapshot.value = const FirewallSnapshot(
      backend: FirewallBackend.ufw,
      state: FirewallServiceState.active,
      rules: [rule],
    );
    firewall.query.value = '854';
    expect(firewall.visibleRules, isEmpty);
    firewall.query.value = '8543';
    final found = firewall.visibleRules;
    expect(found.single, same(rule));
    expect(firewall.visibleRules, same(found));
    firewall.protocolFilter.value = FirewallProtocolFilter.udp;
    expect(firewall.visibleRules, isEmpty);
    firewall.protocolFilter.value = FirewallProtocolFilter.tcp;
    firewall.actionFilter.value = FirewallActionFilter.deny;
    expect(firewall.visibleRules, isEmpty);
    firewall.actionFilter.value = FirewallActionFilter.allow;
    expect(firewall.visibleRules, found);
    firewall.snapshot.value = const FirewallSnapshot(
      backend: FirewallBackend.ufw,
      state: FirewallServiceState.active,
    );
    expect(firewall.visibleRules, isEmpty);
  });
}
