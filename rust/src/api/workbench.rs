//! Agent calls run in the desktop process, independently of the daemon.
use anyhow::{ensure, Result};
use serde_json::Value;

use crate::call_log::CallLog;

pub fn workbench_agent_history() -> Result<String> {
    let history = CallLog::Agent.recent::<Value>();
    Ok(serde_json::to_string(&history)?)
}

pub fn workbench_record_agent_call(record: String) -> Result<()> {
    let mut record: Value = serde_json::from_str(&record)?;
    let audit = record["audit"].take();
    ensure!(
        audit["timestampMs"].is_u64()
            && audit["durationMs"].is_u64()
            && matches!(
                audit["status"].as_str(),
                Some("success" | "failed" | "cancelled")
            ),
        "invalid call summary"
    );
    CallLog::Agent.append(audit, record["details"].take())?;
    Ok(())
}
