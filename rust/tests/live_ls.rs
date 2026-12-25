use agy_core::config::LS_SERVICE;
use agy_core::service::{AgyService, StartServerOptions};

#[test]
#[ignore = "Requires locally installed Antigravity language_server binary"]
fn live_language_server_connect_rpc_smoke() {
    let svc = AgyService::new().expect("AgyService::new");
    let bin = svc.discover_binary().expect("language_server.exe discovered");
    println!("Discovered binary: {bin}");

    let status = svc
        .start_server(StartServerOptions::default())
        .expect("start_server");
    assert_eq!(status.state, "running");
    assert!(status.port > 0);
    println!("Started language_server on port {} (pid {:?})", status.port, status.pid);

    std::thread::sleep(std::time::Duration::from_secs(3));

    let projs = svc
        .rpc_unary(LS_SERVICE, "ListProjects", "{}")
        .expect("ListProjects");
    if let Some(ids) = projs.get("projectIds").and_then(|v| v.as_array()) {
        let sample: Vec<serde_json::Value> = ids.iter().take(3).cloned().collect();
        let body = serde_json::json!({ "ids": sample }).to_string();
        if let Ok(read) = svc.rpc_unary(LS_SERVICE, "ReadProjects", &body) {
            println!("ReadProjects(3): {}", serde_json::to_string_pretty(&read).unwrap_or_default());
        }
    }

    let user = svc
        .rpc_unary(LS_SERVICE, "GetUserStatus", "{}")
        .expect("GetUserStatus");
    println!(
        "GetUserStatus: {}",
        serde_json::to_string_pretty(&user).unwrap_or_default()
    );

    if let Ok(quota) = svc.rpc_unary(LS_SERVICE, "RetrieveUserQuotaSummary", "{}") {
        println!("RetrieveUserQuotaSummary: {}", serde_json::to_string_pretty(&quota).unwrap_or_default());
    }

    if let Ok(search) = svc.rpc_unary(LS_SERVICE, "SearchConversations", r#"{"query":"","limit":5}"#) {
        println!("SearchConversations(5): {}", serde_json::to_string_pretty(&search).unwrap_or_default());
    }

    if let Ok(convs) = svc.rpc_unary(LS_SERVICE, "ListAgentConversations", r#"{"pageSize":5}"#) {
        println!("ListAgentConversations(5): {}", serde_json::to_string_pretty(&convs).unwrap_or_default());
    }

    let stopped = svc.stop_server().expect("stop_server");
    assert_eq!(stopped.state, "stopped");
}
