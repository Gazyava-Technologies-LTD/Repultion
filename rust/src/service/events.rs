use super::{
    AgyService, MAX_BATCH_EVENTS_BYTES, MAX_EVENT_QUEUE, MAX_OPEN_URLS, MAX_STREAM_BYTES,
    MAX_STREAM_BYTES_PER_ID, MAX_STREAM_EVENTS, MAX_STREAM_EVENTS_PER_ID,
    VOICE_TRANSCRIPT_RESERVE,
};
use crate::lock_or_recover;
use crate::server::{bounded_log_line, ServerStatus, MAX_LOG_BYTES};
use serde::Serialize;
use serde_json::value::RawValue;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::{Notify, OwnedSemaphorePermit};

const DROP_LOG_INTERVAL: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Serialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum CoreEvent {
    ServerStatus {
        status: ServerStatus,
    },
    PoolWorkerStatus {
        profile_id: String,
        status: ServerStatus,
    },
    StreamMessage {
        stream_id: String,
        payload: Box<RawValue>,
    },
    StreamClosed {
        stream_id: String,
        error: Option<String>,
    },
    OpenExternalUrl {
        url: String,
    },
    LogLine {
        line: String,
    },
    RpcResult {
        request_id: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<Box<RawValue>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    VoiceState {
        state: crate::voice::VoiceState,
    },
    VoiceModeState {
        state: crate::voice::VoiceModeState,
    },
    VoiceTranscript {
        target_key: String,
        text: String,
        is_final: bool,
        #[serde(default)]
        generation: u64,
    },
}

#[derive(Default)]
pub(super) struct StreamBacklog {
    pub(super) count: usize,
    pub(super) bytes: usize,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
pub(crate) enum EventOwner {
    Primary { generation: u64 },
    Pool { profile_id: String, generation: u64 },
    Global,
}

pub(super) fn json_bytes(value: &impl Serialize) -> usize {
    #[derive(Default)]
    struct Counter(usize);

    impl std::io::Write for Counter {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(buf.len());
            Ok(buf.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let mut counter = Counter::default();
    serde_json::to_writer(&mut counter, value).map_or(usize::MAX, |()| counter.0)
}

pub(super) fn event_json_bytes(event: &CoreEvent) -> usize {
    match event {
        CoreEvent::StreamMessage { stream_id, payload } => {
            r#"{"type":"streamMessage","streamId":,"payload":}"#
                .len()
                .saturating_add(json_bytes(stream_id))
                .saturating_add(payload.get().len())
        }
        CoreEvent::RpcResult {
            request_id,
            ok,
            data,
            error,
        } => {
            let mut len = r#"{"type":"rpcResult","requestId":,"ok":}"#
                .len()
                .saturating_add(json_bytes(request_id))
                .saturating_add(if *ok { 4 } else { 5 });
            if let Some(raw) = data {
                len = len
                    .saturating_add(r#","data":"#.len())
                    .saturating_add(raw.get().len());
            }
            if let Some(err) = error {
                len = len
                    .saturating_add(r#","error":"#.len())
                    .saturating_add(json_bytes(err));
            }
            len
        }
        other => json_bytes(other),
    }
}

fn evicts_stream_on_overflow(event: &CoreEvent) -> bool {
    matches!(
        event,
        CoreEvent::RpcResult { .. }
            | CoreEvent::StreamClosed { .. }
            | CoreEvent::ServerStatus { .. }
            | CoreEvent::PoolWorkerStatus { .. }
            | CoreEvent::VoiceTranscript { .. }
    )
}

fn dropped_event_kind(event: &CoreEvent) -> &'static str {
    match event {
        CoreEvent::RpcResult { .. } => "rpcResult",
        CoreEvent::StreamClosed { .. } => "streamClosed",
        CoreEvent::ServerStatus { .. } => "serverStatus",
        CoreEvent::PoolWorkerStatus { .. } => "poolWorkerStatus",
        CoreEvent::VoiceTranscript { .. } => "voiceTranscript",
        CoreEvent::VoiceState { .. } => "voiceState",
        CoreEvent::VoiceModeState { .. } => "voiceModeState",
        CoreEvent::OpenExternalUrl { .. } => "openExternalUrl",
        CoreEvent::StreamMessage { .. } => "streamMessage",
        CoreEvent::LogLine { .. } => "logLine",
    }
}

fn dropped_event_detail(event: &CoreEvent) -> String {
    match event {
        CoreEvent::RpcResult { request_id, ok, .. } => {
            format!("kind=rpcResult request_id={request_id} ok={ok}")
        }
        CoreEvent::StreamClosed { stream_id, .. } => {
            format!("kind=streamClosed stream_id={stream_id}")
        }
        CoreEvent::ServerStatus { status } => {
            format!("kind=serverStatus state={}", status.state)
        }
        CoreEvent::PoolWorkerStatus { profile_id, status } => {
            format!(
                "kind=poolWorkerStatus profile_id={profile_id} state={}",
                status.state
            )
        }
        CoreEvent::VoiceTranscript { generation, .. } => {
            format!("kind=voiceTranscript generation={generation}")
        }
        CoreEvent::VoiceState { state } => {
            format!(
                "kind=voiceState phase={} generation={}",
                state.phase, state.generation
            )
        }
        CoreEvent::VoiceModeState { state } => {
            format!(
                "kind=voiceModeState phase={} generation={}",
                state.phase, state.generation
            )
        }
        CoreEvent::OpenExternalUrl { .. } => "kind=openExternalUrl".to_owned(),
        CoreEvent::StreamMessage { stream_id, .. } => {
            format!("kind=streamMessage stream_id={stream_id}")
        }
        CoreEvent::LogLine { .. } => "kind=logLine".to_owned(),
    }
}

pub(super) struct DropLogRateState {
    pub(super) last_logged_at: Instant,
    pub(super) suppressed: u64,
}

pub(super) struct QueuedEvent {
    pub(super) owner: EventOwner,
    pub(super) event: CoreEvent,
    pub(super) event_bytes: usize,
    pub(super) stream_generation: Option<u64>,
    pub(super) stream_bytes: usize,
    pub(super) _slot: Option<OwnedSemaphorePermit>,
    pub(super) _rpc_bytes: Option<OwnedSemaphorePermit>,
}

impl QueuedEvent {
    pub(super) fn new(owner: EventOwner, event: CoreEvent) -> Self {
        Self {
            event_bytes: event_json_bytes(&event),
            owner,
            event,
            stream_generation: None,
            stream_bytes: 0,
            _slot: None,
            _rpc_bytes: None,
        }
    }
}

pub(super) type WakeupCallback = Arc<RwLock<Option<extern "C" fn()>>>;

#[derive(Default)]
pub(crate) struct EventNotice {
    wakeup: Option<WakeupCallback>,
    #[cfg_attr(not(test), allow(dead_code))]
    pub(super) drop_logs: Vec<String>,
}

impl EventNotice {
    pub(crate) const fn none() -> Self {
        Self {
            wakeup: None,
            drop_logs: Vec::new(),
        }
    }

    pub(crate) fn from_wakeup(wakeup: Option<WakeupCallback>) -> Self {
        Self {
            wakeup,
            drop_logs: Vec::new(),
        }
    }

    fn from_drop_log(drop_log: Option<String>) -> Self {
        Self {
            wakeup: None,
            drop_logs: drop_log.into_iter().collect(),
        }
    }

    pub(crate) fn merge(mut self, other: Self) -> Self {
        self.wakeup = self.wakeup.or(other.wakeup);
        self.drop_logs.extend(other.drop_logs);
        self
    }
}

pub(crate) struct EventQueue {
    pub(super) events: VecDeque<QueuedEvent>,
    pub(super) log_count: usize,
    pub(super) url_count: usize,
    pub(super) transcript_count: usize,
    pub(super) streams: StreamBacklog,
    pub(super) stream_backlogs: HashMap<(EventOwner, String), StreamBacklog>,
    pub(super) stream_capacity: Arc<Notify>,
    pub(super) has_pending: Arc<AtomicBool>,
    pub(super) wakeup_cb: WakeupCallback,
    wakeup_armed: bool,
    wakeup_due: bool,
    pub(super) drop_log_rates: HashMap<&'static str, DropLogRateState>,
}

impl Default for EventQueue {
    fn default() -> Self {
        Self {
            events: VecDeque::new(),
            log_count: 0,
            url_count: 0,
            transcript_count: 0,
            streams: StreamBacklog::default(),
            stream_backlogs: HashMap::new(),
            stream_capacity: Arc::new(Notify::new()),
            has_pending: Arc::new(AtomicBool::new(false)),
            wakeup_cb: Arc::new(RwLock::new(None)),
            wakeup_armed: true,
            wakeup_due: false,
            drop_log_rates: HashMap::new(),
        }
    }
}

impl EventQueue {
    fn record_dropped_event(&mut self, item: &QueuedEvent) -> Option<String> {
        let kind = dropped_event_kind(&item.event);
        let now = Instant::now();
        let suppressed = match self.drop_log_rates.get_mut(kind) {
            Some(state)
                if now.saturating_duration_since(state.last_logged_at) < DROP_LOG_INTERVAL =>
            {
                state.suppressed = state.suppressed.saturating_add(1);
                return None;
            }
            Some(state) => {
                state.last_logged_at = now;
                std::mem::take(&mut state.suppressed)
            }
            None => {
                self.drop_log_rates.insert(
                    kind,
                    DropLogRateState {
                        last_logged_at: now,
                        suppressed: 0,
                    },
                );
                0
            }
        };
        let detail = dropped_event_detail(&item.event);
        let suffix = if suppressed > 0 {
            format!(" suppressed={suppressed}")
        } else {
            String::new()
        };
        Some(format!(
            "dropped event because queue is full with no evictable entries: {detail} len={} logs={} streams={}{suffix}",
            self.events.len(),
            self.log_count,
            self.streams.count,
        ))
    }

    pub(crate) fn push_owned(&mut self, owner: EventOwner, mut event: CoreEvent) -> EventNotice {
        match &mut event {
            CoreEvent::LogLine { line } if line.capacity() > MAX_LOG_BYTES => {
                *line = bounded_log_line(line).to_owned();
            }
            CoreEvent::OpenExternalUrl { .. } if self.url_count == MAX_OPEN_URLS => {
                if let Some(index) = self
                    .events
                    .iter()
                    .position(|item| matches!(item.event, CoreEvent::OpenExternalUrl { .. }))
                {
                    self.remove(index);
                }
            }
            CoreEvent::VoiceTranscript { .. }
                if self.transcript_count >= VOICE_TRANSCRIPT_RESERVE =>
            {
                if let Some(index) = self
                    .events
                    .iter()
                    .position(|item| matches!(item.event, CoreEvent::VoiceTranscript { .. }))
                {
                    self.remove(index);
                }
            }
            _ => {}
        }
        let status_index = match &event {
            CoreEvent::ServerStatus { .. } => self.events.iter().position(|item| {
                item.owner == owner && matches!(item.event, CoreEvent::ServerStatus { .. })
            }),
            CoreEvent::PoolWorkerStatus { profile_id, .. } => self.events.iter().position(|item| {
                matches!(&item.event, CoreEvent::PoolWorkerStatus { profile_id: id, .. } if id == profile_id)
            }),
            CoreEvent::VoiceState { .. } => self
                .events
                .iter()
                .position(|item| matches!(item.event, CoreEvent::VoiceState { .. })),
            CoreEvent::VoiceModeState { .. } => self
                .events
                .iter()
                .position(|item| matches!(item.event, CoreEvent::VoiceModeState { .. })),
            _ => None,
        };
        let item = QueuedEvent::new(owner, event);
        if let Some(index) = status_index {
            let has_later_transcript = matches!(item.event, CoreEvent::VoiceState { .. })
                && self
                    .events
                    .iter()
                    .skip(index + 1)
                    .any(|queued| matches!(queued.event, CoreEvent::VoiceTranscript { .. }));
            if has_later_transcript {
                self.remove(index);
                self.insert(item).1
            } else {
                self.events[index] = item;
                EventNotice::from_wakeup(self.request_wakeup())
            }
        } else {
            self.insert(item).1
        }
    }

    fn request_wakeup(&mut self) -> Option<WakeupCallback> {
        if self.events.is_empty() || !self.wakeup_armed {
            return None;
        }
        self.wakeup_armed = false;
        self.wakeup_due = true;
        Some(Arc::clone(&self.wakeup_cb))
    }

    pub(crate) fn notify_wakeup(events: &Mutex<Self>, notice: EventNotice) {
        if let Some(wakeup) = notice.wakeup {
            let callback = wakeup.read().unwrap_or_else(|err| err.into_inner());
            if let Some(cb) = *callback {
                // Claim any pending wakeup once, even if a producer races with registration.
                let due = std::mem::take(&mut lock_or_recover(events).wakeup_due);
                if due {
                    cb();
                }
            }
        }
        for msg in notice.drop_logs {
            crate::diag_log::log_line("WARN", "EVENTS", &msg);
        }
    }

    fn rearm_if_empty(&mut self) {
        if self.events.is_empty() {
            self.has_pending.store(false, Ordering::Release);
            self.wakeup_armed = true;
            self.wakeup_due = false;
        }
    }

    pub(super) fn push_stream(
        &mut self,
        item: QueuedEvent,
    ) -> (Option<QueuedEvent>, EventNotice) {
        let CoreEvent::StreamMessage { stream_id, .. } = &item.event else {
            return (Some(item), EventNotice::none());
        };
        let bytes = item.stream_bytes;
        if self.streams.count >= MAX_STREAM_EVENTS
            || self.streams.bytes + bytes > MAX_STREAM_BYTES
            || bytes > MAX_STREAM_BYTES_PER_ID
        {
            return (Some(item), EventNotice::none());
        }
        let key = (item.owner.clone(), stream_id.clone());
        if self.stream_backlogs.get(&key).is_some_and(|backlog| {
            backlog.count >= MAX_STREAM_EVENTS_PER_ID
                || backlog.bytes + bytes > MAX_STREAM_BYTES_PER_ID
        }) {
            return (Some(item), EventNotice::none());
        }
        self.insert(item)
    }

    pub(super) fn insert(&mut self, item: QueuedEvent) -> (Option<QueuedEvent>, EventNotice) {
        if self.events.len() == MAX_EVENT_QUEUE {
            // Stream messages leave room for statuses and for the reserved completion slots.
            // Prefer evicting logs; if none remain, critical events evict the oldest stream message.
            if let Some(index) = self
                .events
                .iter()
                .position(|item| matches!(item.event, CoreEvent::LogLine { .. }))
            {
                self.remove(index);
            } else if evicts_stream_on_overflow(&item.event) {
                if let Some(index) = self
                    .events
                    .iter()
                    .position(|item| matches!(item.event, CoreEvent::StreamMessage { .. }))
                {
                    self.remove(index);
                    self.stream_capacity.notify_waiters();
                } else {
                    let drop_log = self.record_dropped_event(&item);
                    return (Some(item), EventNotice::from_drop_log(drop_log));
                }
            } else {
                let drop_log = if matches!(
                    item.event,
                    CoreEvent::StreamMessage { .. } | CoreEvent::LogLine { .. }
                ) {
                    None
                } else {
                    self.record_dropped_event(&item)
                };
                return (Some(item), EventNotice::from_drop_log(drop_log));
            }
        }
        match &item.event {
            CoreEvent::LogLine { .. } => self.log_count += 1,
            CoreEvent::OpenExternalUrl { .. } => self.url_count += 1,
            CoreEvent::VoiceTranscript { .. } => self.transcript_count += 1,
            CoreEvent::StreamMessage { stream_id, .. } => {
                let backlog = self
                    .stream_backlogs
                    .entry((item.owner.clone(), stream_id.clone()))
                    .or_default();
                backlog.count += 1;
                backlog.bytes += item.stream_bytes;
                self.streams.count += 1;
                self.streams.bytes += item.stream_bytes;
            }
            _ => {}
        }
        let was_empty = self.events.is_empty();
        self.events.push_back(item);
        if was_empty {
            self.has_pending.store(true, Ordering::Release);
        }
        (None, EventNotice::from_wakeup(self.request_wakeup()))
    }

    fn remove(&mut self, index: usize) -> Option<QueuedEvent> {
        let item = self.events.remove(index)?;
        match &item.event {
            CoreEvent::LogLine { .. } => self.log_count -= 1,
            CoreEvent::OpenExternalUrl { .. } => self.url_count -= 1,
            CoreEvent::VoiceTranscript { .. } => self.transcript_count -= 1,
            CoreEvent::StreamMessage { stream_id, .. } => {
                self.streams.count -= 1;
                self.streams.bytes -= item.stream_bytes;
                let key = (item.owner.clone(), stream_id.clone());
                if let Some(backlog) = self.stream_backlogs.get_mut(&key) {
                    backlog.count -= 1;
                    backlog.bytes -= item.stream_bytes;
                    if backlog.count == 0 {
                        self.stream_backlogs.remove(&key);
                    }
                }
            }
            _ => {}
        }
        Some(item)
    }

    fn discard_where(&mut self, should_discard: impl Fn(&QueuedEvent) -> bool) {
        for index in (0..self.events.len()).rev() {
            if should_discard(&self.events[index]) {
                self.remove(index);
            }
        }
        self.rearm_if_empty();
        self.stream_capacity.notify_waiters();
    }

    pub(super) fn discard_stream_events(
        &mut self,
        owner: Option<&EventOwner>,
        stream_id: Option<&str>,
    ) {
        self.discard_where(|item| {
            item.stream_generation.is_some()
                && owner.is_none_or(|owner| owner == &item.owner)
                && match &item.event {
                    CoreEvent::StreamMessage { stream_id: id, .. }
                    | CoreEvent::StreamClosed { stream_id: id, .. } => {
                        stream_id.is_none_or(|stream_id| stream_id == id)
                    }
                    _ => false,
                }
        });
    }

    pub(super) fn discard_owner_events(&mut self, owner: &EventOwner) {
        // Completed RPC results still resolve their callers after a server change.
        self.discard_where(|item| {
            &item.owner == owner && !matches!(item.event, CoreEvent::RpcResult { .. })
        });
    }

    pub(crate) fn drain_batch(&mut self) -> Vec<CoreEvent> {
        let mut bytes = 2;
        let mut batch = Vec::new();
        while batch.len() < 256 {
            let Some(item) = self.events.front() else {
                break;
            };
            bytes = item
                .event_bytes
                .saturating_add(bytes + usize::from(!batch.is_empty()));
            if !batch.is_empty() && bytes > MAX_BATCH_EVENTS_BYTES {
                break;
            }
            if let Some(item) = self.remove(0) {
                batch.push(item.event);
            }
            if bytes >= MAX_BATCH_EVENTS_BYTES {
                break;
            }
        }
        if !batch.is_empty() {
            self.stream_capacity.notify_waiters();
        }
        self.rearm_if_empty();
        if self.events.is_empty() && self.events.capacity() > 512 {
            self.events.shrink_to(256);
        }
        batch
    }
}

impl AgyService {
    pub fn poll_events(&self) -> Vec<CoreEvent> {
        lock_or_recover(&self.events).drain_batch()
    }

    pub fn has_pending_events(&self) -> bool {
        self.has_pending.load(Ordering::Acquire)
    }

    pub fn set_event_wakeup(&self, cb: Option<extern "C" fn()>) {
        let wakeup = {
            let mut callback = self
                .wakeup_cb
                .write()
                .unwrap_or_else(|err| err.into_inner());
            *callback = cb;
            if cb.is_none() {
                return;
            }
            let mut queue = lock_or_recover(&self.events);
            // A new listener must see pending events even if the old one was already notified.
            queue.wakeup_armed = true;
            EventNotice::from_wakeup(queue.request_wakeup())
        };
        EventQueue::notify_wakeup(&self.events, wakeup);
    }
}
