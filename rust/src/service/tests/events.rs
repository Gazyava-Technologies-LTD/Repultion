use super::*;

#[test]
fn pending_events_wake_once_per_burst_and_rearm_after_emptying() {
    static WAKEUPS: AtomicU64 = AtomicU64::new(0);
    extern "C" fn wakeup() {
        WAKEUPS.fetch_add(1, Ordering::Relaxed);
    }

    let (_data_dir, service) = test_service();
    let push_log = || {
        let wakeup = lock_or_recover(&service.events).push_owned(
            TEST_OWNER,
            CoreEvent::LogLine {
                line: "test".into(),
            },
        );
        EventQueue::notify_wakeup(&service.events, wakeup);
    };

    assert!(!service.has_pending_events());
    service.set_event_wakeup(Some(wakeup));
    for _ in 0..257 {
        push_log();
    }
    assert!(service.has_pending_events());
    assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
    assert_eq!(service.poll_events().len(), 256);
    push_log();
    assert!(service.has_pending_events());
    assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
    assert_eq!(service.poll_events().len(), 2);
    assert!(!service.has_pending_events());

    push_log();
    assert_eq!(WAKEUPS.load(Ordering::Relaxed), 2);
    lock_or_recover(&service.events).discard_owner_events(&TEST_OWNER);
    assert!(!service.has_pending_events());
    push_log();
    assert_eq!(WAKEUPS.load(Ordering::Relaxed), 3);
}

#[test]
fn registration_wakes_pending_events_and_unregistration_stops_callbacks() {
    static WAKEUPS: AtomicU64 = AtomicU64::new(0);
    extern "C" fn wakeup() {
        WAKEUPS.fetch_add(1, Ordering::Relaxed);
    }

    let (_data_dir, service) = test_service();
    service.stop_server_async();
    assert!(service.has_pending_events());
    service.set_event_wakeup(Some(wakeup));
    assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
    service.set_event_wakeup(None);
    service.poll_events();
    service.stop_server_async();
    assert!(service.has_pending_events());
    assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
}

#[test]
fn wakeup_holds_the_callback_read_lock_without_holding_queue_or_server_locks() {
    use std::sync::mpsc::{channel, Receiver, Sender};

    static HANDSHAKE: Mutex<Option<(Sender<()>, Receiver<()>)>> = Mutex::new(None);
    extern "C" fn wakeup() {
        let handshake = lock_or_recover(&HANDSHAKE).take();
        if let Some((entered, resume)) = handshake {
            let _ = entered.send(());
            let _ = resume.recv_timeout(Duration::from_secs(5));
        }
    }

    let (_data_dir, service) = test_service();
    service.set_event_wakeup(Some(wakeup));
    let (entered, wait) = channel();
    let (resume, paused) = channel();
    *lock_or_recover(&HANDSHAKE) = Some((entered, paused));
    std::thread::scope(|scope| {
        let producer = scope.spawn(|| service.stop_server_async());
        wait.recv_timeout(Duration::from_secs(5)).unwrap();
        let callback_locked = matches!(
            service.wakeup_cb.try_write(),
            Err(std::sync::TryLockError::WouldBlock)
        );
        let queue_unlocked = service.events.try_lock().is_ok();
        let server_unlocked = service.server.try_lock().is_ok();
        resume.send(()).unwrap();
        producer.join().unwrap();
        assert!(callback_locked && queue_unlocked && server_unlocked);
    });
}

#[test]
fn oversized_log_lines_are_bounded_in_both_buffers() {
    let line = "日".repeat(100_000);
    let mut queue = EventQueue::default();
    let logs = Mutex::new(VecDeque::new());
    append_log(&logs, &line);
    queue.push(CoreEvent::LogLine { line });
    let CoreEvent::LogLine { line } = queue.drain_batch().pop().unwrap() else {
        panic!("expected a log");
    };
    assert!(line.capacity() <= 16 * 1024);
    assert!(line.starts_with('日'));
    assert_eq!(lock_or_recover(&logs)[0], line);
}

#[test]
fn log_pressure_preserves_stream_update_url_and_close_in_order() {
    let mut queue = EventQueue::default();
    assert!(queue
        .push(stream_message("agent_state", json!({"updates": [1]})))
        .is_none());
    assert!(queue
        .push(CoreEvent::OpenExternalUrl {
            url: "https://example.test/authorize".to_string(),
        })
        .is_none());
    assert!(queue
        .push(CoreEvent::StreamClosed {
            stream_id: "agent_state".to_string(),
            error: None,
        })
        .is_none());
    for index in 0..MAX_EVENT_QUEUE * 2 {
        assert!(queue
            .push(CoreEvent::LogLine {
                line: index.to_string(),
            })
            .is_none());
    }

    let first = queue.drain_batch();
    assert_eq!(first.len(), 256);
    let preserved: Vec<_> = first
        .iter()
        .filter_map(|event| match event {
            CoreEvent::StreamMessage { stream_id, payload }
                if stream_id == "agent_state" && *payload == json!({"updates": [1]}) =>
            {
                Some("update")
            }
            CoreEvent::OpenExternalUrl { url } if url == "https://example.test/authorize" => {
                Some("url")
            }
            CoreEvent::StreamClosed { stream_id, .. } if stream_id == "agent_state" => {
                Some("close")
            }
            _ => None,
        })
        .collect();
    assert_eq!(preserved, ["update", "url", "close"]);
    assert_eq!(queue.events.len() + first.len(), MAX_EVENT_QUEUE);
}

#[test]
fn noisy_stream_has_a_bounded_backlog_and_preserves_other_streams() {
    let mut queue = EventQueue::default();
    assert!(queue
        .push(stream_message("agent_state", json!({"updates": [1]})))
        .is_none());
    for index in 0..MAX_EVENT_QUEUE * 2 {
        let result = queue.push(stream_message(
            "summaries_cloud",
            json!({"updates": [index]}),
        ));
        assert_eq!(result.is_none(), index < MAX_STREAM_EVENTS_PER_ID);
    }

    assert!(queue.events.len() <= MAX_EVENT_QUEUE / 2 + 1);
    assert!(matches!(
        queue.events.front().map(|item| &item.event),
        Some(CoreEvent::StreamMessage { stream_id, .. }) if stream_id == "agent_state"
    ));
}

#[test]
fn stream_byte_budget_leaves_room_for_other_streams_and_resets_after_drain() {
    let mut queue = EventQueue::default();
    let message = |id| stream_message(id, json!({}));
    assert!(queue
        .push_sized(message("agent_state"), MAX_STREAM_BYTES_PER_ID)
        .is_none());
    assert!(queue.push_sized(message("agent_state"), 1).is_some());
    assert!(queue
        .push_sized(message("summaries_cloud"), MAX_STREAM_BYTES_PER_ID)
        .is_none());
    assert!(queue.push_sized(message("third_stream"), 1).is_some());

    assert_eq!(queue.drain_batch().len(), 1);
    assert!(queue.push_sized(message("summaries_cloud"), 1).is_some());
    assert_eq!(queue.drain_batch().len(), 1);
    assert!(queue.push_sized(message("agent_state"), 1).is_none());
    assert!(queue.push_sized(message("third_stream"), 1).is_none());
}

#[test]
fn poll_events_splits_stream_bytes_at_four_mib_in_fifo_order() {
    let (_data_dir, service) = test_service();
    let half_batch = MAX_BATCH_EVENTS_BYTES / 2 - 2;
    {
        let mut queue = lock_or_recover(&service.events);
        for index in 0..3 {
            assert!(queue
                .push_sized(stream_message("agent_state", json!(index)), half_batch)
                .is_none());
        }
        assert!(queue
            .push(CoreEvent::StreamClosed {
                stream_id: "agent_state".to_string(),
                error: None,
            })
            .is_none());
    }

    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::StreamMessage { payload: first, .. }, CoreEvent::StreamMessage { payload: second, .. }]
            if *first == json!(0) && *second == json!(1)
    ));
    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::StreamMessage { payload, .. }, CoreEvent::StreamClosed { .. }]
            if *payload == json!(2)
    ));
    assert!(service.poll_events().is_empty());
}

#[test]
fn drain_batch_delivers_an_oversized_stream_event_on_its_own() {
    let mut queue = EventQueue::default();
    assert!(queue
        .push_sized(
            stream_message("agent_state", json!("oversized")),
            4 * 1024 * 1024 + 1,
        )
        .is_none());
    assert!(queue
        .push(CoreEvent::StreamClosed {
            stream_id: "agent_state".to_string(),
            error: None,
        })
        .is_none());

    assert!(matches!(
        queue.drain_batch().as_slice(),
        [CoreEvent::StreamMessage { payload, .. }] if *payload == json!("oversized")
    ));
    assert!(matches!(
        queue.drain_batch().as_slice(),
        [CoreEvent::StreamClosed { .. }]
    ));
    assert!(queue.drain_batch().is_empty());
}

#[test]
fn log_burst_preserves_rpc_result_and_status() {
    let (_data_dir, service) = test_service();
    {
        let mut queue = lock_or_recover(&service.events);
        queue.push(CoreEvent::RpcResult {
            request_id: "req_1".to_string(),
            ok: true,
            data: Some(json!({"saved": true})),
            error: None,
        });
        queue.push(CoreEvent::ServerStatus {
            status: ServerStatus::default(),
        });
        for index in 0..MAX_EVENT_QUEUE + 10 {
            queue.push(CoreEvent::LogLine {
                line: index.to_string(),
            });
        }
    }

    let mut batch = service.poll_events().into_iter();
    assert!(matches!(
        batch.next(),
        Some(CoreEvent::RpcResult { ok: true, .. })
    ));
    assert!(matches!(batch.next(), Some(CoreEvent::ServerStatus { .. })));
    assert!(matches!(batch.next(), Some(CoreEvent::LogLine { line }) if line == "12"));
    let mut logs = 1 + batch.count();
    loop {
        let batch = service.poll_events();
        if batch.is_empty() {
            break;
        }
        logs += batch.len();
    }
    assert_eq!(logs, MAX_EVENT_QUEUE - 2);
}

#[test]
fn serializes_core_event_fields_as_camel_case() {
    let ev = CoreEvent::RpcResult {
        request_id: "req_1".to_string(),
        ok: true,
        data: Some(json!({"hello": 1})),
        error: None,
    };
    let v = serde_json::to_value(&ev).unwrap();
    assert_eq!(v["type"], "rpcResult");
    assert_eq!(v["requestId"], "req_1");

    let sev = CoreEvent::StreamMessage {
        stream_id: "agent_state".to_string(),
        payload: json!({}),
    };
    let sv = serde_json::to_value(&sev).unwrap();
    assert_eq!(sv["type"], "streamMessage");
    assert_eq!(sv["streamId"], "agent_state");
}

#[test]
fn batch_byte_limit_counts_rpc_payloads_and_releases_budget_in_fifo_order() {
    let (_data_dir, service) = test_service();
    let enqueue = |id: &str, data: Value| {
        AgyService::finish_rpc(
            &service.events,
            &service.rpc_bytes,
            TEST_OWNER,
            RpcDestination::Event(id.to_owned()),
            Ok(data),
            Arc::clone(&service.rpc_slots).try_acquire_owned().unwrap(),
            AgyService::reserve_rpc_bytes(&service.rpc_bytes, RPC_RESULT_RESERVE).unwrap(),
        );
    };
    for id in ["first", "second", "third"] {
        enqueue(id, json!("a".repeat(2 * 1024 * 1024)));
    }
    {
        let queue = lock_or_recover(&service.events);
        assert_eq!(
            MAX_RPC_BYTES - service.rpc_bytes.available_permits(),
            queue
                .events
                .iter()
                .map(|item| item.event_bytes)
                .sum::<usize>()
        );
    }
    for id in ["first", "second", "third"] {
        let batch = service.poll_events();
        assert!(
            matches!(batch.as_slice(), [CoreEvent::RpcResult { request_id, ok: true, .. }] if request_id == id)
        );
        assert!(serde_json::to_vec(&batch).unwrap().len() <= MAX_BATCH_EVENTS_BYTES);
    }
    assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);

    let _reserved =
        AgyService::reserve_rpc_bytes(&service.rpc_bytes, MAX_RPC_BYTES - 1024).unwrap();
    enqueue("oversized", json!("a".repeat(2048)));
    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::RpcResult { request_id, ok: false, error: Some(error), .. }]
            if request_id == "oversized" && error.contains("RPC byte budget")
    ));
}

#[test]
fn statuses_coalesce_and_urls_keep_only_the_most_recent_entries() {
    let mut queue = EventQueue::default();
    for index in 0..MAX_OPEN_URLS * 3 {
        let status = ServerStatus {
            port: index as u16,
            ..ServerStatus::default()
        };
        queue.push_owned(
            TEST_OWNER,
            CoreEvent::ServerStatus {
                status: status.clone(),
            },
        );
        queue.push_owned(
            EventOwner::Pool {
                profile_id: "A".to_owned(),
                generation: index as u64,
            },
            CoreEvent::PoolWorkerStatus {
                profile_id: "A".to_owned(),
                status,
            },
        );
        queue.push_owned(
            EventOwner::Global,
            CoreEvent::OpenExternalUrl {
                url: format!("https://example.test/{index}"),
            },
        );
    }
    assert_eq!(queue.events.len(), MAX_OPEN_URLS + 2);
    assert_eq!(queue.url_count, MAX_OPEN_URLS);
    let batch = queue.drain_batch();
    let last_port = (MAX_OPEN_URLS * 3 - 1) as u16;
    assert!(matches!(&batch[..2], [
        CoreEvent::ServerStatus { status: primary },
        CoreEvent::PoolWorkerStatus { status: worker, .. },
    ] if primary.port == last_port && worker.port == last_port));
    for (index, event) in (MAX_OPEN_URLS * 2..).zip(&batch[2..]) {
        assert!(
            matches!(event, CoreEvent::OpenExternalUrl { url } if url == &format!("https://example.test/{index}"))
        );
    }
    assert_eq!(queue.url_count, 0);
}

#[test]
fn voice_state_coalesces_without_dropping_voice_transcripts() {
    let mut queue = EventQueue::default();
    let push_state = |q: &mut EventQueue, level: f32, ms: u64| {
        q.push_owned(
            EventOwner::Global,
            CoreEvent::VoiceState {
                state: crate::voice::VoiceState {
                    phase: "recording".to_string(),
                    target_key: Some("main".to_string()),
                    level,
                    elapsed_ms: ms,
                    progress: 0.0,
                    status_message: None,
                    error: None,
                    generation: 1,
                },
            },
        );
    };
    push_state(&mut queue, 0.1, 60);
    queue.push_owned(
        EventOwner::Global,
        CoreEvent::LogLine {
            line: "marker".to_string(),
        },
    );
    // Without a trailing VoiceTranscript, VoiceState still coalesces in place at index 0.
    push_state(&mut queue, 0.5, 120);
    queue.push_owned(
        EventOwner::Global,
        CoreEvent::VoiceTranscript {
            target_key: "main".to_string(),
            text: "первая фраза".to_string(),
            generation: 1,
        },
    );
    queue.push_owned(
        EventOwner::Global,
        CoreEvent::VoiceTranscript {
            target_key: "main".to_string(),
            text: "вторая фраза".to_string(),
            generation: 2,
        },
    );
    // With VoiceTranscript events after the old slot, the new VoiceState moves to the tail.
    push_state(&mut queue, 0.9, 180);

    // Switching primary server owner must not drop global voice events.
    queue.discard_owner_events(&TEST_OWNER);

    let batch = queue.drain_batch();
    assert_eq!(batch.len(), 4);
    assert!(matches!(&batch[0], CoreEvent::LogLine { line } if line == "marker"));
    match &batch[1] {
        CoreEvent::VoiceTranscript {
            target_key,
            text,
            generation,
        } => {
            assert_eq!(target_key, "main");
            assert_eq!(text, "первая фраза");
            assert_eq!(*generation, 1);
        }
        other => panic!("expected first transcript, got {other:?}"),
    }
    match &batch[2] {
        CoreEvent::VoiceTranscript {
            target_key,
            text,
            generation,
        } => {
            assert_eq!(target_key, "main");
            assert_eq!(text, "вторая фраза");
            assert_eq!(*generation, 2);
        }
        other => panic!("expected second transcript, got {other:?}"),
    }
    match &batch[3] {
        CoreEvent::VoiceState { state } => {
            assert_eq!(state.elapsed_ms, 180);
            assert!((state.level - 0.9).abs() < 1e-6);
            assert_eq!(state.generation, 1);
        }
        other => panic!("expected coalesced VoiceState at tail, got {other:?}"),
    }
}

#[test]
fn voice_state_coalesces_in_place_without_later_transcript() {
    let mut queue = EventQueue::default();
    let push_state = |q: &mut EventQueue, level: f32, ms: u64| {
        q.push_owned(
            EventOwner::Global,
            CoreEvent::VoiceState {
                state: crate::voice::VoiceState {
                    phase: "recording".to_string(),
                    target_key: Some("main".to_string()),
                    level,
                    elapsed_ms: ms,
                    progress: 0.0,
                    status_message: None,
                    error: None,
                    generation: 1,
                },
            },
        );
    };
    push_state(&mut queue, 0.1, 60);
    queue.push_owned(
        EventOwner::Global,
        CoreEvent::LogLine {
            line: "after".to_string(),
        },
    );
    push_state(&mut queue, 0.8, 150);

    let batch = queue.drain_batch();
    assert_eq!(batch.len(), 2);
    match &batch[0] {
        CoreEvent::VoiceState { state } => {
            assert_eq!(state.elapsed_ms, 150);
            assert!((state.level - 0.8).abs() < 1e-6);
        }
        other => panic!("expected in-place coalesced VoiceState at index 0, got {other:?}"),
    }
    assert!(matches!(&batch[1], CoreEvent::LogLine { line } if line == "after"));
}
