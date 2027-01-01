use super::*;

#[tokio::test]
async fn full_stream_waits_for_drain_and_delivers_pending_update_in_order() {
    let server = Mutex::new(ServerState::default());
    let events = Mutex::new(EventQueue::default());
    register_test_stream(&server, "agent_state", 1);
    for index in 0..MAX_STREAM_EVENTS_PER_ID {
        assert!(lock_or_recover(&events)
            .push(stream_message("agent_state", json!(index)))
            .is_none());
    }

    let pending = AgyService::push_stream_event_into(
        &server,
        1,
        &events,
        "agent_state",
        raw_value(json!(MAX_STREAM_EVENTS_PER_ID)),
        3,
    );
    tokio::pin!(pending);
    assert!(futures_util::poll!(&mut pending).is_pending());

    let mut delivered = lock_or_recover(&events).drain_batch();
    tokio::time::timeout(Duration::from_secs(1), pending)
        .await
        .unwrap()
        .unwrap();
    while !lock_or_recover(&events).events.is_empty() {
        delivered.extend(lock_or_recover(&events).drain_batch());
    }
    assert_eq!(delivered.len(), MAX_STREAM_EVENTS_PER_ID + 1);
    for (index, event) in delivered.into_iter().enumerate() {
        assert!(matches!(
            event,
            CoreEvent::StreamMessage { stream_id, payload }
                if stream_id == "agent_state" && raw_eq(&payload, &json!(index))
        ));
    }
}

#[tokio::test]
async fn blocked_stream_does_not_enqueue_after_server_generation_changes() {
    let server = Mutex::new(ServerState::default());
    let events = Mutex::new(EventQueue::default());
    register_test_stream(&server, "agent_state", 1);
    assert!(lock_or_recover(&events)
        .push_sized(
            stream_message("agent_state", json!(1)),
            MAX_STREAM_BYTES_PER_ID,
        )
        .is_none());

    let pending = AgyService::push_stream_event_into(
        &server,
        1,
        &events,
        "agent_state",
        raw_value(json!(2)),
        1,
    );
    tokio::pin!(pending);
    assert!(futures_util::poll!(&mut pending).is_pending());

    lock_or_recover(&server).advance_generation(&events, &Mutex::new(RpcRegistry::default()), 1);
    let resumed = tokio::time::timeout(Duration::from_secs(1), pending)
        .await
        .unwrap();
    assert!(matches!(resumed, Err(CoreError::StartSuperseded)));
    assert!(matches!(
        lock_or_recover(&events).drain_batch().as_slice(),
        [CoreEvent::StreamClosed { stream_id, error: Some(err) }]
            if stream_id == "agent_state" && err == "server stopped"
    ));
}

#[tokio::test]
async fn replacing_stream_discards_queued_message_and_close() {
    let server = Mutex::new(ServerState::default());
    let events = Mutex::new(EventQueue::default());
    register_test_stream(&server, "agent_state", 1);
    register_test_stream(&server, "summaries_cloud", 2);
    AgyService::push_stream_event_into(&server, 1, &events, "agent_state", raw_value(json!(1)), 1)
        .await
        .unwrap();
    AgyService::push_stream_event_into(
        &server,
        2,
        &events,
        "summaries_cloud",
        raw_value(json!(2)),
        1,
    )
    .await
    .unwrap();

    {
        let mut active = lock_or_recover(&server);
        active.finish_stream(
            "agent_state".to_string(),
            1,
            Some("old close".to_string()),
            &events,
        );
        active.stop_stream("agent_state", &events);
    }
    register_test_stream(&server, "agent_state", 3);
    {
        let mut active = lock_or_recover(&server);
        active.finish_stream(
            "agent_state".to_string(),
            1,
            Some("late close".to_string()),
            &events,
        );
        assert!(active.is_current_stream("agent_state", 3));
    }
    assert!(
        AgyService::push_stream_event_into(
            &server,
            1,
            &events,
            "agent_state",
            raw_value(json!(9)),
            1
        )
        .await
        .is_err()
    );
    AgyService::push_stream_event_into(&server, 3, &events, "agent_state", raw_value(json!(3)), 1)
        .await
        .unwrap();
    assert!(
        matches!(lock_or_recover(&events).drain_batch().as_slice(), [
        CoreEvent::StreamMessage { stream_id: other_id, payload: other },
        CoreEvent::StreamMessage { stream_id: new_id, payload: new },
    ] if other_id == "summaries_cloud" && raw_eq(other, &json!(2)) && new_id == "agent_state" && raw_eq(new, &json!(3)))
    );
}

#[test]
fn start_stream_rejects_oversized_body_before_server_check() {
    let (_data_dir, service) = test_service();
    let huge_body = format!(
        r#"{{"blob":"{}"}}"#,
        "a".repeat(crate::connect::MAX_RPC_REQUEST_BYTES)
    );
    let error = service
        .start_stream(
            "s1".to_string(),
            "svc".to_string(),
            "StreamUpdates".to_string(),
            huge_body,
        )
        .unwrap_err();
    assert!(
        matches!(error, CoreError::InvalidInput(msg) if msg.contains("RPC request body too large"))
    );
}

#[cfg(unix)]
#[test]
fn monitor_server_aborts_active_streams_on_process_exit() {
    let (_data_dir, service) = test_service();
    service.rt.block_on(async {
        let mut command = tokio::process::Command::new("sh");
        command.args(["-c", "exit 3"]);
        let running = RunningServer::spawn_test(command);

        let mut item = QueuedEvent::new(
            EventOwner::Primary { generation: 1 },
            stream_message("agent_state", json!(0)),
        );
        item.stream_generation = Some(1);
        item.stream_bytes = MAX_STREAM_BYTES_PER_ID;
        assert!(lock_or_recover(&service.events)
            .push_stream(item)
            .0
            .is_none());

        let parked_events = Arc::clone(&service.events);
        let parked_server = Arc::clone(&service.server);
        let parked = {
            let mut server = lock_or_recover(&service.server);
            server.generation = 1;
            server.running = Some(running);
            let parked = tokio::spawn(async move {
                AgyService::push_stream_event_into(
                    &parked_server,
                    1,
                    &parked_events,
                    "agent_state",
                    raw_value(json!(999)),
                    1,
                )
                .await
            });
            server.subscriptions.insert(
                "agent_state".to_string(),
                Subscription {
                    generation: 1,
                    task: parked.abort_handle(),
                    close_slot: test_close_slot(),
                },
            );
            parked
        };
        tokio::task::yield_now().await;

        tokio::time::timeout(
            TEST_TIMEOUT,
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

        assert!(lock_or_recover(&service.server).subscriptions.is_empty());
        let parked_result = parked.await;
        assert!(
            matches!(parked_result, Err(ref err) if err.is_cancelled())
                || matches!(parked_result, Ok(Err(CoreError::StartSuperseded))),
            "expected parked stream task to be cancelled or superseded, got {parked_result:?}"
        );

        assert!(matches!(
            service.poll_events().as_slice(),
            [
                CoreEvent::StreamClosed { stream_id, error: Some(err) },
                CoreEvent::ServerStatus { status },
            ] if stream_id == "agent_state" && err == "server stopped" && status.state == "error"
        ));
        assert!(service.poll_events().is_empty());
    });
}

#[cfg(unix)]
#[test]
fn advance_generation_reports_stream_closed_for_aborted_streams() {
    let (_data_dir, service) = test_service();
    service.rt.block_on(async {
        let mut command = tokio::process::Command::new("sh");
        command.args(["-c", "exit 3"]);
        let running = RunningServer::spawn_test(command);
        let initial_generation = service.new_generation();
        let old_owner = EventOwner::Primary {
            generation: initial_generation,
        };

        let mut msg = QueuedEvent::new(
            old_owner.clone(),
            stream_message("stream_a", json!(1)),
        );
        msg.stream_generation = Some(1);
        msg.stream_bytes = 1;
        assert!(lock_or_recover(&service.events)
            .push_stream(msg)
            .0
            .is_none());

        let slot_a = Arc::clone(&service.stream_slots)
            .try_acquire_owned()
            .unwrap();
        let slot_b = Arc::clone(&service.stream_slots)
            .try_acquire_owned()
            .unwrap();
        let task_a = tokio::spawn(std::future::pending::<()>());
        let task_b = tokio::spawn(std::future::pending::<()>());
        {
            let mut server = lock_or_recover(&service.server);
            server.generation = initial_generation;
            server.running = Some(running);
            server.subscriptions.insert(
                "stream_a".to_string(),
                Subscription {
                    generation: 1,
                    task: task_a.abort_handle(),
                    close_slot: slot_a,
                },
            );
            server.subscriptions.insert(
                "stream_b".to_string(),
                Subscription {
                    generation: 2,
                    task: task_b.abort_handle(),
                    close_slot: slot_b,
                },
            );
        }

        tokio::time::timeout(
            TEST_TIMEOUT,
            AgyService::monitor_server(
                Arc::clone(&service.server),
                Arc::clone(&service.events),
                Arc::clone(&service.rpcs),
                Arc::clone(&service.next_generation),
                initial_generation,
            ),
        )
        .await
        .unwrap();

        assert!(lock_or_recover(&service.server).subscriptions.is_empty());
        assert!(task_a.await.unwrap_err().is_cancelled());
        assert!(task_b.await.unwrap_err().is_cancelled());

        // StreamClosed events must survive discarding events of the old generation.
        lock_or_recover(&service.events).discard_owner_events(&old_owner);

        let closed_before_poll = service.stream_slots.available_permits();
        let events = service.poll_events();
        let mut closed_ids: Vec<String> = events
            .iter()
            .filter_map(|event| match event {
                CoreEvent::StreamClosed {
                    stream_id,
                    error: Some(err),
                } if err == "server stopped" => Some(stream_id.clone()),
                _ => None,
            })
            .collect();
        closed_ids.sort();
        assert_eq!(closed_ids, vec!["stream_a", "stream_b"], "events: {events:?}");
        assert!(!events
            .iter()
            .any(|event| matches!(event, CoreEvent::StreamMessage { .. })));
        assert!(events.iter().any(|event| matches!(
            event,
            CoreEvent::ServerStatus { status } if status.state == "error"
        )));
        assert_eq!(closed_before_poll, MAX_ACTIVE_STREAMS - 2);
        assert_eq!(service.stream_slots.available_permits(), MAX_ACTIVE_STREAMS);
    });
}

#[cfg(any(unix, windows))]
#[test]
fn active_stream_limit_is_shared_by_primary_and_pool() {
    let (_data_dir, service) = test_service();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    lock_or_recover(&service.server).running = Some(test_server(&service, port));
    lock_or_recover(&service.pool).insert(
        "A".to_owned(),
        Arc::new(Mutex::new(ServerState {
            pool_profile: Some("A".to_owned()),
            status: ServerStatus {
                state: "running".to_owned(),
                ..ServerStatus::default()
            },
            running: Some(test_server(&service, port)),
            ..ServerState::default()
        })),
    );
    let start = |id: usize| {
        if id.is_multiple_of(2) {
            service.start_stream(
                id.to_string(),
                "svc".to_owned(),
                "Stream".to_owned(),
                "{}".to_owned(),
            )
        } else {
            service.pool_start_stream(
                id.to_string(),
                "A".to_owned(),
                "svc".to_owned(),
                "Stream".to_owned(),
                "{}".to_owned(),
            )
        }
    };
    for id in 0..MAX_ACTIVE_STREAMS {
        start(id).unwrap();
    }
    assert!(start(MAX_ACTIVE_STREAMS)
        .unwrap_err()
        .to_string()
        .contains("too many active streams"));
    start(0).unwrap();
    {
        let worker = lock_or_recover(&service.pool).get("A").cloned().unwrap();
        let mut worker = lock_or_recover(&worker);
        let stream = worker.subscriptions.get("1").unwrap();
        stream.task.abort();
        let generation = stream.generation;
        worker.finish_stream("1".to_owned(), generation, None, &service.events);
    }
    assert!(start(MAX_ACTIVE_STREAMS).is_err());
    assert!(matches!(
        service.poll_events().as_slice(),
        [CoreEvent::StreamClosed { stream_id, error: None }] if stream_id == "1"
    ));
    start(MAX_ACTIVE_STREAMS).unwrap();
    service.stop_all_streams();
    assert_eq!(service.stream_slots.available_permits(), MAX_ACTIVE_STREAMS);
    service.shutdown();
}
