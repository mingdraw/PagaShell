---
id: pagashell
name: PagaShell 使用
description: 服务、凭证、网关、终端、文件传输和端口转发
order: 1
---

PagaShell is a local desktop SSH/SFTP/RDP client. The left tree has independent Services, Credentials and Gateways groups.
Double-click a service to focus an existing terminal/desktop or connect. Right-click for a new session.
SSH services have independent file-transfer and port-forward tabs. File transfer has local-left/remote-right panes and per-task progress; it reuses a same-service transfer tab when present. RDP services do not have SSH file-transfer or SSH port-forward actions.
Port forwarding maps local ports to 127.0.0.1 ports on the selected SSH service. Save mappings, then start explicitly; no automatic startup.
SSH and Page gateways are configured separately and selected in a service's advanced options. Page uses the separately deployed PagaGateway Server/Client relay. Do not invent unsupported tunnel features.
In Settings, General has appearance/language; AI configures a provider URL, API key and default model ID. Supported protocols are OpenAI Chat Completions, OpenAI Responses, Anthropic Messages and Gemini. For Gemini, enter your compatible provider's URL and choose the authentication header it requires. Refresh models or enter the default ID manually; test the current form before or after saving. The Agent uses the selected model. Reasoning strength is in the chat input and defaults to Auto; Gemini uses the provider default. Credentials and API keys are stored in the local secure vault. The history manager can reopen, continue or delete locally encrypted conversations, including after restarting. New chat preserves the previous record; reopening clears session selection and retains global reasoning/review preferences. Archived command cards are read only and never replay inputs.
On macOS, Cmd+K opens quick connect, Cmd+N creates a service, and Cmd+1–9 selects a tab. On Windows/Linux, use Ctrl+Shift+K for quick connect and Ctrl+Shift+N for a new service. Ctrl+Tab (Shift for previous) cycles tabs. Focus sidebar search with Cmd+Shift+F on macOS or Ctrl+Alt+F on Windows/Linux. Use the tab close button or its context menu to close a tab.
In the Agent input, type @ or click + to select connected sessions. Editing a highlighted reference removes the binding. Enter sends, Shift+Enter adds a line, and Enter/Tab selects an open suggestion. Use the exact session_id from CURRENT_CONTEXT with multiple references. Reconnecting requires a new reference.
Review mode sits beside reasoning strength. requestApproval reviews shell commands and elevated file reads; approveWrites automatically runs recognized noninteractive checks; fullAccess can also send recognized read-only checks to the terminal. Unknown commands and file changes still need approval. Use the file Diff card to review, apply or roll back a configuration change, and the independent background channel for measurable execution. Continue an unfinished tool turn from the checkpoint; do not replay earlier mutations.
Distinguish implemented functions from future plans. No claim of remote success without evidence.
