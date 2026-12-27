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
                if stream_id == "agent_state" && raw_eq(payload, &json!({"updates": [1]})) =>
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
            if raw_eq(first, &json!(0)) && raw_eq(second, &json!(1))
    ));
    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::StreamMessage { payload, .. }, CoreEvent::StreamClosed { .. }]
            if raw_eq(payload, &json!(2))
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
        [CoreEvent::StreamMessage { payload, .. }] if raw_eq(payload, &json!("oversized"))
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
            data: Some(raw_value(json!({"saved": true}))),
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
        data: Some(raw_value(json!({"hello": 1}))),
        error: None,
    };
    assert_eq!(event_json_bytes(&ev), serde_json::to_vec(&ev).unwrap().len());
    let v = serde_json::to_value(&ev).unwrap();
    assert_eq!(v["type"], "rpcResult");
    assert_eq!(v["requestId"], "req_1");

    let sev = CoreEvent::StreamMessage {
        stream_id: "agent_state".to_string(),
        payload: raw_value(json!({})),
    };
    assert_eq!(
        event_json_bytes(&sev),
        serde_json::to_vec(&sev).unwrap().len()
    );
    let sv = serde_json::to_value(&sev).unwrap();
    assert_eq!(sv["type"], "streamMessage");
    assert_eq!(sv["streamId"], "agent_state");

    let err_ev = CoreEvent::RpcResult {
        request_id: "req_2".to_string(),
        ok: false,
        data: None,
        error: Some("boom \"quoted\"".to_string()),
    };
    assert_eq!(
        event_json_bytes(&err_ev),
        serde_json::to_vec(&err_ev).unwrap().len()
    );

    let both_ev = CoreEvent::RpcResult {
        request_id: "req_3\n\"x\"".to_string(),
        ok: false,
        data: Some(raw_value(json!({"detail": "a\\b\nя"}))),
        error: Some("partial\tfail".to_string()),
    };
    assert_eq!(
        event_json_bytes(&both_ev),
        serde_json::to_vec(&both_ev).unwrap().len()
    );

    let special_stream = CoreEvent::StreamMessage {
        stream_id: "id/\"\\ \nпривет".to_string(),
        payload: raw_value(json!({"msg": "line1\nline2\t\"q\"", "arr": [1, true, null]})),
    };
    assert_eq!(
        event_json_bytes(&special_stream),
        serde_json::to_vec(&special_stream).unwrap().len()
    );

    for ev in [
        CoreEvent::StreamClosed {
            stream_id: "s1".to_string(),
            error: Some("closed".to_string()),
        },
        CoreEvent::ServerStatus {
            status: ServerStatus {
                state: "running".to_string(),
                port: 1234,
                ..ServerStatus::default()
            },
        },
        CoreEvent::PoolWorkerStatus {
            profile_id: "p1".to_string(),
            status: ServerStatus::default(),
        },
        CoreEvent::VoiceTranscript {
            target_key: "main".to_string(),
            text: "тест".to_string(),
            is_final: true,
            generation: 7,
        },
    ] {
        assert_eq!(event_json_bytes(&ev), serde_json::to_vec(&ev).unwrap().len());
    }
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
            Ok(raw_value(data)),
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
            is_final: true,
            generation: 1,
        },
    );
    queue.push_owned(
        EventOwner::Global,
        CoreEvent::VoiceTranscript {
            target_key: "main".to_string(),
            text: "вторая фраза".to_string(),
            is_final: true,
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
            ..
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
            ..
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

#[test]
fn rpc_result_survives_full_stream_backlog() {
    let (_data_dir, service) = test_service();
    let oldest_bytes = 11;
    let kept_bytes = 7;
    {
        let mut queue = lock_or_recover(&service.events);
        let mut oldest = QueuedEvent::new(
            TEST_OWNER,
            stream_message("evicted_stream", json!(0)),
        );
        oldest.stream_generation = Some(1);
        oldest.stream_bytes = oldest_bytes;
        assert!(queue.insert(oldest).0.is_none());
        for index in 1..MAX_EVENT_QUEUE {
            let mut item =
                QueuedEvent::new(TEST_OWNER, stream_message("kept_stream", json!(index)));
            item.stream_generation = Some(2);
            item.stream_bytes = kept_bytes;
            assert!(queue.insert(item).0.is_none());
        }
        assert_eq!(queue.events.len(), MAX_EVENT_QUEUE);
        assert_eq!(queue.streams.count, MAX_EVENT_QUEUE);
        assert_eq!(
            queue.streams.bytes,
            oldest_bytes + kept_bytes * (MAX_EVENT_QUEUE - 1)
        );
        assert_eq!(queue.stream_backlogs.len(), 2);
    }

    let capacity = Arc::clone(&lock_or_recover(&service.events).stream_capacity);
    service.rt.block_on(async {
        let notified = capacity.notified();
        tokio::pin!(notified);
        assert!(futures_util::poll!(&mut notified).is_pending());

        let wakeup = AgyService::finish_rpc(
            &service.events,
            &service.rpc_bytes,
            TEST_OWNER,
            RpcDestination::Event("rpc_critical".to_owned()),
            Ok(raw_value(json!({"saved": true}))),
            Arc::clone(&service.rpc_slots).try_acquire_owned().unwrap(),
            AgyService::reserve_rpc_bytes(&service.rpc_bytes, RPC_RESULT_RESERVE).unwrap(),
        );
        EventQueue::notify_wakeup(&service.events, wakeup);

        assert!(
            futures_util::poll!(&mut notified).is_ready(),
            "evicting a StreamMessage must wake stream_capacity waiters"
        );
    });

    {
        let queue = lock_or_recover(&service.events);
        assert_eq!(queue.events.len(), MAX_EVENT_QUEUE);
        assert_eq!(queue.log_count, 0);
        assert_eq!(queue.url_count, 0);
        assert_eq!(queue.streams.count, MAX_EVENT_QUEUE - 1);
        assert_eq!(queue.streams.bytes, kept_bytes * (MAX_EVENT_QUEUE - 1));
        assert_eq!(queue.stream_backlogs.len(), 1);
        assert!(!queue
            .stream_backlogs
            .contains_key(&(TEST_OWNER, "evicted_stream".to_owned())));
        let kept = queue
            .stream_backlogs
            .get(&(TEST_OWNER, "kept_stream".to_owned()))
            .expect("kept_stream backlog must remain");
        assert_eq!(kept.count, MAX_EVENT_QUEUE - 1);
        assert_eq!(kept.bytes, kept_bytes * (MAX_EVENT_QUEUE - 1));
    }

    let mut drained = Vec::new();
    loop {
        let batch = service.poll_events();
        if batch.is_empty() {
            break;
        }
        drained.extend(batch);
    }

    assert_eq!(drained.len(), MAX_EVENT_QUEUE);
    assert!(drained.iter().any(|event| matches!(
        event,
        CoreEvent::RpcResult { request_id, ok: true, .. } if request_id == "rpc_critical"
    )));
    assert!(!drained.iter().any(|event| matches!(
        event,
        CoreEvent::StreamMessage { stream_id, .. } if stream_id == "evicted_stream"
    )));
    assert!(matches!(
        drained.first(),
        Some(CoreEvent::StreamMessage { stream_id, payload })
            if stream_id == "kept_stream" && raw_eq(payload, &json!(1))
    ));
    let queue = lock_or_recover(&service.events);
    assert_eq!(queue.streams.count, 0);
    assert_eq!(queue.streams.bytes, 0);
    assert!(queue.stream_backlogs.is_empty());
    assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);
}

#[test]
fn non_evictable_events_evict_oldest_stream_and_keep_counters() {
    for kind in ["stream_closed", "server_status", "voice_transcript"] {
        let (_data_dir, service) = test_service();
        let oldest_bytes = 19;
        let rest_bytes = 5;
        let stream_count = MAX_EVENT_QUEUE - 1;
        {
            let mut queue = lock_or_recover(&service.events);
            queue.push_owned(
                EventOwner::Global,
                CoreEvent::OpenExternalUrl {
                    url: "https://example.test/keep".to_owned(),
                },
            );
            let mut oldest =
                QueuedEvent::new(TEST_OWNER, stream_message("oldest", json!(0)));
            oldest.stream_generation = Some(1);
            oldest.stream_bytes = oldest_bytes;
            assert!(queue.insert(oldest).0.is_none());
            for index in 1..stream_count {
                let mut item =
                    QueuedEvent::new(TEST_OWNER, stream_message("rest", json!(index)));
                item.stream_generation = Some(2);
                item.stream_bytes = rest_bytes;
                assert!(queue.insert(item).0.is_none());
            }
            assert_eq!(queue.events.len(), MAX_EVENT_QUEUE);
            assert_eq!(queue.url_count, 1);
            assert_eq!(queue.streams.count, stream_count);
        }

        let capacity = Arc::clone(&lock_or_recover(&service.events).stream_capacity);
        service.rt.block_on(async {
            let notified = capacity.notified();
            tokio::pin!(notified);
            assert!(futures_util::poll!(&mut notified).is_pending());

            match kind {
                "stream_closed" => {
                    register_test_stream(&service.server, "closing_stream", 9);
                    let wakeup = lock_or_recover(&service.server).finish_stream(
                        "closing_stream".to_owned(),
                        9,
                        None,
                        &service.events,
                    );
                    EventQueue::notify_wakeup(&service.events, wakeup);
                }
                "server_status" => {
                    let wakeup = lock_or_recover(&service.events).push_owned(
                        TEST_OWNER,
                        CoreEvent::ServerStatus {
                            status: ServerStatus {
                                state: "running".to_owned(),
                                ..ServerStatus::default()
                            },
                        },
                    );
                    EventQueue::notify_wakeup(&service.events, wakeup);
                }
                "voice_transcript" => {
                    let wakeup = lock_or_recover(&service.events).push_owned(
                        EventOwner::Global,
                        CoreEvent::VoiceTranscript {
                            target_key: "main".to_owned(),
                            text: "hello".to_owned(),
                            is_final: true,
                            generation: 42,
                        },
                    );
                    EventQueue::notify_wakeup(&service.events, wakeup);
                }
                _ => unreachable!(),
            }

            assert!(
                futures_util::poll!(&mut notified).is_ready(),
                "{kind}: evicting StreamMessage must wake stream_capacity"
            );
        });
        {
            let queue = lock_or_recover(&service.events);
            assert_eq!(queue.events.len(), MAX_EVENT_QUEUE, "{kind}");
            assert_eq!(queue.url_count, 1, "{kind}");
            assert_eq!(queue.log_count, 0, "{kind}");
            assert_eq!(queue.streams.count, stream_count - 1, "{kind}");
            assert_eq!(queue.streams.bytes, rest_bytes * (stream_count - 1), "{kind}");
            assert_eq!(queue.stream_backlogs.len(), 1, "{kind}");
            assert!(!queue
                .stream_backlogs
                .contains_key(&(TEST_OWNER, "oldest".to_owned())));
        }

        let mut drained = Vec::new();
        loop {
            let batch = service.poll_events();
            if batch.is_empty() {
                break;
            }
            drained.extend(batch);
        }
        assert!(drained.iter().any(|event| matches!(
            event,
            CoreEvent::OpenExternalUrl { url } if url == "https://example.test/keep"
        )));
        assert!(!drained.iter().any(|event| matches!(
            event,
            CoreEvent::StreamMessage { stream_id, .. } if stream_id == "oldest"
        )));
        let found = drained.iter().any(|event| match (kind, event) {
            ("stream_closed", CoreEvent::StreamClosed { stream_id, .. }) => {
                stream_id == "closing_stream"
            }
            ("server_status", CoreEvent::ServerStatus { status }) => status.state == "running",
            ("voice_transcript", CoreEvent::VoiceTranscript { text, generation, .. }) => {
                text == "hello" && *generation == 42
            }
            _ => false,
        });
        assert!(found, "{kind}: event must be present in drained batches");
        let queue = lock_or_recover(&service.events);
        assert_eq!(queue.url_count, 0, "{kind}");
        assert_eq!(queue.streams.count, 0, "{kind}");
        assert_eq!(queue.streams.bytes, 0, "{kind}");
        assert!(queue.stream_backlogs.is_empty(), "{kind}");
    }

    // When a LogLine is present at capacity, prefer evicting the LogLine over StreamMessage.
    let (_data_dir, service) = test_service();
    {
        let mut queue = lock_or_recover(&service.events);
        queue.push_owned(
            TEST_OWNER,
            CoreEvent::LogLine {
                line: "drop-me".to_owned(),
            },
        );
        for index in 0..MAX_EVENT_QUEUE - 1 {
            let mut item = QueuedEvent::new(TEST_OWNER, stream_message("kept", json!(index)));
            item.stream_generation = Some(1);
            item.stream_bytes = 3;
            assert!(queue.insert(item).0.is_none());
        }
        assert_eq!(queue.log_count, 1);
        assert_eq!(queue.streams.count, MAX_EVENT_QUEUE - 1);
    }
    AgyService::finish_rpc(
        &service.events,
        &service.rpc_bytes,
        TEST_OWNER,
        RpcDestination::Event("rpc_prefers_log".to_owned()),
        Ok(raw_value(json!({}))),
        Arc::clone(&service.rpc_slots).try_acquire_owned().unwrap(),
        AgyService::reserve_rpc_bytes(&service.rpc_bytes, RPC_RESULT_RESERVE).unwrap(),
    );
    let queue = lock_or_recover(&service.events);
    assert_eq!(queue.log_count, 0);
    assert_eq!(queue.streams.count, MAX_EVENT_QUEUE - 1);
}

#[test]
fn stream_event_budget_reserves_pool_statuses_and_voice_transcript() {
    let min_reserved = MAX_PENDING_RPCS
        + MAX_ACTIVE_STREAMS
        + MAX_OPEN_URLS
        + (MAX_POOL_WORKERS + 1)
        + 2
        + 1;
    let actual_reserved = MAX_EVENT_QUEUE - super::super::MAX_STREAM_EVENTS;
    assert!(
        actual_reserved >= min_reserved,
        "reserved {actual_reserved} slots, need at least {min_reserved} (17 PoolWorkerStatus + VoiceTranscript)"
    );
}

#[cfg(unix)]
#[test]
fn non_evictable_event_logs_warn_when_nothing_is_evictable() {
    let dir = tempfile::tempdir().unwrap();
    let (log_path, _guard) = crate::diag_log::override_log_path_for_tag(dir.path(), "EVENTS");
    let (_data_dir, service) = test_service();
    {
        let mut queue = lock_or_recover(&service.events);
        for index in 0..MAX_EVENT_QUEUE {
            queue.push_owned(
                EventOwner::Global,
                CoreEvent::StreamClosed {
                    stream_id: format!("s{index}"),
                    error: None,
                },
            );
        }
        assert_eq!(queue.events.len(), MAX_EVENT_QUEUE);
        assert_eq!(queue.log_count, 0);
        assert_eq!(queue.streams.count, 0);
    }

    let notice = AgyService::finish_rpc(
        &service.events,
        &service.rpc_bytes,
        TEST_OWNER,
        RpcDestination::Event("dropped_rpc".to_owned()),
        Ok(raw_value(json!({}))),
        Arc::clone(&service.rpc_slots).try_acquire_owned().unwrap(),
        AgyService::reserve_rpc_bytes(&service.rpc_bytes, RPC_RESULT_RESERVE).unwrap(),
    );
    EventQueue::notify_wakeup(&service.events, notice);
    service.rt.block_on(async {
        register_test_stream(&service.server, "dropped_stream", 7);
    });
    let notice = lock_or_recover(&service.server).finish_stream(
        "dropped_stream".to_owned(),
        7,
        None,
        &service.events,
    );
    EventQueue::notify_wakeup(&service.events, notice);
    let notice = lock_or_recover(&service.events).push_owned(
        TEST_OWNER,
        CoreEvent::ServerStatus {
            status: ServerStatus {
                state: "error".to_owned(),
                ..ServerStatus::default()
            },
        },
    );
    EventQueue::notify_wakeup(&service.events, notice);
    let notice = lock_or_recover(&service.events).push_owned(
        EventOwner::Global,
        CoreEvent::VoiceTranscript {
            target_key: "main".to_owned(),
            text: "dropped".to_owned(),
            is_final: true,
            generation: 9999,
        },
    );
    EventQueue::notify_wakeup(&service.events, notice);

    assert_eq!(lock_or_recover(&service.events).events.len(), MAX_EVENT_QUEUE);
    let contents = std::fs::read_to_string(&log_path).expect("WARN log file must be created");
    for needle in [
        "[WARN] [EVENTS]",
        "rpcResult",
        "dropped_rpc",
        "streamClosed",
        "dropped_stream",
        "serverStatus",
        "voiceTranscript",
    ] {
        assert!(
            contents.contains(needle),
            "expected {needle:?} in log:\n{contents}"
        );
    }
}

#[test]
fn dropped_event_logging_is_rate_limited_and_deferred_outside_lock() {
    let mut queue = EventQueue::default();
    for index in 0..MAX_EVENT_QUEUE {
        queue.push_owned(
            EventOwner::Global,
            CoreEvent::StreamClosed {
                stream_id: format!("s{index}"),
                error: None,
            },
        );
    }
    let drop_transcript = |queue: &mut EventQueue, generation: u64| {
        queue.push_owned(
            EventOwner::Global,
            CoreEvent::VoiceTranscript {
                target_key: "main".to_owned(),
                text: "dropped".to_owned(),
                is_final: true,
                generation,
            },
        )
    };

    let first = drop_transcript(&mut queue, 10_000);
    assert!(
        first.drop_logs.len() == 1
            && first.drop_logs[0].contains("voiceTranscript")
            && !first.drop_logs[0].contains("suppressed="),
        "expected first dropped transcript notice, got {:?}",
        first.drop_logs
    );
    assert!(drop_transcript(&mut queue, 10_001).drop_logs.is_empty());
    assert!(drop_transcript(&mut queue, 10_002).drop_logs.is_empty());

    queue
        .drop_log_rates
        .get_mut("voiceTranscript")
        .unwrap()
        .last_logged_at -= Duration::from_secs(6);
    let after_window = drop_transcript(&mut queue, 10_003);
    assert!(
        after_window.drop_logs.len() == 1 && after_window.drop_logs[0].contains("suppressed=2"),
        "expected suppressed=2 after burst window, got {:?}",
        after_window.drop_logs
    );
}

#[test]
fn event_notice_merge_preserves_multiple_drop_logs() {
    let mut queue = EventQueue::default();
    for index in 0..MAX_EVENT_QUEUE {
        queue.push_owned(
            EventOwner::Global,
            CoreEvent::StreamClosed {
                stream_id: format!("s{index}"),
                error: None,
            },
        );
    }

    let first = queue.push_owned(
        TEST_OWNER,
        CoreEvent::ServerStatus {
            status: ServerStatus {
                state: "error".to_owned(),
                ..ServerStatus::default()
            },
        },
    );
    let second = queue.push_owned(
        EventOwner::Global,
        CoreEvent::VoiceTranscript {
            target_key: "main".to_owned(),
            text: "dropped".to_owned(),
            is_final: true,
            generation: 10_000,
        },
    );

    let merged = first.merge(second);
    assert_eq!(merged.drop_logs.len(), 2, "got {:?}", merged.drop_logs);
    assert!(merged.drop_logs[0].contains("serverStatus"));
    assert!(merged.drop_logs[1].contains("voiceTranscript"));
}

#[test]
fn voice_transcript_is_capped_at_reserve_and_pool_status_evicts_stream() {
    use super::super::VOICE_TRANSCRIPT_RESERVE;
    let mut queue = EventQueue::default();
    let total = VOICE_TRANSCRIPT_RESERVE + 5;
    for index in 0..total {
        let notice = queue.push_owned(
            EventOwner::Global,
            CoreEvent::VoiceTranscript {
                target_key: "main".to_owned(),
                text: format!("t{index}"),
                is_final: true,
                generation: index as u64,
            },
        );
        assert!(notice.drop_logs.is_empty());
    }
    assert_eq!(queue.transcript_count, VOICE_TRANSCRIPT_RESERVE);
    assert_eq!(queue.events.len(), VOICE_TRANSCRIPT_RESERVE);
    let generations: Vec<u64> = queue
        .drain_batch()
        .into_iter()
        .map(|ev| match ev {
            CoreEvent::VoiceTranscript { generation, .. } => generation,
            other => panic!("unexpected event: {other:?}"),
        })
        .collect();
    assert_eq!(
        generations,
        (5..total as u64).collect::<Vec<_>>(),
        "expected oldest VoiceTranscript events to be evicted"
    );
    assert_eq!(queue.transcript_count, 0);

    // PoolWorkerStatus must evict oldest StreamMessage when queue is full of stream messages.
    for index in 0..MAX_EVENT_QUEUE {
        let mut item = QueuedEvent::new(TEST_OWNER, stream_message("s", json!(index)));
        item.stream_generation = Some(1);
        item.stream_bytes = 3;
        assert!(queue.insert(item).0.is_none());
    }
    let notice = queue.push_owned(
        EventOwner::Pool {
            profile_id: "p1".to_owned(),
            generation: 1,
        },
        CoreEvent::PoolWorkerStatus {
            profile_id: "p1".to_owned(),
            status: ServerStatus {
                state: "running".to_owned(),
                ..ServerStatus::default()
            },
        },
    );
    assert!(notice.drop_logs.is_empty());
    assert_eq!(queue.events.len(), MAX_EVENT_QUEUE);
    assert_eq!(queue.streams.count, MAX_EVENT_QUEUE - 1);
    assert!(matches!(
        queue.events.back().map(|item| &item.event),
        Some(CoreEvent::PoolWorkerStatus { profile_id, status })
            if profile_id == "p1" && status.state == "running"
    ));
}

#[test]
fn queued_payload_heap_is_close_to_json_size() {
    let mut json_str = String::with_capacity(4_600_000);
    json_str.push('[');
    let mut i = 0u32;
    while json_str.len() < 4_500_000 {
        if i > 0 {
            json_str.push(',');
        }
        json_str.push_str(r#"{"k":"v","n":123,"ok":true,"s":"hello world"}"#);
        i += 1;
    }
    json_str.push(']');
    let json_len = json_str.len();

    let before = crate::test_alloc::live_bytes();
    let event = CoreEvent::StreamMessage {
        stream_id: "mem".to_owned(),
        payload: serde_json::from_str(&json_str).unwrap(),
    };
    let item = QueuedEvent::new(TEST_OWNER, event);
    let after = crate::test_alloc::live_bytes();
    let live = (after - before).max(0) as usize;
    assert!(
        live >= json_len / 2 && live < json_len * 2,
        "queued payload live heap {live} bytes outside [0.5x, 2x) of json size {json_len} bytes (ratio {:.2}x)",
        live as f64 / json_len as f64
    );
    drop(item);
}
