//! The same compiled contract is used for discovery and direct calls. No
//! permissions or tool definitions are loaded from the caller's filesystem.
use std::sync::LazyLock;

use serde::Deserialize;
use serde_json::{Map, Value};

use super::{
    mcp::{McpToolAnnotations, McpToolDefinition},
    ops_parsers::utf16_len,
};

pub(crate) struct BuiltInSkill {
    pub id: &'static str,
    pub title: &'static str,
    pub description: &'static str,
    pub instructions: &'static str,
}

include!("generated/ai_catalog.rs");

pub(super) fn find_skill(id: &str) -> Option<&'static BuiltInSkill> {
    BUILT_IN_SKILLS.iter().find(|s| s.id == id)
}

#[derive(Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub(super) enum ToolGroup {
    Ops(OpsTool),
    RemoteCode(RemoteCodeTool),
    Desktop(DesktopTool),
    Project(ProjectTool),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum ProjectRequirement {
    View,
    Code,
    Writable,
    Git,
    Graph,
    Languages,
    Tasks,
}

#[derive(Deserialize)]
struct ReadOnlyOverride {
    description: String,
    annotations: McpToolAnnotations,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ToolSpec {
    pub group: ToolGroup,
    pub writes: bool,
    #[serde(default)]
    pub image: bool,
    #[serde(default)]
    pub requires: Vec<ProjectRequirement>,
    read_only_override: Option<ReadOnlyOverride>,
    #[serde(flatten)]
    pub definition: McpToolDefinition,
}

static TOOLS: LazyLock<Vec<ToolSpec>> = LazyLock::new(|| {
    serde_json::from_str(TOOL_DEFINITIONS).expect("invalid generated MCP catalog")
});

pub(super) fn lookup(name: &str) -> Option<&'static ToolSpec> {
    TOOLS.iter().find(|t| t.definition.name == name)
}

// Older UIs send full definitions. They may narrow which desktop tools are
// available, but cannot add tools, override permissions or duplicate entries.
pub(super) fn synced_desktop_tools(snapshot: &[McpToolDefinition]) -> Vec<DesktopTool> {
    TOOLS
        .iter()
        .filter_map(|spec| match spec.group {
            ToolGroup::Desktop(tool) if snapshot.iter().any(|t| t.name == spec.definition.name) => {
                Some(tool)
            }
            _ => None,
        })
        .collect()
}

pub(super) fn ops_list_tools(
    read_only: bool,
    remote_code: bool,
    desktop: &[DesktopTool],
) -> Vec<McpToolDefinition> {
    TOOLS
        .iter()
        .filter(|spec| {
            spec.allowed(read_only)
                && match spec.group {
                    ToolGroup::Ops(_) => true,
                    ToolGroup::RemoteCode(_) => remote_code,
                    ToolGroup::Desktop(tool) => desktop.contains(&tool),
                    ToolGroup::Project(_) => false,
                }
        })
        .map(|t| {
            let mut definition = t.definition.clone();
            if let Some(policy) = t.read_only_override.as_ref().filter(|_| read_only) {
                definition.description.clone_from(&policy.description);
                definition.annotations.clone_from(&policy.annotations);
            }
            definition
        })
        .collect()
}

impl ToolSpec {
    // A read-only exec still goes through the command classifier. Annotations
    // are advisory and can never grant a tool to a caller.
    pub fn allowed(&self, read_only: bool) -> bool {
        !read_only || !self.writes
    }

    pub fn accepts(&self, args: &Map<String, Value>) -> bool {
        accepts_object(&self.definition.input_schema, args)
    }
}

// Validate the supported subset against the compiled schema. No regular
// expressions or references from client data are evaluated here.
fn accepts_object(schema: &Value, args: &Map<String, Value>) -> bool {
    let Some(fields) = schema["properties"].as_object() else {
        return false;
    };
    let required = |s: &Value| {
        s["required"].as_array().is_none_or(|keys| {
            keys.iter()
                .all(|k| k.as_str().is_some_and(|key| args.contains_key(key)))
        })
    };
    required(schema)
        && args
            .iter()
            .all(|(key, value)| fields.get(key).is_some_and(|s| accepts(s, value)))
        && schema["oneOf"].as_array().is_none_or(|branches| {
            branches
                .iter()
                .filter(|branch| {
                    required(branch)
                        && !branch["not"]["anyOf"]
                            .as_array()
                            .is_some_and(|excluded| excluded.iter().any(required))
                })
                .count()
                == 1
        })
}

fn accepts(schema: &Value, value: &Value) -> bool {
    let within = |n: i64, min: &str, max: &str| {
        n >= schema[min].as_i64().unwrap_or(0) && n <= schema[max].as_i64().unwrap_or(i64::MAX)
    };
    match schema["type"].as_str() {
        Some("object") => value.as_object().is_some_and(|v| accepts_object(schema, v)),
        Some("array") => value.as_array().is_some_and(|items| {
            within(items.len() as i64, "minItems", "maxItems")
                && items.iter().all(|item| accepts(&schema["items"], item))
        }),
        Some("integer") => value
            .as_i64()
            .is_some_and(|n| within(n, "minimum", "maximum")),
        Some("boolean") => value.is_boolean(),
        Some("string") => value.as_str().is_some_and(|s| {
            within(utf16_len(s) as i64, "minLength", "maxLength")
                && schema["enum"]
                    .as_array()
                    .is_none_or(|allowed| allowed.contains(value))
        }),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::HashSet;

    #[test]
    fn routes_and_read_only_exceptions_are_explicit() {
        let mut names = HashSet::new();
        for spec in TOOLS.iter() {
            let name = spec.definition.name.as_str();
            assert!(names.insert(name));
            assert_eq!(
                matches!(spec.group, ToolGroup::Project(_)),
                name.starts_with("project_")
            );
            assert_eq!(
                matches!(spec.group, ToolGroup::Desktop(_)),
                name.starts_with("desktop_")
            );
            assert_eq!(
                spec.image,
                matches!(
                    name,
                    "desktop_screenshot"
                        | "desktop_wait"
                        | "desktop_zoom"
                        | "desktop_keyboard"
                        | "desktop_mouse"
                        | "desktop_type"
                )
            );
            assert_eq!(
                !spec.allowed(true),
                matches!(
                    name,
                    "edit_remote_file"
                        | "rollback_remote_file"
                        | "send_terminal_command"
                        | "replace_remote_code"
                        | "run_remote_bash"
                        | "desktop_mouse"
                        | "desktop_keyboard"
                        | "desktop_type"
                        | "project_apply"
                        | "project_rollback"
                        | "project_lsp"
                        | "project_task_start"
                        | "project_task_cancel"
                ),
                "{name}"
            );
        }
        assert!(lookup("get_workspace_context").is_none());
        assert!(lookup("propose_ssh_command").is_none());
        assert!(lookup("desktop_unknown").is_none());
        for read_only in [true, false] {
            let tools = ops_list_tools(read_only, true, &[]);
            assert!(tools
                .iter()
                .all(|t| !t.name.starts_with("project_") && !t.name.starts_with("desktop_")));
            let command = tools.iter().find(|t| t.name == "exec_ssh_command").unwrap();
            assert_eq!(command.annotations.read_only_hint, read_only);
            assert_eq!(command.description.contains("allowlisted"), read_only);
        }
    }

    #[test]
    fn desktop_snapshot_can_only_narrow_the_compiled_catalog() {
        let input = &lookup("desktop_type").unwrap().definition;
        let status = &lookup("desktop_status").unwrap().definition;
        let mut modified = input.clone();
        modified.annotations = status.annotations.clone();
        modified.input_schema = json!({});
        let mut unknown = modified.clone();
        unknown.name = "desktop_unknown".into();
        let available = synced_desktop_tools(&[
            modified.clone(),
            unknown,
            status.clone(),
            modified,
            lookup("list_hosts").unwrap().definition.clone(),
        ]);
        assert_eq!(available, [DesktopTool::Status, DesktopTool::Type]);
        for read_only in [true, false] {
            let tools: Vec<_> = ops_list_tools(read_only, false, &available)
                .into_iter()
                .filter(|t| t.name.starts_with("desktop_"))
                .collect();
            assert_eq!(&tools[0], status);
            assert_eq!(tools.len(), if read_only { 1 } else { 2 });
            if !read_only {
                assert_eq!(&tools[1], input);
            }
        }
    }

    #[test]
    fn playbooks_have_the_same_ids_as_the_tool_and_desktop_guide() {
        let skill = lookup("read_skill").unwrap();
        let ids: Vec<_> = BUILT_IN_SKILLS.iter().map(|s| s.id).collect();
        assert_eq!(
            skill.definition.input_schema["properties"]["id"]["enum"],
            json!(ids)
        );
        let rdp = find_skill("rdp").unwrap().instructions;
        assert!(rdp.contains(DESKTOP_INSTRUCTIONS));
        for spec in TOOLS
            .iter()
            .filter(|t| matches!(t.group, ToolGroup::Desktop(_)))
        {
            assert!(DESKTOP_INSTRUCTIONS.contains(&spec.definition.name));
        }
        assert!(find_skill("../ssh").is_none());
    }

    #[test]
    fn remote_code_checks_nested_fields_utf16_and_exclusive_inputs() {
        let valid =
            |name: &str, args: Value| lookup(name).unwrap().accepts(args.as_object().unwrap());
        let read = "read_remote_code";
        assert!(valid(read, json!({"path":"/a"})));
        assert!(valid(
            read,
            json!({"files":[{"path":"/a","max_lines":500}]})
        ));
        assert!(!valid(read, json!({})));
        assert!(!valid(read, json!({"path":"/a","files":[{"path":"/a"}]})));
        assert!(!valid(
            read,
            json!({"files":[{"path":"/a","unexpected":true}]})
        ));
        assert!(!valid(
            read,
            json!({"files":[{"path":"/a","max_lines":501}]})
        ));
        assert!(!valid(read, json!({"path":"😀".repeat(751)})));
        let bash = "run_remote_bash";
        assert!(valid(
            bash,
            json!({"cwd":"/a","command":"test","timeout_secs":600})
        ));
        assert!(valid(bash, json!({"output_id":"id","offset":0})));
        assert!(!valid(
            bash,
            json!({"cwd":"/a","command":"test","offset":0})
        ));
        assert!(!valid(bash, json!({"output_id":"id","command":"test"})));
        assert!(!valid(bash, json!({"output_id":"id","args":[]})));
        assert!(!valid(
            bash,
            json!({"cwd":"/a","command":"test","timeout_secs":"5"})
        ));
    }
}
