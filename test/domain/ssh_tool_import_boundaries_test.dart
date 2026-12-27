import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/import/config_text_decoder.dart';
import 'package:pagashell/domain/import/parsers/ssh_tool_import_dispatcher.dart';
import 'package:pagashell/domain/import/ssh_tool_import.dart';

SshToolImportPreview _parse(SshImportSource source, List<String> files) =>
    parseSshToolImport(
      source: source,
      localUsername: 'local',
      files: [
        for (final (i, text) in files.indexed)
          ImportedConfigFile(
            relativePath: 'team/file$i',
            bytes: utf8.encode(text),
          ),
      ],
    );

void main() {
  test('同批 CSV 和 JSON 共享上限，跳过的协议不占名额', () {
    final rows = 'server,ssh\n' * (maxImportedEntries - 1);
    final csv = 'host,protocol\n$rows';
    const json = '[{"host":"skip","protocol":"ftp"},{"host":"last"}]';
    final preview = _parse(SshImportSource.genericTable, [csv, json]);
    expect(preview.entries, hasLength(maxImportedEntries));
    expect(preview.entries.last.endpoint?.hostname, 'last');
    expect(preview.skippedNonSshCount, 1);
    expect(() => preview.entries.clear(), throwsUnsupportedError);
    expect(
      () => _parse(SshImportSource.genericTable, [csv, json, json]),
      throwsFormatException,
    );
  });

  test('显式无效端口优先于地址内嵌端口，主机错误优先于跳板错误', () {
    final preview = _parse(SshImportSource.winScp, [
      '[Sessions\\bad]\nHostName=user@host:2200\nPortNumber=oops\nTunnel=1\n'
          'TunnelHostName=bad host\nTunnelPassword=encrypted\n'
          '[Sessions\\hop]\nHostName=user@host:2200\nTunnel=1\nTunnelHostName=bad host\n'
          '[Sessions\\ok]\nHostName=user@[::1]:2200\nUserName=ops\nPortNumber=2222\n'
          'Tunnel=1\nTunnelHostName=alice@hop:2022\nTunnelPortNumber=23',
    ]);
    final entries = preview.entries;
    expect(entries.first.issue, ImportedServiceIssue.invalidEndpoint);
    expect(entries.first.hasEncryptedCredential, isTrue);
    expect(preview.hasEncryptedCredentials, isTrue);
    expect(entries[1].issue, ImportedServiceIssue.unsupportedProxy);
    expect(entries[1].endpoint?.address, 'user@host:2200');
    expect(entries[1].jumps, isEmpty);
    expect(entries.last.endpoint?.address, 'ops@[::1]:2222');
    expect(entries.last.jump?.address, 'alice@hop:23');
  });

  test('SecureCRT 的 XML 和 INI 保留端口进制与无主机会话的区别', () {
    final preview = _parse(SshImportSource.secureCrt, [
      '<root><session><Hostname>server</Hostname><Port>22</Port></session>'
          '<session><Protocol>SSH2</Protocol></session></root>',
      'S:"Hostname"=server\nD:"[SSH2] Port"=22',
      'S:"Protocol Name"=SSH2',
    ]);
    expect(preview.entries.map((e) => e.endpoint?.port), [22, 34, null]);
    expect(preview.entries.last.issue, ImportedServiceIssue.invalidEndpoint);
  });

  test('Tabby 的循环目录只访问一次，现代配置缺失类型与旧配置默认 SSH 分开处理', () {
    final preview = _parse(SshImportSource.tabby, [
      '''
groups:
  - {id: a, name: A, parent: b}
  - {id: b, name: B, parent: a}
profiles:
  - {name: skip, options: {host: skipped}}
  - {name: modern, type: ssh, group: a, options: {host: server}}
  - {type: telnet, options: {host: skipped}}
ssh:
  profiles:
    - {name: legacy, host: older}
''',
    ]);
    expect(preview.entries.map((e) => e.name), ['modern', 'legacy']);
    expect(preview.entries.first.folderPath, ['B', 'A']);
    expect(preview.skippedNonSshCount, 1);
  });

  test('Royal TSX 循环父目录保留最近凭据，回收站中的连接不导入', () {
    final preview = _parse(SshImportSource.royalTsx, [
      '<RoyalDocument><Objects>'
          '<RoyalTrash><ID>t</ID></RoyalTrash>'
          '<RoyalFolder><ID>a</ID><ParentID>b</ParentID><Name>A</Name>'
          '<CredentialUsername>near</CredentialUsername></RoyalFolder>'
          '<RoyalFolder><ID>b</ID><ParentID>a</ParentID><Name>B</Name>'
          '<CredentialUsername>far</CredentialUsername></RoyalFolder>'
          '<RoyalFolder><ID>c</ID><ParentID>t</ParentID></RoyalFolder>'
          '<RoyalSSHConnection><URI>skip</URI><ParentID>c</ParentID></RoyalSSHConnection>'
          '<RoyalSSHConnection><URI>user@host:2222</URI><ParentID>a</ParentID>'
          '<CredentialFromParent>true</CredentialFromParent></RoyalSSHConnection>'
          '</Objects></RoyalDocument>',
    ]);
    expect(preview.entries.single.folderPath, ['B', 'A']);
    expect(preview.entries.single.endpoint?.address, 'near@host:2222');
  });
}
