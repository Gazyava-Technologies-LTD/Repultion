use super::*;

#[cfg(unix)]
#[test]
fn pool_restart_and_primary_promotion_reap_previous_process() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let (old_path, mut old) = stalled_backend(&dir, "worker-old");
    let (new_path, mut new) = stalled_backend(&dir, "worker-new");
    let (primary_path, mut primary) = stalled_backend(&dir, "primary");
    for options in [&mut old, &mut new, &mut primary] {
        options.profile_id = Some("default".to_owned());
    }
    let pid = |path: &std::path::Path| {
        until(|| {
            std::fs::read_to_string(path.with_extension("pid"))
                .ok()?
                .trim()
                .parse::<i32>()
                .ok()
        })
    };
    let assert_reaped = |old_pid: i32| {
        assert_eq!(unsafe { libc::kill(old_pid, 0) }, -1);
        assert_eq!(
            std::io::Error::last_os_error().raw_os_error(),
            Some(libc::ESRCH)
        );
    };

    service.pool_start_worker_async(old).unwrap();
    let old_pid = pid(&old_path);
    service.pool_stop_worker("default");
    service.pool_start_worker_async(new).unwrap();
    let new_pid = pid(&new_path);
    assert_ne!(old_pid, new_pid);
    assert_reaped(old_pid);

    service.start_server_async(primary.clone());
    assert_eq!(
        service.pool_start_worker_async(primary).unwrap().state,
        "starting"
    );
    let primary_pid = pid(&primary_path);
    assert_ne!(new_pid, primary_pid);
    assert_reaped(new_pid);
    service.stop_server().unwrap();
    assert_reaped(primary_pid);
}

#[test]
fn starts_wait_for_the_same_profile_lease_during_stop_and_promotion() {
    let (_data_dir, service) = test_service();
    let bad_backend = tempfile::NamedTempFile::new().unwrap();
    let options = StartServerOptions {
        profile_id: Some("default".to_string()),
        binary_path: Some(bad_backend.path().to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };
    let profile_lock =
        AgyService::profile_lock(&mut lock_or_recover(&service.lifecycle), "default");
    let lease = Arc::clone(&profile_lock).try_lock_owned().unwrap();
    assert_eq!(
        service
            .pool_start_worker_async(options.clone())
            .unwrap()
            .state,
        "starting"
    );
    service.pool_stop_worker("default");
    assert_eq!(
        service
            .pool_start_worker_async(options.clone())
            .unwrap()
            .state,
        "starting"
    );

    service
        .rt
        .block_on(async { tokio::time::sleep(Duration::from_millis(75)).await });
    assert_eq!(service.pool_statuses()["default"].state, "starting");
    let waiting = service.queue_server_start(options);
    assert_eq!(service.get_status().state, "starting");
    assert!(service.rt.block_on(async {
        let mut waiting = std::pin::pin!(waiting);
        let held = tokio::time::timeout(Duration::from_millis(100), &mut waiting)
            .await
            .is_err();
        drop(lease);
        assert!(waiting.await.unwrap().is_err());
        held
    }));
    assert_eq!(service.get_status().state, "error");
}

#[test]
fn pool_limit_keeps_pending_workers_and_prunes_inactive_entries() {
    let (_data_dir, service) = test_service();
    let bad_backend = tempfile::NamedTempFile::new().unwrap();
    let options = |id: &str| StartServerOptions {
        profile_id: Some(id.to_owned()),
        binary_path: Some(bad_backend.path().to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };
    let mut leases = Vec::new();
    for index in 0..MAX_POOL_WORKERS {
        let profile_id = format!("worker-{index}");
        let lock = AgyService::profile_lock(&mut lock_or_recover(&service.lifecycle), &profile_id);
        leases.push(lock.try_lock_owned().unwrap());
        assert_eq!(
            service
                .pool_start_worker_async(options(&profile_id))
                .unwrap()
                .state,
            "starting"
        );
    }
    let extra = options("extra");
    assert!(service
        .pool_start_worker_async(extra.clone())
        .unwrap_err()
        .to_string()
        .contains("too many active pool workers"));
    for mut waiter in service.pool_stop_all() {
        service.rt.block_on(async {
            let _ = waiter.wait_for(|done| *done).await;
        });
    }
    drop(leases);

    let dir = tempfile::tempdir().unwrap();
    let invalid = StartServerOptions {
        binary_path: Some(dir.path().join("missing").to_string_lossy().into_owned()),
        ..extra
    };
    assert_eq!(
        service.pool_start_worker_async(invalid).unwrap().state,
        "error"
    );
    assert_eq!(lock_or_recover(&service.pool).len(), 1);
}

#[test]
fn primary_restart_and_worker_stop_discard_only_their_own_events() {
    let (_data_dir, service) = test_service();
    let (a, b) = {
        let mut pool = lock_or_recover(&service.pool);
        let mut create = |id: &str| {
            let worker = Arc::new(Mutex::new(ServerState {
                pool_profile: Some(id.to_owned()),
                generation: service.new_generation(),
                status: ServerStatus {
                    state: "running".to_string(),
                    ..ServerStatus::default()
                },
                ..ServerState::default()
            }));
            pool.insert(id.to_owned(), Arc::clone(&worker));
            worker
        };
        (create("A"), create("B"))
    };
    let owner_a = lock_or_recover(&a).owner();
    let owner_b = lock_or_recover(&b).owner();
    let primary_owner = lock_or_recover(&service.server).owner();
    {
        let mut queue = lock_or_recover(&service.events);
        for (owner, payload, wire_bytes) in [
            (owner_a.clone(), "A", MAX_STREAM_BYTES_PER_ID),
            (owner_b.clone(), "B", MAX_STREAM_BYTES_PER_ID - 10),
            (primary_owner.clone(), "primary", 10),
        ] {
            let mut item =
                QueuedEvent::new(owner.clone(), stream_message("shared", json!(payload)));
            item.stream_generation = Some(1);
            item.stream_bytes = wire_bytes;
            assert!(queue.push_stream(item).0.is_none());
            let mut close = QueuedEvent::new(
                owner.clone(),
                CoreEvent::StreamClosed {
                    stream_id: "shared".to_owned(),
                    error: Some(payload.to_owned()),
                },
            );
            close.stream_generation = Some(1);
            queue.insert(close);
            queue.push_owned(
                owner,
                CoreEvent::LogLine {
                    line: payload.to_owned(),
                },
            );
        }
        for worker in [&a, &b] {
            let worker = lock_or_recover(worker);
            queue.push_owned(
                worker.owner(),
                worker.status_event(ServerStatus {
                    state: "running".to_string(),
                    ..ServerStatus::default()
                }),
            );
        }
        queue.push_owned(
            EventOwner::Global,
            CoreEvent::LogLine {
                line: "global".to_owned(),
            },
        );
        assert_eq!(queue.stream_backlogs.len(), 3);
    }

    let dir = tempfile::tempdir().unwrap();
    assert!(service
        .start_server(StartServerOptions {
            binary_path: Some(dir.path().join("missing").to_string_lossy().into_owned()),
            ..StartServerOptions::default()
        })
        .is_err());

    {
        let queue = lock_or_recover(&service.events);
        assert!(queue.events.iter().all(|item| item.owner != primary_owner));
        assert_eq!(queue.stream_backlogs.len(), 2);
        assert_eq!(queue.streams.count, 2);
        assert_eq!(queue.log_count, 3);
    }

    service.pool_stop_worker("A");
    {
        let queue = lock_or_recover(&service.events);
        assert!(queue.events.iter().all(|item| item.owner != owner_a));
        assert_eq!(queue.stream_backlogs.len(), 1);
        assert_eq!(queue.streams.bytes, MAX_STREAM_BYTES_PER_ID - 10);
        assert_eq!(queue.log_count, 2);
    }
    let events = service.poll_events();
    assert!(events.iter().any(|event| matches!(event, CoreEvent::StreamMessage { stream_id, payload } if stream_id == "shared" && raw_eq(payload, &json!("B")))));
    assert!(events.iter().any(
        |event| matches!(event, CoreEvent::StreamClosed { error: Some(error), .. } if error == "B")
    ));
    assert!(events.iter().any(|event| matches!(event, CoreEvent::PoolWorkerStatus { profile_id, status } if profile_id == "B" && status.state == "running")));
    assert!(events
        .iter()
        .any(|event| matches!(event, CoreEvent::LogLine { line } if line == "global")));
    let queue = lock_or_recover(&service.events);
    assert!(queue.stream_backlogs.is_empty());
    assert_eq!(queue.streams.count, 0);
    assert_eq!(queue.streams.bytes, 0);
    assert_eq!(queue.log_count, 0);
}

#[test]
fn pool_rpc_async_reports_not_running_for_offline_worker() {
    let (_data_dir, service) = test_service();
    service
        .pool_rpc_async(
            "req-pool-1".to_string(),
            "profile_offline".to_string(),
            "exa.language_server_pb.LanguageServerService".to_string(),
            "GetAuthStatus".to_string(),
            "{}".to_string(),
        )
        .unwrap();

    let events = service.poll_events();
    assert!(matches!(
        events.as_slice(),
        [CoreEvent::RpcResult { request_id, ok: false, error: Some(err), .. }]
            if request_id == "req-pool-1" && err.contains("not running")
    ));
}

#[test]
fn pool_start_worker_missing_binary_emits_error_status_and_updates_statuses() {
    let (_data_dir, service) = test_service();
    let status = service
        .pool_start_worker_async(StartServerOptions {
            binary_path: Some("Z:\\nonexistent_repultion_ls.exe".to_string()),
            app_data_dir: Some("antigravity".to_string()),
            profile_id: Some("profile_alpha".to_string()),
            isolated: true,
            ..StartServerOptions::default()
        })
        .unwrap();
    assert_eq!(status.state, "error");
    let statuses = service.pool_statuses();
    assert_eq!(
        statuses.get("profile_alpha").map(|s| s.state.as_str()),
        Some("error")
    );
    let events = service.poll_events();
    assert!(events.iter().any(|ev| matches!(
        ev,
        CoreEvent::PoolWorkerStatus { profile_id, status }
            if profile_id == "profile_alpha" && status.state == "error"
    )));

    let stopped = service.pool_stop_worker("profile_alpha");
    assert_eq!(stopped.state, "stopped");
    assert!(!service.pool_statuses().contains_key("profile_alpha"));
}

#[test]
fn pool_start_worker_requires_non_empty_profile_id() {
    let (_data_dir, service) = test_service();
    let err = service
        .pool_start_worker_async(StartServerOptions {
            profile_id: Some("   ".to_string()),
            ..StartServerOptions::default()
        })
        .unwrap_err();
    assert!(err.to_string().contains("profileId"));
}
