enum SettingsTab {
  general('通用', '外观主题、界面语言与关闭行为'),
  terminal('终端', '终端预览、字体配色与断开行为'),
  rdp('RDP', '远程桌面性能与硬件渲染选项'),
  shortcuts('快捷键', '查看和自定义各工作区的快捷键'),
  quickCommands('常用指令', '管理自定义分组、运维命令与排序'),
  proxy('代理', '配置应用内网络请求的代理方式'),
  ai('AI', '配置外部大模型 API 与本地 MCP 服务'),
  dataMigration('数据与迁移', '备份配置和导入常见 SSH 工具的服务'),
  security('安全', '管理 SSH 主机指纹与 RDP 证书信任'),
  experimental('实验性', '按需试用开发中的功能'),
  about('关于', '版本信息、项目主页与软件更新');

  const SettingsTab(this.label, this.description);

  final String label;
  final String description;
}
