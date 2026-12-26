use super::events::{EventNotice, EventQueue, QueuedEvent};
use super::{AgyService, CoreEvent, ServerState, Subscription};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::server::{bounded_log_line, MAX_LOG_BYTES};
use serde_json::value::RawValue;
use serde_json::{json, Value};
use std::sync::{Arc, Mutex};

impl ServerState {
    pub(super) fn take_aborted_streams(&mut self) -> Vec<(String, Subscription)> {
        self.subscriptions
            .drain()
            .map(|(stream_id, subscription)| {
                subscription.task.abort();
                (stream_id, subscription)
            })
            .collect()
    }

    #[cfg(test)]
    pub(super) fn abort_streams(&mut self) -> Vec<String> {
        self.take_aborted_streams()
            .into_iter()
            .map(|(stream_id, _)| stream_id)
            .collect()
    }

    pub(super) fn is_current_stream(&self, stream_id: &str, generation: u64) -> bool {
        self.subscriptions
            .get(stream_id)
            .is_some_and(|stream| stream.generation == generation)
    }

    pub(super) fn stop_stream(&mut self, stream_id: &str, events: &Mutex<EventQueue>) {
        if let Some(subscription) = self.subscriptions.remove(stream_id) {
            subscription.task.abort();
        }
        lock_or_recover(events).discard_stream_events(Some(&self.owner()), Some(stream_id));
    }

    pub(super) fn finish_stream(
        &mut self,
        stream_id: String,
        generation: u64,
        error: Option<String>,
        events: &Mutex<EventQueue>,
    ) -> EventNotice {
        if self.is_current_stream(&stream_id, generation) {
            if let Some(subscription) = self.subscriptions.remove(&stream_id) {
                let error = error.map(|error| {
                    if error.capacity() > MAX_LOG_BYTES {
                        bounded_log_line(&error).to_owned()
                    } else {
                        error
                    }
                });
                let mut item =
                    QueuedEvent::new(self.owner(), CoreEvent::StreamClosed { stream_id, error });
                item.stream_generation = Some(generation);
                item._slot = Some(subscription.close_slot);
                return lock_or_recover(events).insert(item).1;
            }
        }
        EventNotice::none()
    }
}

impl AgyService {
    pub(super) async fn push_stream_event_into(
        server: &Mutex<ServerState>,
        generation: u64,
        events: &Mutex<EventQueue>,
        stream_id: &str,
        payload: Box<RawValue>,
        stream_bytes: usize,
    ) -> CoreResult<()> {
        let capacity = Arc::clone(&lock_or_recover(events).stream_capacity);
        let event = CoreEvent::StreamMessage {
            stream_id: stream_id.to_string(),
            payload,
        };
        let owner = lock_or_recover(server).owner();
        let mut item = QueuedEvent::new(owner, event);
        item.stream_generation = Some(generation);
        item.stream_bytes = stream_bytes;
        item.event_bytes = item.event_bytes.max(stream_bytes);
        loop {
            // Register before checking capacity so a concurrent drain cannot be missed.
            let available = capacity.notified();
            let (pending, wakeup) = {
                let active = lock_or_recover(server);
                if !active.is_current_stream(stream_id, generation) {
                    return Err(CoreError::StartSuperseded);
                }
                lock_or_recover(events).push_stream(item)
            };
            let Some(pending) = pending else {
                EventQueue::notify_wakeup(events, wakeup);
                return Ok(());
            };
            item = pending;
            available.await;
        }
    }

    pub fn start_stream(
        &self,
        stream_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        crate::connect::check_rpc_body_size(body_json.len(), "stream")?;
        let _lifecycle = lock_or_recover(&self.lifecycle);
        self.start_stream_on(
            Arc::clone(&self.server),
            stream_id,
            service,
            method,
            body_json,
        )
    }

    pub(super) fn start_stream_on(
        &self,
        server: Arc<Mutex<ServerState>>,
        stream_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        lock_or_recover(&self.rpcs).ensure_open()?;
        let mut current = lock_or_recover(&server);
        let client = current
            .running
            .as_ref()
            .map(|running| running.client.clone())
            .ok_or(CoreError::NotRunning)?;
        let body: Value = if body_json.trim().is_empty() {
            json!({})
        } else {
            serde_json::from_str(&body_json)?
        };

        // Invalidate queued messages and completion even if the old task already returned.
        current.stop_stream(&stream_id, &self.events);
        // Keep the reservation until the stream ends and its closure has been polled.
        let close_slot = Arc::clone(&self.stream_slots)
            .try_acquire_owned()
            .map_err(|_| {
                CoreError::Transport(
                    "too many active streams or undelivered stream closures".to_string(),
                )
            })?;
        current.next_subscription += 1;
        let generation = current.next_subscription;

        let events = Arc::clone(&self.events);
        let server = Arc::clone(&server);
        let id_clone = stream_id.clone();

        let handle = self.rt.spawn(async move {
            let events_for_msg = Arc::clone(&events);
            let server_for_msg = Arc::clone(&server);
            let id_for_msg = id_clone.clone();
            let res = client
                .call_server_stream_with_backpressure(
                    &service,
                    &method,
                    &body,
                    move |payload, stream_bytes| {
                        let events = Arc::clone(&events_for_msg);
                        let server = Arc::clone(&server_for_msg);
                        let stream_id = id_for_msg.clone();
                        async move {
                            Self::push_stream_event_into(
                                &server,
                                generation,
                                &events,
                                &stream_id,
                                payload,
                                stream_bytes,
                            )
                            .await
                        }
                    },
                )
                .await;

            let wakeup = lock_or_recover(&server).finish_stream(
                id_clone,
                generation,
                res.err().map(|e| e.to_string()),
                &events,
            );
            EventQueue::notify_wakeup(&events, wakeup);
        });

        current.subscriptions.insert(
            stream_id,
            Subscription {
                generation,
                task: handle.abort_handle(),
                close_slot,
            },
        );
        Ok(())
    }

    pub fn stop_stream(&self, stream_id: &str) {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        lock_or_recover(&self.server).stop_stream(stream_id, &self.events);
        let workers: Vec<Arc<Mutex<ServerState>>> =
            lock_or_recover(&self.pool).values().cloned().collect();
        for worker in workers {
            lock_or_recover(&worker).stop_stream(stream_id, &self.events);
        }
    }

    #[cfg(test)]
    pub fn stop_all_streams(&self) {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let mut current = lock_or_recover(&self.server);
        current.abort_streams();
        let workers: Vec<Arc<Mutex<ServerState>>> =
            lock_or_recover(&self.pool).values().cloned().collect();
        for worker in workers {
            lock_or_recover(&worker).abort_streams();
        }
        lock_or_recover(&self.events).discard_stream_events(None, None);
    }
}
