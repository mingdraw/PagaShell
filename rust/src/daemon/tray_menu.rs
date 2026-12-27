//! Localized tray menu state for the desktop window's native tray.
use serde::{Deserialize, Serialize};

use super::{
    proxy::{GlobalProxyPhase, TakeoverPhase},
    state::DaemonState,
};

pub(crate) const ACTION_SHOW_WINDOW: &str = "window.show";
pub(crate) const ACTION_HIDE_WINDOW: &str = "window.hide";
pub(crate) const ACTION_STOP_ALL_FORWARDS: &str = "forward.stopAll";
pub(crate) const ACTION_GLOBAL_FORWARD_OPEN_CENTER: &str = "forward.global.openCenter";
pub(crate) const GLOBAL_FORWARD_SERVICE_PREFIX: &str = "forward.global.service:";
pub(crate) const ACTION_OPEN_X11_CENTER: &str = "x11.openCenter";
pub(crate) const ACTION_STOP_ALL_X11: &str = "x11.stopAll";
pub(crate) const X11_START_PREFIX: &str = "x11.start:";
pub(crate) const X11_STOP_PREFIX: &str = "x11.stop:";
pub(crate) const ACTION_STOP_ALL_PROXIES: &str = "proxy.stopAll";
pub(crate) const ACTION_GLOBAL_PROXY_TOGGLE: &str = "proxy.global.toggle";
pub(crate) const ACTION_GLOBAL_PROXY_OPEN_CENTER: &str = "proxy.global.openCenter";
pub(crate) const ACTION_GLOBAL_PROXY_TOGGLE_SYSTEM_PROXY: &str = "proxy.global.toggleSystemProxy";
pub(crate) const ACTION_GLOBAL_PROXY_TOGGLE_TUN: &str = "proxy.global.toggleTun";
pub(crate) const GLOBAL_PROXY_GATEWAY_PREFIX: &str = "proxy.global.gateway:";
pub(crate) const ACTION_QUICK_CONNECT: &str = "action.quickConnect";
pub(crate) const ACTION_SETTINGS: &str = "action.settings";
pub(crate) const ACTION_TOGGLE_MINIMIZE_TO_TRAY: &str = "setting.minimizeToTray";
pub(crate) const ACTION_QUIT: &str = "app.quit";
pub(crate) const SESSION_FOCUS_PREFIX: &str = "session.focus:";

const MAX_LISTED_INTERACTIVE_SESSIONS: usize = 12;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[repr(u8)]
pub(crate) enum TrayMenuItemKind {
    Normal = 0,
    Checkbox = 1,
    Separator = 2,
    Submenu = 3,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TrayMenuItem {
    pub id: Option<String>,
    pub label: String,
    pub kind: TrayMenuItemKind,
    pub enabled: bool,
    pub checked: bool,
    pub children: Vec<TrayMenuItem>,
}

impl TrayMenuItem {
    fn action(id: impl Into<String>, label: impl Into<String>, enabled: bool) -> Self {
        Self {
            id: Some(id.into()),
            label: label.into(),
            kind: TrayMenuItemKind::Normal,
            enabled,
            checked: false,
            children: Vec::new(),
        }
    }

    fn info(label: impl Into<String>) -> Self {
        Self {
            id: None,
            label: label.into(),
            kind: TrayMenuItemKind::Normal,
            enabled: false,
            checked: false,
            children: Vec::new(),
        }
    }

    fn checkbox(
        id: impl Into<String>,
        label: impl Into<String>,
        checked: bool,
        enabled: bool,
    ) -> Self {
        Self {
            id: Some(id.into()),
            label: label.into(),
            kind: TrayMenuItemKind::Checkbox,
            enabled,
            checked,
            children: Vec::new(),
        }
    }

    fn separator() -> Self {
        Self {
            id: None,
            label: String::new(),
            kind: TrayMenuItemKind::Separator,
            enabled: false,
            checked: false,
            children: Vec::new(),
        }
    }

    fn submenu(label: impl Into<String>, children: Vec<TrayMenuItem>) -> Self {
        Self {
            id: None,
            label: label.into(),
            kind: TrayMenuItemKind::Submenu,
            enabled: true,
            checked: false,
            children,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TrayMenuState {
    pub tooltip: String,
    pub has_active_services: bool,
    pub items: Vec<TrayMenuItem>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Lang {
    ZhCn,
    ZhTw,
    EnUs,
}

impl Lang {
    pub(super) fn from_code(code: &str) -> Self {
        let lower = code.trim().to_ascii_lowercase();
        if lower.starts_with("en") {
            Self::EnUs
        } else if lower.contains("tw") || lower.contains("hant") || lower.contains("hk") {
            Self::ZhTw
        } else {
            Self::ZhCn
        }
    }

    pub(super) fn tr<'a>(self, zh_cn: &'a str, zh_tw: &'a str, en: &'a str) -> &'a str {
        match self {
            Self::ZhCn => zh_cn,
            Self::ZhTw => zh_tw,
            Self::EnUs => en,
        }
    }

    fn count_str(self, zh_cn: &str, zh_tw: &str, en: &str, count: usize) -> String {
        self.tr(zh_cn, zh_tw, en)
            .replace("@count", &count.to_string())
    }
}

pub(crate) fn build_tray_menu(state: &DaemonState) -> TrayMenuState {
    let lang = Lang::from_code(&state.settings.language_code);
    let services = &state.services;

    let active_proxies: Vec<_> = state
        .ui_sessions
        .iter()
        .filter(|s| s.kind == "dynamicProxy" && (is_alive(&s.phase) || s.needs_proxy_cleanup))
        .collect();
    let interactive_sessions: Vec<_> = state
        .ui_sessions
        .iter()
        .filter(|s| {
            s.kind != "portForward"
                && s.kind != "dynamicProxy"
                && s.kind != "publicKeyDeploy"
                && !is_tool_kind(&s.kind)
                && is_alive(&s.phase)
        })
        .collect();

    let session_x11_count = state
        .ui_sessions
        .iter()
        .filter(|s| s.is_x11_forwarding)
        .count();
    let x11_count = services.x11_running.max(session_x11_count);
    let forward_running = services.port_forward_running;
    let use_global_proxy = services.proxy_configured && active_proxies.is_empty();
    let global_proxy_running =
        use_global_proxy && services.proxy_phase == Some(GlobalProxyPhase::Running);

    let mut tooltip_parts = Vec::new();
    if forward_running > 0 {
        tooltip_parts.push(lang.count_str(
            "端口转发 · @count 服务",
            "連接埠轉送 · @count 服務",
            "Forwarding · @count services",
            forward_running,
        ));
    }
    if x11_count > 0 {
        tooltip_parts.push(lang.count_str(
            "X11 转发 · @count 服务",
            "X11 轉送 · @count 個服務",
            "X11 Forwarding · @count",
            x11_count,
        ));
    }
    if global_proxy_running {
        if services.proxy_gateways_connected > 0 {
            tooltip_parts.push(lang.count_str(
                "动态代理 · @count 网关",
                "動態代理 · @count 閘道器",
                "Proxy · @count gateways",
                services.proxy_gateways_connected,
            ));
        } else {
            tooltip_parts.push(lang.tr("动态代理", "動態代理", "Dynamic proxy").to_owned());
        }
    } else if !active_proxies.is_empty() {
        tooltip_parts.push(lang.count_str(
            "动态代理 @count",
            "動態代理 @count",
            "Proxies @count",
            active_proxies.len(),
        ));
    }
    if !interactive_sessions.is_empty() {
        tooltip_parts.push(lang.count_str(
            "会话 @count",
            "工作階段 @count",
            "Sessions @count",
            interactive_sessions.len(),
        ));
    }

    let hidden_or_detached = !state.ui_visible();
    let tooltip = if !tooltip_parts.is_empty() {
        format!("PagaShell · {}", tooltip_parts.join(" · "))
    } else if hidden_or_detached {
        format!(
            "PagaShell · {}",
            lang.tr("后台运行中", "背景執行中", "Running in background")
        )
    } else {
        "PagaShell".to_owned()
    };

    let has_active_services =
        forward_running > 0 || x11_count > 0 || global_proxy_running || !active_proxies.is_empty();

    let mut items = Vec::new();
    if hidden_or_detached {
        items.push(TrayMenuItem::action(
            ACTION_SHOW_WINDOW,
            lang.tr("显示 PagaShell", "顯示 PagaShell", "Show PagaShell"),
            true,
        ));
    } else {
        items.push(TrayMenuItem::action(
            ACTION_HIDE_WINDOW,
            lang.tr("隐藏到托盘", "隱藏到系統匣", "Hide to Tray"),
            true,
        ));
    }
    items.push(TrayMenuItem::separator());

    if services.port_forward_configured {
        items.push(build_forward_menu(lang, services));
    } else {
        items.push(TrayMenuItem::info(lang.tr(
            "端口转发：未运行",
            "連接埠轉送：未執行",
            "Port Forwards: Idle",
        )));
    }

    if services.x11_supported {
        items.push(build_x11_menu(lang, services, x11_count));
    }

    if use_global_proxy {
        items.push(build_global_proxy_menu(lang, services));
    } else if active_proxies.is_empty() {
        items.push(TrayMenuItem::info(lang.tr(
            "动态代理：未运行",
            "動態代理：未執行",
            "Dynamic Proxy: Idle",
        )));
    } else {
        items.push(build_legacy_proxy_menu(lang, &active_proxies));
    }

    if !interactive_sessions.is_empty() {
        items.push(build_sessions_menu(lang, &interactive_sessions));
    }

    items.push(TrayMenuItem::separator());
    items.push(TrayMenuItem::action(
        ACTION_QUICK_CONNECT,
        lang.tr("快速连接…", "快速連線…", "Quick Connect…"),
        true,
    ));
    items.push(TrayMenuItem::action(
        ACTION_SETTINGS,
        lang.tr("设置…", "設定…", "Settings…"),
        true,
    ));
    items.push(TrayMenuItem::checkbox(
        ACTION_TOGGLE_MINIMIZE_TO_TRAY,
        lang.tr(
            "关闭时最小化到托盘",
            "關閉時最小化到系統匣",
            "Minimize to tray on close",
        ),
        state.settings.minimize_to_tray_on_close,
        !state.settings.saving_minimize_to_tray_on_close,
    ));
    items.push(TrayMenuItem::separator());
    items.push(TrayMenuItem::action(
        ACTION_QUIT,
        lang.tr("退出 PagaShell", "退出 PagaShell", "Quit PagaShell"),
        true,
    ));

    TrayMenuState {
        tooltip,
        has_active_services,
        items,
    }
}

fn build_forward_menu(lang: Lang, s: &super::state::RunningServiceSummary) -> TrayMenuItem {
    let active_count = s.port_forward_running + s.port_forward_busy;
    let header = if s.port_forward_running > 0 {
        lang.count_str(
            "端口转发（运行中 · @count 服务）",
            "連接埠轉送（執行中 · @count 服務）",
            "Port Forwarding (Running · @count services)",
            s.port_forward_running,
        )
    } else if s.port_forward_busy > 0 {
        lang.tr(
            "端口转发（连接中）",
            "連接埠轉送（連線中）",
            "Port Forwarding (Connecting)",
        )
        .to_owned()
    } else {
        lang.tr(
            "端口转发（未运行）",
            "連接埠轉送（未執行）",
            "Port Forwarding (Stopped)",
        )
        .to_owned()
    };
    let mut children: Vec<TrayMenuItem> = s
        .port_forward_entries
        .iter()
        .map(|entry| {
            TrayMenuItem::checkbox(
                format!("{GLOBAL_FORWARD_SERVICE_PREFIX}{}", entry.host_id),
                &entry.label,
                entry.checked,
                entry.enabled,
            )
        })
        .collect();
    if s.port_forward_overflow > 0 {
        children.push(TrayMenuItem::info(lang.count_str(
            "还有 @count 项…",
            "還有 @count 項…",
            "@count more…",
            s.port_forward_overflow,
        )));
    }
    if !s.port_forward_entries.is_empty() {
        children.push(TrayMenuItem::separator());
    }
    if active_count > 0 {
        let stop_label = if active_count == 1 {
            lang.tr(
                "停止此端口转发",
                "停止此連接埠轉送",
                "Stop This Port Forward",
            )
        } else {
            lang.tr(
                "停止全部端口转发",
                "停止全部連接埠轉送",
                "Stop All Port Forwards",
            )
        };
        children.push(TrayMenuItem::action(
            ACTION_STOP_ALL_FORWARDS,
            stop_label,
            true,
        ));
    }
    children.push(TrayMenuItem::action(
        ACTION_GLOBAL_FORWARD_OPEN_CENTER,
        lang.tr("打开端口转发…", "開啟連接埠轉送…", "Open Port Forwarding…"),
        true,
    ));
    TrayMenuItem::submenu(header, children)
}

fn build_x11_menu(
    lang: Lang,
    s: &super::state::RunningServiceSummary,
    count: usize,
) -> TrayMenuItem {
    let header = if count > 0 && !s.x11_interrupted {
        lang.count_str(
            "X11 转发（运行中 · @count 服务）",
            "X11 轉送（執行中 · @count 個服務）",
            "X11 Forwarding (Running · @count)",
            count,
        )
    } else if count == 0 && s.x11_busy {
        lang.tr(
            "X11 转发（连接中）",
            "X11 轉送（連線中）",
            "X11 Forwarding (Connecting)",
        )
        .to_owned()
    } else if s.x11_has_terminals {
        lang.tr(
            "X11 转发（连接异常）",
            "X11 轉送（連線異常）",
            "X11 Forwarding (Connection issue)",
        )
        .to_owned()
    } else {
        lang.tr(
            "X11 转发（未运行）",
            "X11 轉送（未執行）",
            "X11 Forwarding (Stopped)",
        )
        .to_owned()
    };
    let mut children: Vec<TrayMenuItem> = s
        .x11_entries
        .iter()
        .map(|entry| {
            let prefix = if entry.is_stop {
                X11_STOP_PREFIX
            } else {
                X11_START_PREFIX
            };
            TrayMenuItem::checkbox(
                format!("{prefix}{}", entry.id),
                &entry.label,
                entry.checked,
                entry.enabled,
            )
        })
        .collect();
    if s.x11_overflow > 0 {
        children.push(TrayMenuItem::info(lang.count_str(
            "还有 @count 项…",
            "還有 @count 項…",
            "@count more…",
            s.x11_overflow,
        )));
    }
    if !s.x11_entries.is_empty() {
        children.push(TrayMenuItem::separator());
    }
    if count > 0 || s.x11_busy {
        children.push(TrayMenuItem::action(
            ACTION_STOP_ALL_X11,
            lang.tr(
                "停止全部 X11 转发",
                "停止全部 X11 轉送",
                "Stop All X11 Forwarding",
            ),
            true,
        ));
    }
    children.push(TrayMenuItem::action(
        ACTION_OPEN_X11_CENTER,
        lang.tr("打开 X11 转发…", "開啟 X11 轉送…", "Open X11 Forwarding…"),
        true,
    ));
    TrayMenuItem::submenu(header, children)
}

fn build_global_proxy_menu(lang: Lang, s: &super::state::RunningServiceSummary) -> TrayMenuItem {
    let phase = s.proxy_phase.unwrap_or_default();
    let system = s.proxy_system_phase.unwrap_or_default();
    let tun = s.proxy_tun_phase.unwrap_or_default();
    let needs_restore = s.proxy_needs_restore();
    let header = if needs_restore {
        lang.tr(
            "动态代理（待恢复）",
            "動態代理（待恢復）",
            "Dynamic Proxy (Restore Needed)",
        )
        .to_owned()
    } else {
        match phase {
            GlobalProxyPhase::Starting => lang
                .tr(
                    "动态代理（启动中）",
                    "動態代理（啟動中）",
                    "Dynamic Proxy (Starting)",
                )
                .to_owned(),
            GlobalProxyPhase::Stopping => lang
                .tr(
                    "动态代理（停止中）",
                    "動態代理（停止中）",
                    "Dynamic Proxy (Stopping)",
                )
                .to_owned(),
            GlobalProxyPhase::Running => {
                if s.proxy_gateways_failed > 0 {
                    lang.count_str(
                        "动态代理（运行中 · @count 异常）",
                        "動態代理（執行中 · @count 異常）",
                        "Dynamic Proxy (Running · @count failed)",
                        s.proxy_gateways_failed,
                    )
                } else if s.proxy_gateways_connected > 0 {
                    lang.count_str(
                        "动态代理（运行中 · @count 网关）",
                        "動態代理（執行中 · @count 閘道器）",
                        "Dynamic Proxy (Running · @count gateways)",
                        s.proxy_gateways_connected,
                    )
                } else {
                    lang.tr(
                        "动态代理（运行中）",
                        "動態代理（執行中）",
                        "Dynamic Proxy (Running)",
                    )
                    .to_owned()
                }
            }
            _ => lang
                .tr(
                    "动态代理（未运行）",
                    "動態代理（未執行）",
                    "Dynamic Proxy (Stopped)",
                )
                .to_owned(),
        }
    };

    let mut ports = Vec::new();
    if let Some(p) = s.proxy_http_port {
        ports.push(format!("HTTP :{p}"));
    }
    if let Some(p) = s.proxy_socks_port {
        ports.push(format!("SOCKS5 :{p}"));
    }
    let status_line = if needs_restore {
        lang.tr(
            "状态：系统代理或虚拟网卡待恢复",
            "狀態：系統代理或虛擬網路卡待恢復",
            "Status: System proxy or virtual adapter needs restore",
        )
        .to_owned()
    } else {
        match phase {
            GlobalProxyPhase::Starting => lang
                .tr("状态：正在启动…", "狀態：正在啟動…", "Status: Starting…")
                .to_owned(),
            GlobalProxyPhase::Stopping => lang
                .tr("状态：正在停止…", "狀態：正在停止…", "Status: Stopping…")
                .to_owned(),
            GlobalProxyPhase::Running => {
                let base = lang.tr("状态：运行中", "狀態：執行中", "Status: Running");
                if ports.is_empty() {
                    base.to_owned()
                } else {
                    format!("{base}（{}）", ports.join(" · "))
                }
            }
            _ => lang
                .tr("状态：未运行", "狀態：未執行", "Status: Stopped")
                .to_owned(),
        }
    };

    let sys_label = match system {
        TakeoverPhase::Active => lang.tr(
            "系统代理：已启用",
            "系統代理：已啟用",
            "System Proxy: Enabled",
        ),
        TakeoverPhase::Enabling => lang.tr(
            "系统代理：启用中",
            "系統代理：啟用中",
            "System Proxy: Enabling",
        ),
        TakeoverPhase::Disabling => lang.tr(
            "系统代理：关闭中",
            "系統代理：關閉中",
            "System Proxy: Disabling",
        ),
        TakeoverPhase::RestoreFailed => lang.tr(
            "系统代理：恢复失败",
            "系統代理：恢復失敗",
            "System Proxy: Restore Failed",
        ),
        _ if phase == GlobalProxyPhase::Running => {
            lang.tr("系统代理：未启用", "系統代理：未啟用", "System Proxy: Off")
        }
        _ => lang.tr("系统代理", "系統代理", "System Proxy"),
    };

    let tun_label = match tun {
        TakeoverPhase::Active => lang.tr(
            "虚拟网卡模式：已启用",
            "虛擬網路卡模式：已啟用",
            "Virtual Adapter Mode: Enabled",
        ),
        TakeoverPhase::Enabling => lang.tr(
            "虚拟网卡模式：启用中",
            "虛擬網路卡模式：啟用中",
            "Virtual Adapter Mode: Enabling",
        ),
        TakeoverPhase::Disabling => lang.tr(
            "虚拟网卡模式：关闭中",
            "虛擬網路卡模式：關閉中",
            "Virtual Adapter Mode: Disabling",
        ),
        TakeoverPhase::RestoreFailed => lang.tr(
            "虚拟网卡模式：恢复失败",
            "虛擬網路卡模式：恢復失敗",
            "Virtual Adapter Mode: Restore Failed",
        ),
        _ if !s.proxy_tun_installed => lang.tr(
            "虚拟网卡模式：未安装",
            "虛擬網路卡模式：未安裝",
            "Virtual Adapter Mode: Not Installed",
        ),
        _ if phase == GlobalProxyPhase::Running => lang.tr(
            "虚拟网卡模式：未启用",
            "虛擬網路卡模式：未啟用",
            "Virtual Adapter Mode: Off",
        ),
        _ => lang.tr(
            "虚拟网卡模式",
            "虛擬網路卡模式",
            "Virtual network adapter mode",
        ),
    };

    let toggle_label = if needs_restore {
        lang.tr(
            "重试停止动态代理",
            "重試停止動態代理",
            "Retry Stop Dynamic Proxy",
        )
    } else {
        match phase {
            GlobalProxyPhase::Running => {
                lang.tr("停止动态代理", "停止動態代理", "Stop dynamic proxy")
            }
            GlobalProxyPhase::Starting => lang.tr("取消启动", "取消啟動", "Cancel Start"),
            GlobalProxyPhase::Stopping => lang.tr("正在停止…", "正在停止…", "Stopping…"),
            _ => lang.tr("启动动态代理", "啟動動態代理", "Start Dynamic Proxy"),
        }
    };

    let mut children = vec![
        TrayMenuItem::info(status_line),
        TrayMenuItem::separator(),
        TrayMenuItem::checkbox(
            ACTION_GLOBAL_PROXY_TOGGLE_SYSTEM_PROXY,
            sys_label,
            s.proxy_system_enabled,
            s.proxy_system_supported && !system.is_busy() && !phase.is_busy(),
        ),
        TrayMenuItem::checkbox(
            ACTION_GLOBAL_PROXY_TOGGLE_TUN,
            tun_label,
            s.proxy_tun_enabled,
            s.proxy_tun_supported
                && !tun.is_busy()
                && !phase.is_busy()
                && (s.proxy_tun_enabled || (s.proxy_tun_installed && s.proxy_http_port.is_some())),
        ),
    ];

    if !s.proxy_gateways.is_empty() {
        children.push(TrayMenuItem::separator());
        for gw in &s.proxy_gateways {
            children.push(TrayMenuItem::checkbox(
                format!("{GLOBAL_PROXY_GATEWAY_PREFIX}{}", gw.gateway_id),
                &gw.label,
                gw.checked,
                gw.enabled,
            ));
        }
        if s.proxy_gateways_overflow > 0 {
            children.push(TrayMenuItem::info(lang.count_str(
                "还有 @count 项…",
                "還有 @count 項…",
                "@count more…",
                s.proxy_gateways_overflow,
            )));
        }
    }

    children.push(TrayMenuItem::separator());
    children.push(TrayMenuItem::action(
        ACTION_GLOBAL_PROXY_OPEN_CENTER,
        lang.tr("打开动态代理…", "開啟動態代理…", "Open Dynamic Proxy…"),
        true,
    ));
    children.push(TrayMenuItem::action(
        ACTION_GLOBAL_PROXY_TOGGLE,
        toggle_label,
        phase != GlobalProxyPhase::Stopping,
    ));
    TrayMenuItem::submenu(header, children)
}

fn build_legacy_proxy_menu(
    lang: Lang,
    active_proxies: &[&super::state::SyncedUiSession],
) -> TrayMenuItem {
    let header = lang.count_str(
        "动态代理（@count 运行中）",
        "動態代理（@count 執行中）",
        "Dynamic Proxy (@count running)",
        active_proxies.len(),
    );
    let mut children = Vec::new();
    for s in active_proxies.iter().take(10) {
        let base = match &s.proxy_summary {
            Some(details) => format!("{} ({details})", s.title),
            None => s.title.clone(),
        };
        children.push(TrayMenuItem::action(
            format!("{SESSION_FOCUS_PREFIX}{}", s.id),
            base,
            true,
        ));
    }
    if active_proxies.len() > 10 {
        children.push(TrayMenuItem::info(lang.count_str(
            "还有 @count 项…",
            "還有 @count 項…",
            "@count more…",
            active_proxies.len() - 10,
        )));
    }
    children.push(TrayMenuItem::separator());
    let can_stop = active_proxies.iter().any(|s| s.phase != "stopping");
    let stop_label = if active_proxies.len() == 1 {
        lang.tr("停止此动态代理", "停止此動態代理", "Stop This Proxy")
    } else {
        lang.tr("停止全部动态代理", "停止全部動態代理", "Stop All Proxies")
    };
    children.push(TrayMenuItem::action(
        ACTION_STOP_ALL_PROXIES,
        stop_label,
        can_stop,
    ));
    TrayMenuItem::submenu(header, children)
}

fn build_sessions_menu(lang: Lang, sessions: &[&super::state::SyncedUiSession]) -> TrayMenuItem {
    let header = lang.count_str(
        "活动会话（@count）",
        "活動工作階段（@count）",
        "Active Sessions (@count)",
        sessions.len(),
    );
    let mut children = Vec::new();
    for s in sessions.iter().take(MAX_LISTED_INTERACTIVE_SESSIONS) {
        let title = if s.is_local_shell {
            lang.tr("本地终端", "本地終端", "Local terminal")
        } else {
            s.title.as_str()
        };
        let kind = match s.kind.as_str() {
            "terminal" if s.is_x11_forwarding => Some("X11"),
            "terminal" if s.mosh_enabled => Some("Mosh"),
            "fileTransfer" => Some("SFTP"),
            "remoteDesktop" if s.is_vnc => Some("VNC"),
            "remoteDesktop" => Some("RDP"),
            "containerTerminal" => Some("Docker"),
            "containerLogs" => Some(lang.tr("容器日志", "容器日誌", "Container logs")),
            _ => None,
        };
        let base = match kind {
            Some(k) => format!("{title} ({k})"),
            None => title.to_owned(),
        };
        let label = match s.phase.as_str() {
            "ready" => base,
            "stopping" => format!("{base} · {}", lang.tr("停止中", "停止中", "Stopping")),
            "reconnecting" => format!("{base} · {}", lang.tr("重连中", "重連中", "Reconnecting")),
            _ => format!("{base} · {}", lang.tr("连接中", "連線中", "Connecting")),
        };
        children.push(TrayMenuItem::action(
            format!("{SESSION_FOCUS_PREFIX}{}", s.id),
            label,
            true,
        ));
    }
    if sessions.len() > MAX_LISTED_INTERACTIVE_SESSIONS {
        children.push(TrayMenuItem::info(lang.count_str(
            "还有 @count 项…",
            "還有 @count 項…",
            "@count more…",
            sessions.len() - MAX_LISTED_INTERACTIVE_SESSIONS,
        )));
    }
    TrayMenuItem::submenu(header, children)
}

fn is_alive(phase: &str) -> bool {
    matches!(phase, "connecting" | "reconnecting" | "ready" | "stopping")
}

fn is_tool_kind(kind: &str) -> bool {
    matches!(
        kind,
        "serverStatus"
            | "processManager"
            | "networkPorts"
            | "firewall"
            | "crontab"
            | "dockerManager"
            | "x11Forward"
            | "remoteCode"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tray_menu_reflects_hidden_state_and_translations() {
        let mut state = DaemonState::default();
        state.settings.language_code = "en_US".into();

        let hidden_menu = build_tray_menu(&state);
        assert!(!hidden_menu.has_active_services);
        assert_eq!(hidden_menu.items[0].id.as_deref(), Some(ACTION_SHOW_WINDOW));
        assert_eq!(hidden_menu.items[0].label, "Show PagaShell");
        assert!(!hidden_menu.tooltip.contains("MCP"));

        state.ui = Some(super::super::state::ActiveUiConnection {
            tx: tokio::sync::mpsc::channel(1).0,
            callbacks: Default::default(),
            tray: None,
            visible: true,
        });
        let visible_menu = build_tray_menu(&state);
        assert_eq!(
            visible_menu.items[0].id.as_deref(),
            Some(ACTION_HIDE_WINDOW)
        );
        assert_eq!(visible_menu.items[0].label, "Hide to Tray");
    }
}
