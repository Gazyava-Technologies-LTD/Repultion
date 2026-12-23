use super::*;

#[test]
fn rpc_slots_remain_reserved_for_undelivered_results() {
    let (_data_dir, service) = test_service();
    let enqueue =
        |id: usize| service.rpc_async(id.to_string(), String::new(), String::new(), String::new());
    for id in 0..MAX_PENDING_RPCS {
        enqueue(id).unwrap();
    }
    let error = enqueue(MAX_PENDING_RPCS).unwrap_err();
    assert!(error.to_string().contains("too many pending RPCs"));
    assert_eq!(service.poll_events().len(), MAX_PENDING_RPCS);
    enqueue(MAX_PENDING_RPCS).unwrap();
    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::RpcResult { ok: false, .. }]
    ));
}

#[cfg(any(unix, windows))]
#[test]
fn rpc_rejects_response_chunks_when_the_global_budget_is_full() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let (_data_dir, service) = test_service();
    let listener = service
        .rt
        .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    lock_or_recover(&service.server).running = Some(test_server(&service, port));
    let reserved = AgyService::reserve_rpc_bytes(&service.rpc_bytes, MAX_RPC_BYTES - 1024).unwrap();
    service
        .rpc_async(
            "budget".to_owned(),
            "svc".to_owned(),
            "Unary".to_owned(),
            "{}".to_owned(),
        )
        .unwrap();
    service.rt.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), async {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let payload = json!("a".repeat(2048)).to_string();
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
                payload.len()
            );
            socket.write_all(response.as_bytes()).await.unwrap();
        })
        .await
        .unwrap();
    });
    until(|| lock_or_recover(&service.rpcs).is_empty().then_some(()));
    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::RpcResult { request_id, ok: false, error: Some(error), .. }]
            if request_id == "budget" && error.contains("global RPC byte budget exceeded")
    ));
    drop(reserved);
    assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);
    service.shutdown();
}

#[cfg(any(unix, windows))]
#[test]
fn cancel_rpc_aborts_network_work_and_releases_slot_and_bytes() {
    use tokio::io::AsyncReadExt;

    let (_data_dir, service) = test_service();
    let listener = service
        .rt
        .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    lock_or_recover(&service.server).running =
        Some(test_server(&service, listener.local_addr().unwrap().port()));
    let enqueue = |id: &str| {
        service.rpc_async(
            id.to_owned(),
            "svc".to_owned(),
            "Unary".to_owned(),
            "{}".to_owned(),
        )
    };
    enqueue("cancel").unwrap();
    let mut socket = service.rt.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), async {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            socket
        })
        .await
        .unwrap()
    });
    assert_eq!(service.rpc_slots.available_permits(), MAX_PENDING_RPCS - 1);
    assert!(service.cancel_rpc("cancel"));
    assert!(!service.cancel_rpc("cancel"));
    service.rt.block_on(async {
        let mut remainder = Vec::new();
        tokio::time::timeout(Duration::from_secs(2), socket.read_to_end(&mut remainder))
            .await
            .unwrap()
            .unwrap();
    });
    until(|| (service.rpc_slots.available_permits() == MAX_PENDING_RPCS).then_some(()));
    assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);
    assert!(service.poll_events().is_empty());

    enqueue("owner-stop").unwrap();
    service.stop_server_async();
    until(|| lock_or_recover(&service.rpcs).is_empty().then_some(()));
    assert!(service.poll_events().iter().any(|event| matches!(event,
        CoreEvent::RpcResult { request_id, ok: false, error: Some(error), .. }
            if request_id == "owner-stop" && error.contains("cancelled")
    )));
    service.shutdown();
    assert!(enqueue("late")
        .unwrap_err()
        .to_string()
        .contains("shutting down"));
}

#[test]
fn init_after_shutdown_accepts_rpcs_again() {
    let (_data_dir, service) = test_service();
    service.shutdown();
    assert!(service
        .rpc_async(
            "while-stopped".to_owned(),
            "svc".to_owned(),
            "Unary".to_owned(),
            "{}".to_owned(),
        )
        .unwrap_err()
        .to_string()
        .contains("shutting down"));

    service
        .init(crate::service::InitOptions::default())
        .unwrap();
    let result = service.rpc_async(
        "after-reopen".to_owned(),
        "svc".to_owned(),
        "Unary".to_owned(),
        "{}".to_owned(),
    );
    assert!(
        result.is_ok(),
        "expected rpc_async after shutdown+init not to fail with shutting down, got: {result:?}"
    );
    assert!(service.poll_events().iter().any(|event| matches!(
        event,
        CoreEvent::RpcResult { request_id, error: Some(error), .. }
            if request_id == "after-reopen" && !error.contains("shutting down")
    )));
}

