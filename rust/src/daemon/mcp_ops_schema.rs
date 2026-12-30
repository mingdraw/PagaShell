//! Resources and prompts for the operations MCP route.
#[cfg(test)]
use super::ai_catalog::ops_list_tools;
use super::{
    ai_catalog::{BUILT_IN_SKILLS, MCP_INSTRUCTIONS, REMOTE_CODE_INSTRUCTIONS},
    mcp::{McpPromptArgument, McpPromptDefinition, McpResourceDefinition},
};
#[cfg(test)]
use serde_json::json;

pub(crate) fn ops_instructions(remote_code_enabled: bool) -> String {
    if remote_code_enabled {
        format!("{MCP_INSTRUCTIONS} {REMOTE_CODE_INSTRUCTIONS}")
    } else {
        MCP_INSTRUCTIONS.to_owned()
    }
}

pub(crate) fn ops_list_resources() -> Vec<McpResourceDefinition> {
    let mut resources = vec![
        McpResourceDefinition {
            uri: "pagashell://sessions".into(),
            name: "Open PagaShell Sessions".into(),
            description: "Open sessions with session_id and capabilities. For RDP/VNC screenshots look for supportsDesktop. No credentials.".into(),
            mime_type: "application/json".into(),
        },
        McpResourceDefinition {
            uri: "pagashell://hosts".into(),
            name: "Saved SSH Hosts".into(),
            description: "Saved SSH host inventory in PagaShell (no credentials or notes).".into(),
            mime_type: "application/json".into(),
        },
    ];
    for skill in BUILT_IN_SKILLS {
        resources.push(McpResourceDefinition {
            uri: format!("pagashell://skills/{}", skill.id),
            name: skill.title.to_owned(),
            description: skill.description.to_owned(),
            mime_type: "text/markdown".into(),
        });
    }
    resources
}

pub(crate) fn ops_list_prompts() -> Vec<McpPromptDefinition> {
    BUILT_IN_SKILLS
        .iter()
        .map(|skill| McpPromptDefinition {
            name: format!("ops_{}", skill.id),
            description: skill.description.to_owned(),
            arguments: vec![McpPromptArgument {
                name: "target".into(),
                description: "Optional host name or session_id to focus on.".into(),
                required: false,
            }],
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_schemas_keep_tool_specific_limits_and_required_fields() {
        let tools = ops_list_tools(false, true, &[]);
        let schema = |name: &str| &tools.iter().find(|t| t.name == name).unwrap().input_schema;
        for tool in &tools {
            assert_eq!(tool.input_schema["additionalProperties"], false);
        }
        assert!(schema("list_sessions").get("required").is_none());
        assert!(schema("list_hosts")["properties"]
            .get("session_id")
            .is_none());
        let read = schema("read_remote_code");
        assert_eq!(
            read["oneOf"],
            json!([{"required":["path"]}, {"required":["files"]}])
        );
        let fields = &read["properties"];
        assert_eq!(fields["session_id"]["minLength"], 1);
        assert!(schema("read_remote_file")["properties"]["session_id"]
            .get("minLength")
            .is_none());
        assert_eq!(fields["files"]["maxItems"], 12);
        let item = &fields["files"]["items"];
        assert_eq!(item["required"], json!(["path"]));
        assert_eq!(item["additionalProperties"], false);
        for (key, value) in item["properties"].as_object().unwrap() {
            assert_eq!(&fields[key], value);
        }
        assert!(schema("find_remote_files")["properties"]
            .get("pattern")
            .is_none());
        assert_eq!(
            schema("search_remote_code")["required"],
            json!(["root", "pattern"])
        );
        let operations = &schema("edit_remote_file")["properties"]["edits"];
        let code = &schema("replace_remote_code")["properties"]["edits"];
        assert_eq!(operations["maxItems"], 32);
        assert_eq!(code["maxItems"], 32);
        assert!(operations["items"]["properties"]["oldText"]
            .get("minLength")
            .is_none());
        assert_eq!(code["items"]["properties"]["oldText"]["minLength"], 1);
    }
}
