import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/import/parsers/ssh_tool_import_dispatcher.dart';
import 'package:pagashell/domain/import/ssh_tool_import.dart';
import 'package:pagashell/domain/import/zip_archive_reader.dart';

Uint8List _encodeUtf16LeWithBom(String text) {
  final units = text.codeUnits;
  final out = Uint8List(2 + units.length * 2);
  out[0] = 0xFF;
  out[1] = 0xFE;
  for (var i = 0; i < units.length; i++) {
    out[2 + i * 2] = units[i] & 0xFF;
    out[2 + i * 2 + 1] = (units[i] >> 8) & 0xFF;
  }
  return out;
}

Uint8List _buildZip(
  List<({String name, Uint8List data, bool deflate, int flags})> entries, {
  bool forceUtf8Flag = true,
}) {
  final fileChunks = <Uint8List>[];
  final cdChunks = <Uint8List>[];
  var offset = 0;

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.name);
    final Uint8List payload;
    final int method;
    if (entry.deflate) {
      method = 8;
      final filter = RawZLibFilter.deflateFilter(raw: true);
      filter.process(entry.data, 0, entry.data.length);
      final builder = BytesBuilder(copy: false);
      while (true) {
        final chunk = filter.processed(flush: true);
        if (chunk == null || chunk.isEmpty) break;
        builder.add(chunk);
      }
      payload = builder.takeBytes();
    } else {
      method = 0;
      payload = entry.data;
    }

    final flags = forceUtf8Flag ? (entry.flags | 0x0800) : entry.flags;
    final lfh = ByteData(30);
    lfh.setUint32(0, 0x04034B50, Endian.little);
    lfh.setUint16(4, 20, Endian.little);
    lfh.setUint16(6, flags, Endian.little);
    lfh.setUint16(8, method, Endian.little);
    lfh.setUint32(18, payload.length, Endian.little);
    lfh.setUint32(22, entry.data.length, Endian.little);
    lfh.setUint16(26, nameBytes.length, Endian.little);

    fileChunks.add(lfh.buffer.asUint8List());
    fileChunks.add(Uint8List.fromList(nameBytes));
    fileChunks.add(payload);

    final cd = ByteData(46);
    cd.setUint32(0, 0x02014B50, Endian.little);
    cd.setUint16(4, 20, Endian.little);
    cd.setUint16(6, 20, Endian.little);
    cd.setUint16(8, flags, Endian.little);
    cd.setUint16(10, method, Endian.little);
    cd.setUint32(20, payload.length, Endian.little);
    cd.setUint32(24, entry.data.length, Endian.little);
    cd.setUint16(28, nameBytes.length, Endian.little);
    cd.setUint32(42, offset, Endian.little);

    cdChunks.add(cd.buffer.asUint8List());
    cdChunks.add(Uint8List.fromList(nameBytes));
    offset += 30 + nameBytes.length + payload.length;
  }

  final cdSize = cdChunks.fold<int>(0, (sum, c) => sum + c.length);
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054B50, Endian.little);
  eocd.setUint16(8, entries.length, Endian.little);
  eocd.setUint16(10, entries.length, Endian.little);
  eocd.setUint32(12, cdSize, Endian.little);
  eocd.setUint32(16, offset, Endian.little);

  final out = BytesBuilder(copy: false);
  for (final chunk in fileChunks) {
    out.add(chunk);
  }
  for (final chunk in cdChunks) {
    out.add(chunk);
  }
  out.add(eocd.buffer.asUint8List());
  return out.takeBytes();
}

ImportedConfigFile _utf8File(String name, String content) => ImportedConfigFile(
  relativePath: name,
  bytes: Uint8List.fromList(utf8.encode(content)),
);

void main() {
  const localUser = 'local-user';

  test('parses OpenSSH config via unified dispatcher', () {
    final preview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [
        _utf8File('config', '''
Host prod-api
  HostName 10.0.1.10
  User deploy
  Port 2222
  IdentityFile ~/.ssh/prod_key
'''),
      ],
    );
    expect(preview.detectedSource, SshImportSource.openSsh);
    expect(preview.entries, hasLength(1));
    expect(preview.entries.single.name, 'prod-api');
    expect(preview.entries.single.endpoint!.address, 'deploy@10.0.1.10:2222');
    expect(preview.entries.single.endpoint!.identityFiles, ['~/.ssh/prod_key']);
  });

  test('parses Xshell UTF-16LE .xsh and Deflate .xts archives', () {
    final xshText = '''
[SessionInfo]
Version=7.0
Description=Core API node

[CONNECTION]
Protocol=SSH2
Host=192.168.10.20
Port=2202

[CONNECTION:AUTHENTICATION]
UserName=ops
UserKey=~/.ssh/xshell_key
Password=encrypted-blob
''';
    final telnetXsh = '''
[CONNECTION]
Protocol=TELNET
Host=192.168.10.21
Port=23
''';
    final xshFile = ImportedConfigFile(
      relativePath: 'Prod/API/web-01.xsh',
      bytes: _encodeUtf16LeWithBom(xshText),
    );
    final xshPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [xshFile],
    );
    expect(xshPreview.detectedSource, SshImportSource.xshell);
    expect(xshPreview.entries, hasLength(1));
    final entry = xshPreview.entries.single;
    expect(entry.name, 'web-01');
    expect(entry.folderPath, ['Prod', 'API']);
    expect(entry.note, 'Core API node');
    expect(entry.endpoint!.address, 'ops@192.168.10.20:2202');
    expect(entry.endpoint!.identityFiles, ['~/.ssh/xshell_key']);
    expect(entry.hasEncryptedCredential, isTrue);

    final xtsBytes = _buildZip([
      (
        name: 'Team/api.xsh',
        data: _encodeUtf16LeWithBom(xshText),
        deflate: true,
        flags: 0,
      ),
      (
        name: 'Team/legacy-telnet.xsh',
        data: _encodeUtf16LeWithBom(telnetXsh),
        deflate: false,
        flags: 0,
      ),
    ]);
    final xtsPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [ImportedConfigFile(relativePath: 'backup.xts', bytes: xtsBytes)],
    );
    expect(xtsPreview.detectedSource, SshImportSource.xshell);
    expect(xtsPreview.entries, hasLength(1));
    expect(xtsPreview.skippedNonSshCount, 1);
    expect(xtsPreview.entries.single.folderPath, ['Team']);
    expect(xtsPreview.entries.single.name, 'api');
  });

  test('parses FinalShell conn directory JSON with parent_id tree', () {
    final preview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [
        _utf8File('folder1.json', '''
{"id":"f1","name":"Cloud","parent_id":"root","type":0}
'''),
        _utf8File('folder2.json', '''
{"id":"f2","name":"Tokyo","parent_id":"f1"}
'''),
        _utf8File('1001_connect_config.json', '''
{
  "id": "c1",
  "name": "Tokyo Web",
  "host": "203.0.113.10",
  "port": 2222,
  "user_name": "ubuntu",
  "password": "U2FsdGVkX1+encrypted",
  "description": "Edge server",
  "conection_type": 100,
  "key_path": "~/.ssh/tokyo_key",
  "parent_id": "f2"
}
'''),
        _utf8File('1002_connect_config.json', '''
{
  "id": "c2",
  "name": "Win Box",
  "host": "203.0.113.11",
  "port": 3389,
  "conection_type": 101,
  "parent_id": "f2"
}
'''),
      ],
    );
    expect(preview.detectedSource, SshImportSource.finalShell);
    expect(preview.skippedNonSshCount, 1);
    expect(preview.hasEncryptedCredentials, isTrue);
    expect(preview.entries, hasLength(1));
    final entry = preview.entries.single;
    expect(entry.name, 'Tokyo Web');
    expect(entry.folderPath, ['Cloud', 'Tokyo']);
    expect(entry.endpoint!.address, 'ubuntu@203.0.113.10:2222');
    expect(entry.endpoint!.identityFiles, ['~/.ssh/tokyo_key']);
    expect(entry.note, 'Edge server');
  });

  test('parses PuTTY and KiTTY .reg UTF-16LE registry export', () {
    const regContent = r'''Windows Registry Editor Version 5.00

[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\Default%20Settings]
"HostName"=""
"Protocol"="ssh"

[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\Prod%20DB]
"HostName"="db.example.com"
"PortNumber"=dword:0000089a
"UserName"="postgres"
"PublicKeyFile"="C:\\Users\\alice\\.ssh\\db.ppk"
"Protocol"="ssh"

[HKEY_CURRENT_USER\Software\9bis.com\KiTTY\Sessions\Staging]
"HostName"="10.1.2.3"
"PortNumber"=dword:00000016
"UserName"="admin"
"Folder"="Work\\Staging"
"Protocol"="ssh"

[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\Serial%20Port]
"HostName"="COM3"
"Protocol"="serial"
''';
    final preview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [
        ImportedConfigFile(
          relativePath: 'sessions.reg',
          bytes: _encodeUtf16LeWithBom(regContent),
        ),
      ],
    );
    expect(preview.detectedSource, SshImportSource.putty);
    expect(preview.skippedNonSshCount, 1);
    expect(preview.entries, hasLength(2));
    expect(preview.entries.first.name, 'Prod DB');
    expect(
      preview.entries.first.endpoint!.address,
      'postgres@db.example.com:2202',
    );
    expect(preview.entries.first.endpoint!.identityFiles, [
      r'C:\Users\alice\.ssh\db.ppk',
    ]);
    expect(preview.entries.last.name, 'Staging');
    expect(preview.entries.last.folderPath, ['Work', 'Staging']);
  });

  test(
    'parses MobaXterm .mxtsessions with SubRep, single jump, and multi-hop',
    () {
      const content = r'''
[Bookmarks]
SubRep=
ImgNum=42
Web01=#109#0%10.0.0.10%22%root%%-1%-1%%bastion.test%2200%jump%%0%0%~/.ssh/web_key%~/.ssh/jump_key#MobaFont%10#0
RDPBox=#91#4%10.0.0.20%3389%administrator%%#

[Bookmarks_1]
SubRep=Prod\DB
ImgNum=41
MultiHop=#109#0%10.0.1.5%22%dba%%-1%-1%%hop1__PIPE__hop2%22__PIPE__22%u1__PIPE__u2%#
SftpNode=#109#7%sftp.example.com%2222%<default>%%#
''';
      final preview = parseSshToolImport(
        source: SshImportSource.auto,
        localUsername: localUser,
        files: [_utf8File('MobaXterm.mxtsessions', content)],
      );
      expect(preview.detectedSource, SshImportSource.mobaxterm);
      expect(preview.skippedNonSshCount, 1);
      expect(preview.entries, hasLength(3));

      final web = preview.entries[0];
      expect(web.name, 'Web01');
      expect(web.endpoint!.address, 'root@10.0.0.10:22');
      expect(web.endpoint!.identityFiles, ['~/.ssh/web_key']);
      expect(web.jump!.address, 'jump@bastion.test:2200');
      expect(web.jump!.identityFiles, ['~/.ssh/jump_key']);

      final multi = preview.entries[1];
      expect(multi.folderPath, ['Prod', 'DB']);
      expect(multi.issue, isNull);
      expect(multi.jumps.map((h) => h.address), ['u1@hop1:22', 'u2@hop2:22']);
      expect(multi.jump!.address, 'u2@hop2:22');

      final sftp = preview.entries[2];
      expect(sftp.endpoint!.address, 'local-user@sftp.example.com:2222');
    },
  );

  test('parses Tabby modern and legacy Terminus config.yaml', () {
    const yamlContent = '''
groups:
  - id: grp-infra
    name: Infrastructure
profiles:
  - id: bastion-1
    type: ssh
    name: Bastion
    group: grp-infra
    options:
      host: bastion.example.com
      port: 2222
      user: ops
      privateKeys:
        - ~/.ssh/bastion
  - id: app-1
    type: ssh
    name: App Server
    group: grp-infra
    options:
      host: 10.2.0.5
      port: 22
      user: app
      jumpHost: bastion-1
  - id: local-zsh
    type: local
    name: Zsh
ssh:
  profiles:
    - name: Legacy Node
      group: Legacy
      host: legacy.example.com
      port: 2200
      user: root
      privateKeys:
        - ~/.ssh/legacy
''';
    final preview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('config.yaml', yamlContent)],
    );
    expect(preview.detectedSource, SshImportSource.tabby);
    expect(preview.skippedNonSshCount, 1);
    expect(preview.entries, hasLength(3));
    expect(preview.entries[0].folderPath, ['Infrastructure']);
    expect(preview.entries[1].jump!.address, 'ops@bastion.example.com:2222');
    expect(preview.entries[2].folderPath, ['Legacy']);
    expect(
      preview.entries[2].endpoint!.address,
      'root@legacy.example.com:2200',
    );
  });

  test('parses Royal TSX .rtsx XML, .rtsz ZIP, .rjson, and encrypted docs', () {
    const rtsxXml = '''<?xml version="1.0" encoding="utf-8"?>
<RoyalDocument>
  <Objects>
    <RoyalObject xsi:type="RoyalCredential">
      <Properties>
        <Property Name="ID">cred-1</Property>
        <Property Name="Name">Ops Cred</Property>
        <Property Name="Username">ops</Property>
        <Property Name="KeyFilePath">~/.ssh/ops_key</Property>
      </Properties>
    </RoyalObject>
    <RoyalObject xsi:type="RoyalFolder">
      <Properties>
        <Property Name="ID">fld-1</Property>
        <Property Name="Name">Production</Property>
      </Properties>
      <Objects>
        <RoyalSSHConnection>
          <Properties>
            <Property Name="ID">ssh-1</Property>
            <Property Name="Name">App-01</Property>
            <Property Name="URI">192.168.50.10</Property>
            <Property Name="Port">2200</Property>
            <Property Name="CredentialID">cred-1</Property>
            <Property Name="Description">Main app</Property>
          </Properties>
        </RoyalSSHConnection>
        <RoyalRDSConnection>
          <Properties>
            <Property Name="Name">Win-RDP</Property>
            <Property Name="URI">192.168.50.20</Property>
          </Properties>
        </RoyalRDSConnection>
      </Objects>
    </RoyalObject>
  </Objects>
</RoyalDocument>''';

    final xmlPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('servers.rtsx', rtsxXml)],
    );
    expect(xmlPreview.detectedSource, SshImportSource.royalTsx);
    expect(xmlPreview.skippedNonSshCount, 1);
    expect(xmlPreview.entries, hasLength(1));
    expect(xmlPreview.entries.single.folderPath, ['Production']);
    expect(
      xmlPreview.entries.single.endpoint!.address,
      'ops@192.168.50.10:2200',
    );
    expect(xmlPreview.entries.single.endpoint!.identityFiles, [
      '~/.ssh/ops_key',
    ]);

    final rtszBytes = _buildZip([
      (
        name: 'document.rtsx',
        data: Uint8List.fromList(utf8.encode(rtsxXml)),
        deflate: true,
        flags: 0,
      ),
    ]);
    final rtszPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [ImportedConfigFile(relativePath: 'team.rtsz', bytes: rtszBytes)],
    );
    expect(rtszPreview.detectedSource, SshImportSource.royalTsx);
    expect(rtszPreview.entries, hasLength(1));

    const plainRtszXml = '''<?xml version="1.0" encoding="utf-8"?>
<RTSZDocument>
  <RoyalDocument>
    <ID>doc-1</ID>
    <Name>Personal</Name>
    <PasswordHash></PasswordHash>
  </RoyalDocument>
  <RoyalTrash>
    <ID>trash-1</ID>
    <Name>Trash</Name>
    <ParentID>doc-1</ParentID>
  </RoyalTrash>
  <RoyalFolder>
    <ID>fld-root-conn</ID>
    <Name>Connections</Name>
    <ParentID>doc-1</ParentID>
  </RoyalFolder>
  <RoyalFolder>
    <ID>fld-cloud</ID>
    <Name>Cloud</Name>
    <ParentID>fld-root-conn</ParentID>
  </RoyalFolder>
  <RoyalSSHConnection>
    <ID>ssh-cloud</ID>
    <Name>Gateway-01</Name>
    <ParentID>fld-cloud</ParentID>
    <URI>198.51.100.10</URI>
    <Port>2222</Port>
    <ConnectionType>ssh;SSH</ConnectionType>
    <IsTelnetConnection>False</IsTelnetConnection>
    <IsSerialPortConnection>False</IsSerialPortConnection>
    <CredentialMode>3</CredentialMode>
    <CredentialId>cred-after</CredentialId>
    <CredentialKeyFile>~/.ssh/rtsz_key</CredentialKeyFile>
  </RoyalSSHConnection>
  <RoyalSSHConnection>
    <ID>ssh-telnet</ID>
    <Name>Legacy-Telnet</Name>
    <ParentID>fld-cloud</ParentID>
    <URI>198.51.100.11</URI>
    <Port>23</Port>
    <ConnectionType>telnet;Telnet</ConnectionType>
    <IsTelnetConnection>True</IsTelnetConnection>
  </RoyalSSHConnection>
  <RoyalSSHConnection>
    <ID>ssh-deleted</ID>
    <Name>Deleted-Node</Name>
    <ParentID>trash-1</ParentID>
    <URI>198.51.100.99</URI>
    <Port>22</Port>
    <ConnectionType>ssh;SSH</ConnectionType>
  </RoyalSSHConnection>
  <RoyalCredential>
    <ID>cred-after</ID>
    <Name>OpsCred</Name>
    <UserName>ops</UserName>
    <Password>encrypted-pw</Password>
  </RoyalCredential>
</RTSZDocument>''';
    final plainRtszBytes = Uint8List.fromList([
      0xEF,
      0xBB,
      0xBF,
      ...utf8.encode(plainRtszXml),
    ]);
    final plainRtszPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [
        ImportedConfigFile(
          relativePath: 'personal.rtsz',
          bytes: plainRtszBytes,
        ),
      ],
    );
    expect(plainRtszPreview.detectedSource, SshImportSource.royalTsx);
    expect(plainRtszPreview.skippedNonSshCount, 1);
    expect(plainRtszPreview.hasEncryptedCredentials, isTrue);
    expect(plainRtszPreview.entries, hasLength(1));
    final rtszEntry = plainRtszPreview.entries.single;
    expect(rtszEntry.name, 'Gateway-01');
    expect(rtszEntry.folderPath, ['Cloud']);
    expect(rtszEntry.endpoint!.address, 'ops@198.51.100.10:2222');
    expect(rtszEntry.endpoint!.identityFiles, ['~/.ssh/rtsz_key']);
    expect(rtszEntry.hasEncryptedCredential, isTrue);

    const rjson = '''{
  "Objects": [
    {
      "Type": "Folder",
      "Name": "Edge",
      "Objects": [
        {
          "Type": "TerminalConnection",
          "TerminalConnectionType": "SSH",
          "Name": "Edge-01",
          "ComputerName": "edge.test",
          "Username": "root",
          "Properties": { "Port": 2222 }
        }
      ]
    }
  ]
}''';
    final rjsonPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('dynamic.rjson', rjson)],
    );
    expect(rjsonPreview.detectedSource, SshImportSource.royalTsx);
    expect(rjsonPreview.entries.single.folderPath, ['Edge']);
    expect(
      rjsonPreview.entries.single.endpoint!.address,
      'root@edge.test:2222',
    );

    const encryptedRtsx =
        '<RoyalDocument><EncryptedData>abc</EncryptedData></RoyalDocument>';
    final encPreview = parseSshToolImport(
      source: SshImportSource.royalTsx,
      localUsername: localUser,
      files: [_utf8File('locked.rtsx', encryptedRtsx)],
    );
    expect(encPreview.hasEncryptedFiles, isTrue);
    expect(encPreview.entries, isEmpty);
  });

  test('parses SecureCRT XML and INI files', () {
    const crtXml = '''<?xml version="1.0" encoding="UTF-8"?>
<VanDyke version="9.0">
  <key name="Sessions">
    <key name="DC1">
      <key name="CoreRouter">
        <string name="Hostname">172.16.0.1</string>
        <string name="Username">netadmin</string>
        <dword name="[SSH2] Port">2201</dword>
        <string name="Protocol Name">SSH2</string>
        <string name="Identity Filename V2">/Users/alice/.ssh/id_rsa</string>
      </key>
    </key>
  </key>
</VanDyke>''';
    final xmlPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('Sessions.xml', crtXml)],
    );
    expect(xmlPreview.detectedSource, SshImportSource.secureCrt);
    expect(xmlPreview.entries.single.folderPath, ['DC1']);
    expect(
      xmlPreview.entries.single.endpoint!.address,
      'netadmin@172.16.0.1:2201',
    );

    const crtIni = '''
S:"Protocol Name"=SSH2
S:"Hostname"=172.16.0.2
S:"Username"=ops
D:"[SSH2] Port"=000008ae
S:"Identity Filename V2"=~/.ssh/crt_key
''';
    final iniPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('Prod/node01.ini', crtIni)],
    );
    expect(iniPreview.detectedSource, SshImportSource.secureCrt);
    expect(iniPreview.entries.single.folderPath, ['Prod']);
    expect(iniPreview.entries.single.name, 'node01');
    expect(iniPreview.entries.single.endpoint!.address, 'ops@172.16.0.2:2222');
  });

  test('parses WindTerm user.sessions and Electerm bookmark JSON', () {
    const windTermJson = '''[
  {
    "session.group": "Cloud>AWS",
    "session.label": "Bastion",
    "session.port": 2222,
    "session.protocol": "SSH",
    "session.target": "ec2-user@bastion.aws.test",
    "ssh.privateKey": "~/.ssh/aws.pem"
  },
  {
    "session.protocol": "Local",
    "session.label": "Shell"
  }
]''';
    final wtPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('user.sessions', windTermJson)],
    );
    expect(wtPreview.detectedSource, SshImportSource.windTerm);
    expect(wtPreview.skippedNonSshCount, 1);
    expect(wtPreview.entries.single.folderPath, ['Cloud', 'AWS']);
    expect(
      wtPreview.entries.single.endpoint!.address,
      'ec2-user@bastion.aws.test:2222',
    );

    const electermJson = '''{
  "bookmarkGroups": [
    {"id": "g1", "title": "RootGroup", "bookmarkGroupIds": ["g2"]},
    {"id": "g2", "title": "SubGroup", "bookmarkIds": ["b1"]}
  ],
  "bookmarks": [
    {
      "id": "b1",
      "type": "ssh",
      "title": "App Node",
      "host": "10.10.1.5",
      "port": 22,
      "username": "deploy",
      "password": "plain-password",
      "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----\\nabc\\n-----END OPENSSH PRIVATE KEY-----",
      "connectionHoppings": [
        {"host": "jump.example.com", "port": 2200, "username": "jump"}
      ]
    }
  ]
}''';
    final elPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('electerm.json', electermJson)],
    );
    expect(elPreview.detectedSource, SshImportSource.electerm);
    expect(elPreview.entries.single.folderPath, ['RootGroup', 'SubGroup']);
    expect(elPreview.entries.single.plaintextPassword, 'plain-password');
    expect(elPreview.entries.single.endpoint!.inlinePrivateKey, isNotNull);
    expect(
      elPreview.entries.single.jump!.address,
      'jump@jump.example.com:2200',
    );
  });

  test('parses FileZilla, WinSCP, mRemoteNG, SuperPuTTY, and Remmina', () {
    const fileZillaXml = '''<?xml version="1.0" encoding="UTF-8" ?>
<FileZilla3>
  <Servers>
    <Folder expanded="1">Deploy
      <Server>
        <Host>sftp.test</Host>
        <Port>2222</Port>
        <Protocol>1</Protocol>
        <User>uploader</User>
        <Pass encoding="base64">c2VjcmV0</Pass>
        <Name>Assets SFTP</Name>
        <Keyfile>~/.ssh/fz_key</Keyfile>
      </Server>
      <Server>
        <Host>ftp.test</Host>
        <Port>21</Port>
        <Protocol>0</Protocol>
        <Name>Legacy FTP</Name>
      </Server>
    </Folder>
  </Servers>
</FileZilla3>''';
    final fzPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('sitemanager.xml', fileZillaXml)],
    );
    expect(fzPreview.detectedSource, SshImportSource.fileZilla);
    expect(fzPreview.skippedNonSshCount, 1);
    expect(fzPreview.entries.single.folderPath, ['Deploy']);
    expect(fzPreview.entries.single.plaintextPassword, 'secret');

    const winScpIni = '''
[Sessions\\Cloud%2fWeb%2001]
HostName=web01.test
PortNumber=22
UserName=ubuntu
FSProtocol=5
PublicKeyFile=C%3a%5ckeys%5cweb.ppk
''';
    final wsPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('WinSCP.ini', winScpIni)],
    );
    expect(wsPreview.detectedSource, SshImportSource.winScp);
    expect(wsPreview.entries.single.folderPath, ['Cloud']);
    expect(wsPreview.entries.single.name, 'Web 01');
    expect(wsPreview.entries.single.endpoint!.identityFiles, [
      r'C:\keys\web.ppk',
    ]);

    const mRemoteXml = '''<?xml version="1.0" encoding="utf-8"?>
<Connections Name="Connections">
  <Node Name="Cluster" Type="Container">
    <Node Name="NodeA" Type="Connection" Protocol="SSH2" Hostname="10.0.0.8" Port="22" Username="ops" Password="enc" />
    <Node Name="WinA" Type="Connection" Protocol="RDP" Hostname="10.0.0.9" Port="3389" />
  </Node>
</Connections>''';
    final mrPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('confCons.xml', mRemoteXml)],
    );
    expect(mrPreview.detectedSource, SshImportSource.mRemoteNg);
    expect(mrPreview.skippedNonSshCount, 1);
    expect(mrPreview.entries.single.folderPath, ['Cluster']);
    expect(mrPreview.entries.single.hasEncryptedCredential, isTrue);

    const superPuttyXml = '''<?xml version="1.0" encoding="utf-8"?>
<ArrayOfSessionData>
  <SessionData SessionId="Infra/DB/MainDB" SessionName="MainDB" Host="db.local" Port="22" Proto="SSH" Username="dba" />
</ArrayOfSessionData>''';
    final spPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('Sessions.xml', superPuttyXml)],
    );
    expect(spPreview.detectedSource, SshImportSource.superPutty);
    expect(spPreview.entries.single.folderPath, ['Infra', 'DB']);
    expect(spPreview.entries.single.name, 'MainDB');

    const remminaIni = '''
[remmina]
name=Gateway Target
group=DC/Linux
protocol=SSH
server=10.5.0.12:2222
username=sysadmin
ssh_privatekey=~/.ssh/remmina_key
ssh_tunnel_enabled=1
ssh_tunnel_server=jump.dc.test:2200
ssh_tunnel_username=bastion
''';
    final remPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('target.remmina', remminaIni)],
    );
    expect(remPreview.detectedSource, SshImportSource.remmina);
    expect(remPreview.entries.single.folderPath, ['DC', 'Linux']);
    expect(
      remPreview.entries.single.endpoint!.address,
      'sysadmin@10.5.0.12:2222',
    );
    expect(
      remPreview.entries.single.jump!.address,
      'bastion@jump.dc.test:2200',
    );
  });

  test('parses Termius CSV/JSON and generic CSV/JSON', () {
    const termiusCsv = '''
Groups,Label,Tags,Hostname/IP,Protocol,Port,Username,Password
Prod/Web,Front-01,"web;edge",198.51.100.5,ssh,22,deploy,pw123
Prod/Win,Win-01,,198.51.100.6,rdp,3389,admin,
''';
    final csvPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('termius.csv', termiusCsv)],
    );
    expect(csvPreview.detectedSource, SshImportSource.termius);
    expect(csvPreview.skippedNonSshCount, 1);
    expect(csvPreview.entries.single.folderPath, ['Prod', 'Web']);
    expect(csvPreview.entries.single.tags, ['web', 'edge']);
    expect(csvPreview.entries.single.plaintextPassword, 'pw123');

    const termiusJson = '''{
  "groups": [{"id": "g1", "label": "Core"}],
  "hosts": [{"label": "Core-01", "address": "198.51.100.9", "port": 2222, "username": "root", "group": "g1", "protocol": "ssh"}]
}''';
    final jsonPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('export.json', termiusJson)],
    );
    expect(jsonPreview.detectedSource, SshImportSource.termius);
    expect(jsonPreview.entries.single.folderPath, ['Core']);

    const genericJson = '''{
  "servers": [
    {"name": "Termora Box", "host": "192.0.2.55", "port": 22, "username": "root", "group": "Personal"}
  ]
}''';
    final genericPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('hosts.json', genericJson)],
    );
    expect(genericPreview.detectedSource, SshImportSource.genericTable);
    expect(genericPreview.entries.single.folderPath, ['Personal']);
  });

  test('rejects ZIP path traversal and reports encrypted ZIP entries', () {
    final traversalZip = _buildZip([
      (
        name: '../../etc/passwd',
        data: Uint8List.fromList(utf8.encode('root:x:0:0')),
        deflate: false,
        flags: 0,
      ),
    ]);
    expect(() => readZipArchive(traversalZip), throwsFormatException);

    final encryptedZip = _buildZip([
      (
        name: 'secret.xsh',
        data: Uint8List.fromList(utf8.encode('[CONNECTION]\nHost=1.2.3.4')),
        deflate: false,
        flags: 0x0001,
      ),
    ]);
    final preview = parseSshToolImport(
      source: SshImportSource.xshell,
      localUsername: localUser,
      files: [ImportedConfigFile(relativePath: 'enc.xts', bytes: encryptedZip)],
    );
    expect(preview.hasEncryptedFiles, isTrue);
    expect(preview.entries, isEmpty);
  });

  test('audit regressions across parsers, ZIP CJK names, and detection', () {
    // 1. Single-colon host:port must be rejected by ImportedEndpoint.tryCreate.
    expect(
      ImportedEndpoint.tryCreate(
        alias: 'bad',
        hostname: '10.0.0.1:2222',
        username: 'root',
      ),
      isNull,
    );
    // Valid IPv6 with >=2 colons is accepted.
    expect(
      ImportedEndpoint.tryCreate(
        alias: 'v6',
        hostname: '2001:db8::1',
        username: 'root',
      ),
      isNotNull,
    );

    // 2. Tabby file:// private keys and nested groups with parent.
    const tabbyYaml = '''
groups:
  - id: grp-root
    name: Cloud
  - id: grp-sub
    name: Tokyo
    parent: grp-root
profiles:
  - id: p1
    type: ssh
    name: TabbyNode
    group: grp-sub
    options:
      host: tokyo.example.com
      port: 22
      user: ubuntu
      privateKeys:
        - file:///Users/alice/.ssh/id_ed25519
        - file://~/.ssh/backup_key
''';
    final tabbyPreview = parseSshToolImport(
      source: SshImportSource.tabby,
      localUsername: localUser,
      files: [_utf8File('config.yaml', tabbyYaml)],
    );
    expect(tabbyPreview.entries.single.folderPath, ['Cloud', 'Tokyo']);
    expect(tabbyPreview.entries.single.endpoint!.identityFiles, [
      '/Users/alice/.ssh/id_ed25519',
      '~/.ssh/backup_key',
    ]);

    // 3. MobaXterm SFTP (7%) with non-empty field 8 must NOT create jump host.
    const mobaSftp = '''
[Bookmarks]
SftpBox=#130#7%sftp.example.com%22%sftpuser%%-1%-1%%some_sftp_flag%0%0%#
''';
    final mobaPreview = parseSshToolImport(
      source: SshImportSource.mobaxterm,
      localUsername: localUser,
      files: [_utf8File('MobaXterm.mxtsessions', mobaSftp)],
    );
    expect(mobaPreview.entries.single.issue, isNull);
    expect(mobaPreview.entries.single.jump, isNull);

    // 4. PuTTY PortNumber=0 defaults to 22, skips empty-host preset, handles '=' in key.
    const puttyReg = r'''Windows Registry Editor Version 5.00

[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\Solarized%20Theme]
"Colour0"="255,255,255"

[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\ZeroPortBox]
"HostName"="zero.example.com"
"PortNumber"=dword:00000000
"UserName"="ops"
"Note=Custom"="ignored"
"Protocol"="ssh"
''';
    final puttyPreview = parseSshToolImport(
      source: SshImportSource.putty,
      localUsername: localUser,
      files: [_utf8File('putty.reg', puttyReg)],
    );
    expect(puttyPreview.entries, hasLength(1));
    expect(puttyPreview.entries.single.name, 'ZeroPortBox');
    expect(puttyPreview.entries.single.endpoint!.port, 22);

    // 5. WinSCP uppercase %2F and Tunnel=1 jump host.
    const winScpTunnel = '''
[Sessions\\Ops%2FWeb%2001]
HostName=10.0.2.5
PortNumber=22
UserName=deploy
FSProtocol=5
Tunnel=1
TunnelHostName=jump.example.com
TunnelPortNumber=2200
TunnelUserName=bastion
TunnelPublicKeyFile=~/.ssh/jump_key
''';
    final winScpPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('WinSCP.ini', winScpTunnel)],
    );
    expect(winScpPreview.detectedSource, SshImportSource.winScp);
    expect(winScpPreview.entries.single.folderPath, ['Ops']);
    expect(
      winScpPreview.entries.single.jump!.address,
      'bastion@jump.example.com:2200',
    );
    expect(winScpPreview.entries.single.jump!.identityFiles, [
      '~/.ssh/jump_key',
    ]);

    // 6. FinalShell directory tolerates an unrelated corrupt JSON file.
    final fsPreview = parseSshToolImport(
      source: SshImportSource.finalShell,
      localUsername: localUser,
      files: [
        _utf8File('broken.json', '{not valid json'),
        _utf8File(
          'ok_connect_config.json',
          '{"name":"FS-OK","host":"10.0.3.1","port":22,"user_name":"root","conection_type":100}',
        ),
      ],
    );
    expect(fsPreview.entries, hasLength(1));
    expect(fsPreview.entries.single.name, 'FS-OK');

    // 7. SecureCRT XML skips __FolderData__ and empty-hostname template keys.
    const crtXml = '''<?xml version="1.0" encoding="UTF-8"?>
<VanDyke version="9.0">
  <key name="Sessions">
    <key name="__FolderData__">
      <string name="Protocol Name">SSH2</string>
    </key>
    <key name="EmptyTemplate">
      <string name="Hostname"></string>
      <string name="Protocol Name">SSH2</string>
    </key>
    <key name="LiveNode">
      <string name="Hostname">10.0.4.1</string>
      <string name="Protocol Name">SSH2</string>
    </key>
  </key>
</VanDyke>''';
    final crtPreview = parseSshToolImport(
      source: SshImportSource.secureCrt,
      localUsername: localUser,
      files: [_utf8File('Sessions.xml', crtXml)],
    );
    expect(crtPreview.entries, hasLength(1));
    expect(crtPreview.entries.single.name, 'LiveNode');

    // 8. Generic single-host JSON routes to genericTable with plaintextPassword.
    const singleGenericJson =
        '{"name":"SingleHost","host":"10.0.5.1","port":2222,"username":"ops","password":"clear-pw"}';
    final singleGenericPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [_utf8File('host.json', singleGenericJson)],
    );
    expect(singleGenericPreview.detectedSource, SshImportSource.genericTable);
    expect(singleGenericPreview.entries.single.plaintextPassword, 'clear-pw');

    // 9. Mixed-file directory does not let a stray .yaml misroute FinalShell.
    final mixedPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [
        _utf8File('notes.yaml', 'unrelated: true'),
        _utf8File(
          '1_connect_config.json',
          '{"name":"FS-Mix","host":"10.0.6.1","port":22,"user_name":"root","conection_type":100}',
        ),
      ],
    );
    expect(mixedPreview.detectedSource, SshImportSource.finalShell);
    expect(mixedPreview.entries.single.name, 'FS-Mix');

    // 10. ZIP UTF-8 CJK filename without bit 11 + skips unrelated binary entry + rejects drive letter.
    final cjkZip = _buildZip([
      (
        name: '生产环境/网关.xsh',
        data: Uint8List.fromList(
          utf8.encode('[CONNECTION]\nProtocol=SSH\nHost=10.0.7.1\nPort=22\n'),
        ),
        deflate: true,
        flags: 0,
      ),
      (
        name: 'assets/icon.bin',
        data: Uint8List.fromList([0, 1, 2, 3]),
        deflate: false,
        flags: 0x0001, // encrypted unrelated binary ignored by entryFilter
      ),
    ], forceUtf8Flag: false);
    final cjkPreview = parseSshToolImport(
      source: SshImportSource.auto,
      localUsername: localUser,
      files: [ImportedConfigFile(relativePath: 'cjk.xts', bytes: cjkZip)],
    );
    expect(cjkPreview.detectedSource, SshImportSource.xshell);
    expect(cjkPreview.entries.single.folderPath, ['生产环境']);
    expect(cjkPreview.entries.single.name, '网关');
    expect(cjkPreview.hasEncryptedFiles, isFalse);

    final driveZip = _buildZip([
      (
        name: r'C:\Windows\test.xsh',
        data: Uint8List.fromList(utf8.encode('[CONNECTION]\nHost=1.2.3.4')),
        deflate: false,
        flags: 0,
      ),
    ]);
    expect(() => readZipArchive(driveZip), throwsFormatException);
  });

  test('parses multi-hop jump chains across OpenSSH, MobaXterm, Tabby, Electerm, and CSV', () {
    // 1. OpenSSH multi-hop (comma + recursive) via unified dispatcher.
    const sshConfig = '''
Host hop1
  HostName 10.0.0.1
  User u1
  IdentityFile ~/.ssh/hop1
Host hop2
  HostName 10.0.0.2
  User u2
  Port 2202
  ProxyJump hop1
Host target
  HostName 10.0.0.3
  User app
  ProxyJump hop2
Host cycleA
  HostName 10.0.0.4
  ProxyJump cycleB
Host cycleB
  HostName 10.0.0.5
  ProxyJump cycleA
''';
    final openSsh = parseSshToolImport(
      source: SshImportSource.openSsh,
      localUsername: localUser,
      files: [_utf8File('config', sshConfig)],
    );
    final openSshByName = {for (final e in openSsh.entries) e.name: e};
    expect(openSshByName['target']!.issue, isNull);
    expect(openSshByName['target']!.jumps.map((h) => h.address), [
      'u1@10.0.0.1:22',
      'u2@10.0.0.2:2202',
    ]);
    expect(openSshByName['target']!.jumps.first.identityFiles, ['~/.ssh/hop1']);
    expect(
      openSshByName['cycleA']!.issue,
      ImportedServiceIssue.unsupportedProxy,
    );

    // 2. MobaXterm multi-hop with per-hop keys and >5 hop rejection.
    const moba = r'''
[Bookmarks]
TwoHop=#109#0%10.0.1.5%22%dba%%-1%-1%%hop1__PIPE__hop2%2201__PIPE__2202%u1__PIPE__u2%%0%0%~/.ssh/db%~/.ssh/k1__PIPE__~/.ssh/k2#
SixHop=#109#0%10.0.1.6%22%dba%%-1%-1%%h1__PIPE__h2__PIPE__h3__PIPE__h4__PIPE__h5__PIPE__h6%22%u1%#
''';
    final mobaPreview = parseSshToolImport(
      source: SshImportSource.mobaxterm,
      localUsername: localUser,
      files: [_utf8File('MobaXterm.mxtsessions', moba)],
    );
    expect(mobaPreview.entries[0].issue, isNull);
    expect(mobaPreview.entries[0].jumps.map((h) => h.address), [
      'u1@hop1:2201',
      'u2@hop2:2202',
    ]);
    expect(mobaPreview.entries[0].jumps[0].identityFiles, ['~/.ssh/k1']);
    expect(mobaPreview.entries[0].jumps[1].identityFiles, ['~/.ssh/k2']);
    expect(mobaPreview.entries[1].issue, ImportedServiceIssue.unsupportedProxy);

    // 3. Tabby chained jumpHost profiles and cycle rejection.
    const tabby = '''
profiles:
  - id: b1
    type: ssh
    name: Outer
    options:
      host: outer.test
      port: 2201
      user: u1
  - id: b2
    type: ssh
    name: Inner
    options:
      host: inner.test
      port: 2202
      user: u2
      jumpHost: b1
  - id: app
    type: ssh
    name: App
    options:
      host: app.test
      user: app
      jumpHost: b2
  - id: cyc1
    type: ssh
    name: Cyc1
    options:
      host: c1.test
      jumpHost: cyc2
  - id: cyc2
    type: ssh
    name: Cyc2
    options:
      host: c2.test
      jumpHost: cyc1
''';
    final tabbyPreview = parseSshToolImport(
      source: SshImportSource.tabby,
      localUsername: localUser,
      files: [_utf8File('config.yaml', tabby)],
    );
    final tabbyByName = {for (final e in tabbyPreview.entries) e.name: e};
    expect(tabbyByName['App']!.issue, isNull);
    expect(tabbyByName['App']!.jumps.map((h) => h.address), [
      'u1@outer.test:2201',
      'u2@inner.test:2202',
    ]);
    expect(tabbyByName['Cyc1']!.issue, ImportedServiceIssue.unsupportedProxy);

    // 4. Electerm multi-hop connectionHoppings and >5 hop rejection.
    const electerm = '''{
  "bookmarks": [
    {
      "id": "b1",
      "type": "ssh",
      "title": "ChainBox",
      "host": "10.10.1.9",
      "port": 22,
      "username": "app",
      "connectionHoppings": [
        {"host": "hop1.test", "port": 2201, "username": "u1", "privateKeyPath": "~/.ssh/h1"},
        {"host": "hop2.test", "port": 2202, "username": "u2"}
      ]
    },
    {
      "id": "b2",
      "type": "ssh",
      "title": "TooDeep",
      "host": "10.10.1.10",
      "port": 22,
      "username": "app",
      "connectionHoppings": [
        {"host": "h1.test"}, {"host": "h2.test"}, {"host": "h3.test"},
        {"host": "h4.test"}, {"host": "h5.test"}, {"host": "h6.test"}
      ]
    },
    {
      "id": "b3",
      "type": "ssh",
      "title": "InvalidHops",
      "host": "10.10.1.11",
      "connectionHoppings": "invalid jump list"
    }
  ]
}''';
    final elPreview = parseSshToolImport(
      source: SshImportSource.electerm,
      localUsername: localUser,
      files: [_utf8File('electerm.json', electerm)],
    );
    expect(elPreview.entries[2].issue, ImportedServiceIssue.unsupportedProxy);
    expect(elPreview.entries[0].issue, isNull);
    expect(elPreview.entries[0].jumps.map((h) => h.address), [
      'u1@hop1.test:2201',
      'u2@hop2.test:2202',
    ]);
    expect(elPreview.entries[0].jumps.first.identityFiles, ['~/.ssh/h1']);
    expect(elPreview.entries[1].issue, ImportedServiceIssue.unsupportedProxy);

    // 5. Generic CSV comma-separated ProxyJump, none, and >5 hop rejection.
    const csv = '''
Label,Hostname,Port,Username,ProxyJump
App,10.20.0.5,22,app,"u1@hop1.test:2201,u2@hop2.test:2202"
Direct,10.20.0.6,22,app,none
TooMany,10.20.0.7,22,app,"h1,h2,h3,h4,h5,h6"
''';
    final csvPreview = parseSshToolImport(
      source: SshImportSource.genericTable,
      localUsername: localUser,
      files: [_utf8File('hosts.csv', csv)],
    );
    expect(csvPreview.entries[0].issue, isNull);
    expect(csvPreview.entries[0].jumps.map((h) => h.address), [
      'u1@hop1.test:2201',
      'u2@hop2.test:2202',
    ]);
    expect(csvPreview.entries[1].issue, isNull);
    expect(csvPreview.entries[1].jumps, isEmpty);
    expect(csvPreview.entries[2].issue, ImportedServiceIssue.unsupportedProxy);
  });
}
