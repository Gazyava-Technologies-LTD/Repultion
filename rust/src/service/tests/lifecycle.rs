use super::*;

#[tokio::test]
async fn startup_panic_and_task_abort_publish_error_for_the_current_owner() {
    for pool_profile in [None, Some("worker".to_owned())] {
        let server = Arc::new(Mutex::new(ServerState {
            generation: 1,
            pool_profile: pool_profile.clone(),
            status: ServerStatus {
                state: "starting".to_owned(),
                ..ServerStatus::default()
            },
            ..ServerState::default()
        }));
        let events = Arc::new(Mutex::new(EventQueue::default()));
        let (done, _) = watch::channel(false);
        let completion = StartupCompletion {
            server: Arc::clone(&server),
            events: Arc::clone(&events),
            generation: 1,
            _done: done,
        };
        let task = tokio::spawn(async move {
            let _completion = completion;
            if pool_profile.is_none() {
                panic!("startup panic");
            }
            std::future::pending::<()>().await;
        });
        if lock_or_recover(&server).pool_profile.is_some() {
            task.abort();
        }
        assert!(task.await.is_err());
        let current = lock_or_recover(&server);
        assert_eq!(current.status.state, "error");
        assert!(current.status.last_error.is_some());
        assert!(current.starting.is_none());
        let events = lock_or_recover(&events).drain_batch();
        match (&current.pool_profile, events.as_slice()) {
            (None, [CoreEvent::ServerStatus { status }]) => assert_eq!(status.state, "error"),
            (Some(expected), [CoreEvent::PoolWorkerStatus { profile_id, status }]) => {
                assert_eq!(profile_id, expected);
                assert_eq!(status.state, "error");
            }
            _ => panic!("unexpected startup events: {events:?}"),
        }
    }
}

#[test]
fn primary_and_pool_publish_async_spawn_failure() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let executable = dir.path().join(if cfg!(windows) {
        "invalid.exe"
    } else {
        "invalid"
    });
    std::fs::write(&executable, b"invalid executable").unwrap();
    let options = StartServerOptions {
        binary_path: Some(executable.display().to_string()),
        ..StartServerOptions::default()
    };
    service.start_server_async(options.clone());
    service
        .pool_start_worker_async(StartServerOptions {
            profile_id: Some("worker".to_owned()),
            ..options
        })
        .unwrap();

    service.rt.block_on(async {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let primary = service.get_status();
                let pool = service.pool_statuses();
                if let Some(worker) = pool.get("worker") {
                    if primary.state == "error" && worker.state == "error" {
                        assert!(primary.last_error.is_some());
                        assert!(worker.last_error.is_some());
                        break;
                    }
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    });
}

#[test]
fn service_recovers_poisoned_server_mutex() {
    let (_data_dir, service) = test_service();
    let server = Arc::clone(&service.server);
    assert!(std::thread::spawn(move || {
        let mut server = lock_or_recover(&server);
        server.status.state = "starting".to_string();
        panic!("poison server state");
    })
    .join()
    .is_err());
    assert!(service.server.is_poisoned());
    assert_eq!(service.get_status().state, "starting");
    assert_eq!(service.stop_server_async(), ServerStatus::default());
    assert_eq!(service.get_status(), ServerStatus::default());
}

#[cfg(any(unix, windows))]
#[test]
fn lifecycle_async_stop_returns_before_reaping_the_backend() {
    let (_data_dir, service) = test_service();
    #[cfg(unix)]
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    let (path, _) = stalled_backend(&dir, "async-stop");

    #[cfg(unix)]
    let mut command = {
        let mut command = tokio::process::Command::new("sh");
        command
            .args(["-c", "trap '' TERM; exec \"$1\"", "sh"])
            .arg(&path);
        command
    };
    #[cfg(windows)]
    let mut command = {
        let mut command = tokio::process::Command::new("powershell.exe");
        command.args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "Write-Output ready; Start-Sleep -Seconds 60",
        ]);
        command
    };

    command.stdout(std::process::Stdio::piped());
    let mut running = service
        .rt
        .block_on(async { RunningServer::spawn_test(command) });
    #[cfg(unix)]
    let pid = child_pid(&service, &path);
    #[cfg(unix)]
    assert_eq!(running.pid, Some(pid));
    #[cfg(windows)]
    let process = {
        use std::os::windows::io::BorrowedHandle;
        use tokio::io::AsyncBufReadExt;

        let stdout = running.child.stdout.take().unwrap();
        let ready = service.rt.block_on(async {
            let mut lines = tokio::io::BufReader::new(stdout).lines();
            tokio::time::timeout(Duration::from_secs(10), lines.next_line())
                .await
                .unwrap()
                .unwrap()
        });
        assert_eq!(ready.as_deref(), Some("ready"));
        let handle = running.child.raw_handle().unwrap();
        // SAFETY: running.child owns the handle until the duplicate has been created.
        unsafe { BorrowedHandle::borrow_raw(handle) }
            .try_clone_to_owned()
            .unwrap()
    };
    assert!(running.child.try_wait().unwrap().is_none());
    {
        let mut server = lock_or_recover(&service.server);
        server.status.state = "running".to_string();
        server.running = Some(running);
    }

    let start = std::time::Instant::now();
    let status = service.stop_server_async();
    let elapsed = start.elapsed();
    assert!(
        elapsed < Duration::from_millis(50),
        "async stop took {elapsed:?}"
    );
    assert_eq!(status, ServerStatus::default());
    assert_eq!(service.get_status(), status);

    #[cfg(unix)]
    assert_child_gone(pid);
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;

        #[link(name = "kernel32")]
        extern "system" {
            fn WaitForSingleObject(handle: std::os::windows::io::RawHandle, timeout: u32) -> u32;
        }

        const WAIT_OBJECT_0: u32 = 0;
        // SAFETY: process owns this handle for the duration of the wait.
        let result = unsafe { WaitForSingleObject(process.as_raw_handle(), 10_000) };
        assert_eq!(result, WAIT_OBJECT_0, "backend process did not exit");
    }
}

#[cfg(unix)]
#[test]
fn lifecycle_stop_during_startup_reaps_the_backend() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let (path, options) = stalled_backend(&dir, "stopped");
    service.start_server_async(options);
    let pid = child_pid(&service, &path);
    assert_eq!(service.get_status().state, "starting");

    assert_eq!(service.stop_server().unwrap().state, "stopped");
    assert_child_gone(pid);
}

#[cfg(unix)]
#[test]
fn lifecycle_stop_discards_queued_and_late_auth_events() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let (path, options) = stalled_backend(&dir, "stopped");
    service.start_server_async(options);
    until(|| {
        let status = service.get_status();
        assert_ne!(status.state, "error", "{status:?}");
        service
            .get_logs()
            .iter()
            .any(|line| line.ends_with("/stopped/queued"))
            .then_some(())
    });
    service
        .rpc_async(
            "request".to_string(),
            String::new(),
            String::new(),
            String::new(),
        )
        .unwrap();

    service.stop_server().unwrap();
    std::fs::write(path.with_extension("emit"), "").unwrap();
    std::thread::sleep(Duration::from_millis(100));
    let events = service.poll_events();
    let stale_events: Vec<_> = events
        .iter()
        .filter(|event| {
            matches!(event,
                CoreEvent::ServerStatus { status } if status.state != "stopped"
            ) || matches!(
                event,
                CoreEvent::OpenExternalUrl { .. } | CoreEvent::LogLine { .. }
            )
        })
        .collect();
    assert!(
        stale_events.is_empty(),
        "old events escaped: {stale_events:?}"
    );
    assert!(matches!(
        events.as_slice(),
        [CoreEvent::RpcResult { request_id, ok: false, .. }, CoreEvent::ServerStatus { status }]
            if request_id == "request" && status.state == "stopped"
    ));
    assert!(!service
        .get_logs()
        .iter()
        .any(|line| line.ends_with("/stopped/late")));
}

#[cfg(unix)]
#[test]
fn lifecycle_rapid_restart_reaps_superseded_backend() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let (old_path, old_options) = stalled_backend(&dir, "old");
    let (new_path, new_options) = stalled_backend(&dir, "new");
    service.start_server_async(old_options);
    let old_pid = child_pid(&service, &old_path);
    service.start_server_async(new_options);
    let new_pid = child_pid(&service, &new_path);

    assert_ne!(old_pid, new_pid);
    assert_child_gone(old_pid);
    let urls: Vec<_> = service
        .poll_events()
        .into_iter()
        .filter_map(|event| match event {
            CoreEvent::OpenExternalUrl { url } => Some(url),
            _ => None,
        })
        .collect();
    assert!(!urls.iter().any(|url| url.contains("/old/")), "{urls:?}");
    assert_eq!(
        service.get_status().binary_path.as_deref(),
        new_path.to_str()
    );
    service.stop_server().unwrap();
    assert_child_gone(new_pid);
}

#[test]
fn explicit_missing_backend_does_not_fall_back_to_discovered_binary() {
    let directory = tempfile::tempdir().unwrap();
    let available = directory.path().join("available");
    let missing = directory.path().join("missing");
    std::fs::write(&available, "").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&available, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let (_data_dir, service) = test_service();
    lock_or_recover(&service.settings).language_server_path =
        Some(available.to_string_lossy().into_owned());
    assert_eq!(service.discover_binary().as_deref(), available.to_str());
    let error = service
        .start_server(StartServerOptions {
            binary_path: Some(missing.to_string_lossy().into_owned()),
            ..StartServerOptions::default()
        })
        .unwrap_err();
    assert!(matches!(error, CoreError::BinaryNotFound(path) if path == missing.to_string_lossy()));
    assert_eq!(service.get_status().state, "error");
}

#[cfg(unix)]
#[test]
fn child_exit_clears_the_current_server_and_notifies_clients() {
    let (_data_dir, service) = test_service();
    service.rt.block_on(async {
        let mut command = tokio::process::Command::new("sh");
        command.args(["-c", "exit 7"]);
        let running = RunningServer::spawn_test(command);
        {
            let mut server = lock_or_recover(&service.server);
            server.generation = 1;
            server.status = ServerStatus {
                state: "running".to_string(),
                pid: running.pid,
                port: running.port,
                base_url: Some(running.client.base_url().to_string()),
                ..ServerStatus::default()
            };
            server.running = Some(running);
        }
        AgyService::monitor_server(
            Arc::clone(&service.server),
            Arc::clone(&service.events),
            Arc::clone(&service.rpcs),
            Arc::clone(&service.next_generation),
            0,
        )
        .await;
        assert!(lock_or_recover(&service.server).running.is_some());
        tokio::time::timeout(
            Duration::from_secs(2),
            AgyService::monitor_server(
                Arc::clone(&service.server),
                Arc::clone(&service.events),
                Arc::clone(&service.rpcs),
                Arc::clone(&service.next_generation),
                1,
            ),
        )
        .await
        .unwrap();
        let status = service.get_status();
        assert_eq!(status.state, "error");
        assert_eq!(status.pid, None);
        assert_eq!(status.port, 0);
        assert!(status.last_error.as_deref().unwrap().contains('7'));
        assert!(lock_or_recover(&service.server).running.is_none());
        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::ServerStatus { status: event_status }] if event_status == &status
        ));
    });
}

#[test]
fn start_server_options_parses_disable_sidecars_flag() {
    let default_opts: StartServerOptions = serde_json::from_str(r#"{"profileId":"p1"}"#).unwrap();
    assert!(!default_opts.disable_sidecars);

    let probe_opts: StartServerOptions =
        serde_json::from_str(r#"{"profileId":"p1","disableSidecars":true}"#).unwrap();
    assert!(probe_opts.disable_sidecars);
}

#[test]
fn second_process_lease_on_same_profile_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let first = crate::config::acquire_profile_lease(dir.path(), "default")
        .unwrap()
        .expect("first lease must succeed");
    assert!(dir
        .path()
        .join("profiles")
        .join("default")
        .join(".lease")
        .is_file());

    let second = crate::config::acquire_profile_lease(dir.path(), "default").unwrap();
    assert!(second.is_none(), "second lease on same profile must be refused");

    let other = crate::config::acquire_profile_lease(dir.path(), "other")
        .unwrap()
        .expect("lease on another profile must succeed");
    drop(other);

    let traversal_path = crate::config::profile_gemini_dir(Some(dir.path()), "../escape");
    assert!(traversal_path.starts_with(dir.path().join("profiles")));
    let traversal_lease = crate::config::acquire_profile_lease(dir.path(), "../escape")
        .unwrap()
        .expect("traversal profile id must resolve inside profiles/");
    assert!(traversal_path.join(".lease").is_file());
    assert!(!dir.path().join("escape").join(".lease").exists());
    assert!(crate::config::acquire_profile_lease(dir.path(), "escape")
        .unwrap()
        .is_some());
    traversal_lease.unlock().unwrap();
    drop(traversal_lease);

    first.unlock().unwrap();
    drop(first);
    assert!(
        crate::config::acquire_profile_lease(dir.path(), "default")
            .unwrap()
            .is_some(),
        "lease must be acquirable again after release"
    );
}

#[test]
fn second_service_start_on_leased_profile_reports_account_open_error() {
    let dir = tempfile::tempdir().unwrap();
    let executable = dir.path().join(if cfg!(windows) {
        "stub.exe"
    } else {
        "stub"
    });
    std::fs::write(&executable, b"not a real server").unwrap();

    let primary_lease = crate::config::acquire_profile_lease(dir.path(), "default")
        .unwrap()
        .unwrap();
    let worker_lease = crate::config::acquire_profile_lease(dir.path(), "worker_1")
        .unwrap()
        .unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let base_opts = StartServerOptions {
        binary_path: Some(executable.to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };

    let err = service
        .start_server(StartServerOptions {
            profile_id: Some("default".to_owned()),
            ..base_opts.clone()
        })
        .unwrap_err();
    assert!(
        err.to_string()
            .contains("Account is open in another Repultion window"),
        "unexpected error: {err}"
    );
    let primary_status = service.get_status();
    assert_eq!(primary_status.state, "error");
    assert_eq!(
        primary_status.last_error.as_deref(),
        Some("Account is open in another Repultion window")
    );

    service
        .pool_start_worker_async(StartServerOptions {
            profile_id: Some("worker_1".to_owned()),
            ..base_opts.clone()
        })
        .unwrap();
    until(|| {
        let status = service.pool_statuses().get("worker_1")?.clone();
        (status.state == "error").then(|| {
            assert_eq!(
                status.last_error.as_deref(),
                Some("Account is open in another Repultion window")
            );
        })
    });

    primary_lease.unlock().unwrap();
    drop(primary_lease);
    worker_lease.unlock().unwrap();
    drop(worker_lease);
    let after_release = service
        .start_server(StartServerOptions {
            profile_id: Some("default".to_owned()),
            ..base_opts
        })
        .unwrap_err();
    assert!(
        !after_release
            .to_string()
            .contains("Account is open in another Repultion window"),
        "lease was not released: {after_release}"
    );
}

#[cfg(unix)]
#[test]
fn profile_lease_is_held_until_running_server_stops() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let (path, options) = stalled_backend(&dir, "leased");
    service.start_server_async(options);
    let pid = child_pid(&service, &path);

    assert!(
        crate::config::acquire_profile_lease(dir.path(), "default")
            .unwrap()
            .is_none(),
        "lease must stay held while the backend is active"
    );

    assert_eq!(service.stop_server().unwrap().state, "stopped");
    assert_child_gone(pid);
    assert!(
        crate::config::acquire_profile_lease(dir.path(), "default")
            .unwrap()
            .is_some(),
        "lease must be released once the backend stops"
    );
}

#[cfg(unix)]
#[test]
fn crash_reason_reaches_last_error() {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/crash-server.sh");
    let options = StartServerOptions {
        binary_path: Some(fixture.to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };

    for iter in 0..20 {
        let started = service
            .start_server(options.clone())
            .unwrap_or_else(|err| panic!("iter {iter}: start_server failed: {err}"));
        assert_eq!(started.state, "running", "iter {iter}");
        let status = until(|| {
            let status = service.get_status();
            (status.state == "error").then_some(status)
        });
        let last_error = status
            .last_error
            .as_deref()
            .unwrap_or_else(|| panic!("iter {iter}: missing last_error"));
        assert!(
            last_error.starts_with(
                "language server exited unexpectedly: exit status: 2; last output: "
            ),
            "iter {iter}: unexpected last_error format: {last_error}"
        );
        assert!(
            last_error.contains("panic: crash reason"),
            "iter {iter}: missing crash reason in last_error: {last_error}"
        );
        assert!(
            last_error.contains("goroutine 1 [running]:") && last_error.contains("main.main()"),
            "iter {iter}: expected up to 3 trailing stderr lines in last_error: {last_error}"
        );
        assert!(
            service
                .get_logs()
                .iter()
                .any(|line| line.contains("panic: crash reason")),
            "iter {iter}: crash line missing from primary logs: {:?}",
            service.get_logs()
        );
    }
}

#[cfg(unix)]
#[test]
fn pool_worker_crash_is_logged() {
    let dir = tempfile::tempdir().unwrap();
    let profile_id = format!("worker_crash_{}", uuid::Uuid::new_v4().simple());
    let tag_name = format!("POOL[{profile_id}]");
    let (log_path, _log_guard) =
        crate::diag_log::override_log_path_for_tag(dir.path(), &tag_name);
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/crash-server.sh");
    service
        .pool_start_worker_async(StartServerOptions {
            profile_id: Some(profile_id.clone()),
            binary_path: Some(fixture.to_string_lossy().into_owned()),
            ..StartServerOptions::default()
        })
        .unwrap();

    let status = until(|| {
        let status = service.pool_statuses().get(&profile_id)?.clone();
        (status.state == "error").then_some(status)
    });
    let last_error = status.last_error.as_deref().unwrap();
    assert!(
        last_error.contains("exit status: 2") && last_error.contains("panic: crash reason"),
        "unexpected worker last_error: {last_error}"
    );
    let log_contents = std::fs::read_to_string(&log_path).unwrap();
    let tag = format!("[{tag_name}]");
    assert!(
        log_contents.contains(&tag),
        "expected {tag} entry in diag_log, got:\n{log_contents}"
    );
    assert!(
        log_contents.contains("WARN: transient warning before exit")
            && log_contents.contains("ERROR: pre-crash diagnostic")
            && log_contents.contains("panic: crash reason"),
        "expected WARN/ERROR lines and crash tail in diag_log, got:\n{log_contents}"
    );
    assert!(
        !log_contents.contains("exit status: 2; last output:"),
        "crash log header should not duplicate last 3 stderr lines:\n{log_contents}"
    );
    for line in log_contents.lines().filter(|line| line.starts_with('[')) {
        assert!(
            line.contains(&tag),
            "unexpected foreign tag leaked into test log: {line}"
        );
    }
}

#[test]
fn start_waits_for_terminating_with_cancel_and_deadline() {
    let dir = tempfile::tempdir().unwrap();
    let executable = dir.path().join(if cfg!(windows) {
        "stub.exe"
    } else {
        "stub"
    });
    std::fs::write(&executable, b"stub").unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let opts = StartServerOptions {
        binary_path: Some(executable.to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };

    // 1) A pending start waiting on a stuck termination is cancelled promptly by Stop.
    let (_stuck_cancel_tx, stuck_cancel_rx) = watch::channel(false);
    lock_or_recover(&service.server).terminating.push(stuck_cancel_rx);
    let cancelled_task = service.queue_server_start(opts.clone());
    assert_eq!(service.get_status().state, "starting");
    assert_eq!(service.stop_server_async().state, "stopped");
    let cancelled = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_secs(2), cancelled_task).await })
        .expect("cancelled start must not hang waiting on terminating")
        .unwrap();
    assert!(
        matches!(cancelled, Err(CoreError::StartSuperseded)),
        "expected StartSuperseded, got {cancelled:?}"
    );

    // 2) Without Stop, a stuck termination fails after the 15s deadline instead of hanging.
    let (_stuck_deadline_tx, stuck_deadline_rx) = watch::channel(false);
    lock_or_recover(&service.server).terminating.push(stuck_deadline_rx);
    let started_at = std::time::Instant::now();
    let timed_out_task = service.queue_server_start(opts);
    assert_eq!(service.get_status().state, "starting");
    let timed_out = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_secs(20), timed_out_task).await })
        .expect("start must fail on terminating deadline instead of hanging")
        .unwrap();
    let elapsed = started_at.elapsed();
    assert!(
        matches!(timed_out, Err(CoreError::Transport(ref msg)) if msg.contains("timed out")),
        "expected timeout error, got {timed_out:?}"
    );
    assert!(
        elapsed >= Duration::from_secs(14),
        "expected ~15s terminating deadline, got {elapsed:?}"
    );
    let status = service.get_status();
    assert_eq!(status.state, "error");
    assert!(
        status
            .last_error
            .as_deref()
            .is_some_and(|msg| msg.contains("timed out")),
        "unexpected status after terminating timeout: {status:?}"
    );
}

#[cfg(unix)]
#[test]
fn graceful_stop_waits_up_to_three_seconds() {
    use std::os::unix::process::ExitStatusExt;

    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("graceful.marker");
    let (_data_dir, service) = test_service();
    let mut command = tokio::process::Command::new("sh");
    command
        .args([
            "-c",
            "trap 'sleep 1; printf graceful > \"$1\"; exit 0' TERM; printf 'ready\\n'; sleep 30 & wait",
            "sh",
        ])
        .arg(&marker)
        .stdout(std::process::Stdio::piped());

    let mut running = service
        .rt
        .block_on(async { RunningServer::spawn_test(command) });
    service.rt.block_on(async {
        use tokio::io::AsyncBufReadExt;

        let stdout = running.child.stdout.take().unwrap();
        let mut lines = tokio::io::BufReader::new(stdout).lines();
        let ready = tokio::time::timeout(Duration::from_secs(2), lines.next_line())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(ready.as_deref(), Some("ready"));
        running.terminate().await;
    });

    let exit = running
        .child
        .try_wait()
        .unwrap()
        .expect("child must have exited");
    assert_eq!(
        exit.signal(),
        None,
        "child should exit gracefully without SIGKILL, got {exit:?}"
    );
    assert_eq!(exit.code(), Some(0), "unexpected exit status: {exit:?}");
    assert_eq!(
        std::fs::read_to_string(&marker).unwrap_or_default(),
        "graceful",
        "SIGTERM handler did not finish writing marker before process exited"
    );
}

#[test]
fn shutdown_times_out_when_termination_stalls() {
    let (_data_dir, service) = test_service();
    let (_stuck_tx, stuck_rx) = watch::channel(false);
    lock_or_recover(&service.server).terminating.push(stuck_rx);
    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let started_at = std::time::Instant::now();
    std::thread::spawn(move || {
        service.shutdown();
        let _ = done_tx.send(started_at.elapsed());
    });
    let elapsed = done_rx
        .recv_timeout(Duration::from_secs(8))
        .expect("shutdown must time out instead of hanging forever");
    assert!(
        elapsed >= Duration::from_secs(4),
        "expected ~5s shutdown timeout, got {elapsed:?}"
    );
}

#[test]
fn start_preserves_live_terminating_when_cancelling_pending_start() {
    let dir = tempfile::tempdir().unwrap();
    let executable = dir.path().join(if cfg!(windows) {
        "stub.exe"
    } else {
        "stub"
    });
    std::fs::write(&executable, b"stub").unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    let opts = StartServerOptions {
        binary_path: Some(executable.to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };

    // 1) stop_server_async() cancelling Start #1 must keep stuck_rx alive for has_process() and Start #2.
    let (stuck_tx, stuck_rx) = watch::channel(false);
    lock_or_recover(&service.server).terminating.push(stuck_rx);
    let start1 = service.queue_server_start(opts.clone());
    assert_eq!(service.get_status().state, "starting");
    assert_eq!(service.stop_server_async().state, "stopped");
    let res1 = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_secs(2), start1).await })
        .expect("cancelled Start #1 must exit promptly")
        .unwrap();
    assert!(
        matches!(res1, Err(CoreError::StartSuperseded)),
        "expected StartSuperseded, got {res1:?}"
    );
    assert!(
        lock_or_recover(&service.server).has_process(),
        "live terminating receiver must stay active after cancelling Start #1"
    );

    let mut start2 = service.queue_server_start(opts.clone());
    let early = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_millis(300), &mut start2).await });
    assert!(
        early.is_err(),
        "Start #2 must keep waiting on live terminating instead of skipping past closed start1.done: {early:?}"
    );
    stuck_tx.send(true).unwrap();
    let res2 = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_secs(2), start2).await })
        .expect("Start #2 must resume once live terminating finishes")
        .unwrap();
    assert!(
        !matches!(res2, Err(CoreError::StartSuperseded)),
        "Start #2 should have proceeded past terminating, got {res2:?}"
    );
    assert!(!lock_or_recover(&service.server).has_process());

    // 2) Start #2 directly superseding Start #1 must keep waiting on live terminating (not RecvError of Start #1).
    let (stuck_tx2, stuck_rx2) = watch::channel(false);
    lock_or_recover(&service.server).terminating.push(stuck_rx2);
    let start_a = service.queue_server_start(opts.clone());
    let mut start_b = service.queue_server_start(opts);
    let res_a = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_secs(2), start_a).await })
        .expect("superseded Start #1 must exit promptly")
        .unwrap();
    assert!(
        matches!(res_a, Err(CoreError::StartSuperseded)),
        "expected StartSuperseded, got {res_a:?}"
    );
    assert!(
        lock_or_recover(&service.server).has_process(),
        "live terminating receiver must stay active when Start #2 supersedes Start #1"
    );
    let early_b = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_millis(300), &mut start_b).await });
    assert!(
        early_b.is_err(),
        "Start #2 must keep waiting on live terminating after Start #1 drops its sender: {early_b:?}"
    );
    stuck_tx2.send(true).unwrap();
    let res_b = service
        .rt
        .block_on(async { tokio::time::timeout(Duration::from_secs(2), start_b).await })
        .expect("Start #2 must resume once live terminating finishes")
        .unwrap();
    assert!(
        !matches!(res_b, Err(CoreError::StartSuperseded)),
        "Start #2 should have proceeded past terminating, got {res_b:?}"
    );
    assert!(!lock_or_recover(&service.server).has_process());
}
