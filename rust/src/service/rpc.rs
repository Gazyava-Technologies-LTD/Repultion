use super::events::{event_json_bytes, json_bytes, EventNotice, EventOwner, EventQueue, QueuedEvent};
use super::{AgyService, CoreEvent, ServerState, RPC_RESULT_RESERVE};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use futures_util::future::{AbortHandle as RpcAbortHandle, Abortable};
use serde_json::value::RawValue;
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tokio::sync::{oneshot, OwnedSemaphorePermit, Semaphore};

#[derive(Clone, Eq, Hash, PartialEq)]
enum RpcKey {
    Request(String),
    Unary(u64),
}

pub(super) enum RpcDestination {
    Event(String),
    Unary(oneshot::Sender<CoreResult<Box<RawValue>>>),
}

struct PendingRpc {
    owner: EventOwner,
    abort: RpcAbortHandle,
    task: tokio::task::Id,
}

#[derive(Default)]
pub(super) struct RpcRegistry {
    pending: HashMap<RpcKey, PendingRpc>,
    shutting_down: bool,
}

impl RpcRegistry {
    #[cfg(test)]
    pub(super) fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    pub(super) fn shut_down(&mut self) {
        self.shutting_down = true;
        for rpc in self.pending.values() {
            rpc.abort.abort();
        }
    }

    pub(super) fn is_shutting_down(&self) -> bool {
        self.shutting_down
    }

    pub(super) fn reopen(&mut self) {
        self.shutting_down = false;
    }

    pub(super) fn cancel_owner(&self, owner: &EventOwner) {
        for rpc in self.pending.values().filter(|rpc| &rpc.owner == owner) {
            rpc.abort.abort();
        }
    }

    pub(super) fn ensure_open(&self) -> CoreResult<()> {
        if self.shutting_down {
            return Err(CoreError::Transport("service is shutting down".to_string()));
        }
        Ok(())
    }
}

impl AgyService {
    pub fn rpc_unary(&self, service: &str, method: &str, body_json: &str) -> CoreResult<Value> {
        let (send, receive) = oneshot::channel();
        self.queue_rpc(
            Some(&self.server),
            RpcDestination::Unary(send),
            service.to_owned(),
            method.to_owned(),
            body_json.to_owned(),
        )?;
        let raw = self
            .rt
            .block_on(receive)
            .map_err(|error| CoreError::Transport(error.to_string()))??;
        serde_json::from_str(raw.get())
            .map_err(|e| CoreError::Transport(format!("{method} invalid json: {e}")))
    }

    pub fn rpc_async(
        &self,
        request_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        self.queue_rpc(
            Some(&self.server),
            RpcDestination::Event(request_id),
            service,
            method,
            body_json,
        )
    }

    pub fn cancel_rpc(&self, request_id: &str) -> bool {
        let mut rpcs = lock_or_recover(&self.rpcs);
        if let Some(rpc) = rpcs.pending.remove(&RpcKey::Request(request_id.to_owned())) {
            rpc.abort.abort();
            true
        } else {
            false
        }
    }

    pub(super) fn reserve_rpc_bytes(
        budget: &Arc<Semaphore>,
        bytes: usize,
    ) -> CoreResult<OwnedSemaphorePermit> {
        let exhausted = || CoreError::Transport("global RPC byte budget exceeded".to_string());
        let bytes = u32::try_from(bytes).map_err(|_| exhausted())?;
        Arc::clone(budget)
            .try_acquire_many_owned(bytes)
            .map_err(|_| exhausted())
    }

    pub(super) fn queue_rpc(
        &self,
        server: Option<&Mutex<ServerState>>,
        destination: RpcDestination,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        crate::connect::check_rpc_body_size(body_json.len(), "request")?;
        let current = server.map(lock_or_recover);
        let mut rpcs = lock_or_recover(&self.rpcs);
        rpcs.ensure_open()?;
        let (key, result_reserve) = match &destination {
            RpcDestination::Event(id) => (
                RpcKey::Request(id.clone()),
                RPC_RESULT_RESERVE.saturating_add(json_bytes(id)),
            ),
            RpcDestination::Unary(_) => (RpcKey::Unary(self.new_generation()), RPC_RESULT_RESERVE),
        };
        if rpcs.pending.contains_key(&key) {
            return Err(CoreError::InvalidInput(
                "RPC requestId is already in flight".to_string(),
            ));
        }
        let slot = Arc::clone(&self.rpc_slots)
            .try_acquire_owned()
            .map_err(|_| {
                CoreError::Transport(
                    "too many pending RPCs; try again after polling events".to_string(),
                )
            })?;
        let mut bytes = Self::reserve_rpc_bytes(&self.rpc_bytes, result_reserve)?;
        let owner = current
            .as_ref()
            .map_or(EventOwner::Global, |state| state.owner());
        let (client, effective_service) = if let Some((remote_id, inner_service)) =
            crate::ssh_remote::parse_remote_service_route(&service)
        {
            if let Some(remote_client) = self.ssh_remotes.client_for(&remote_id) {
                (Some(remote_client), inner_service)
            } else {
                (
                    current
                        .as_ref()
                        .and_then(|state| state.running.as_ref())
                        .map(|running| running.client.clone()),
                    service,
                )
            }
        } else {
            (
                current
                    .as_ref()
                    .and_then(|state| state.running.as_ref())
                    .map(|running| running.client.clone()),
                service,
            )
        };
        let service = effective_service;
        let Some(client) = client else {
            let wakeup = Self::finish_rpc(
                &self.events,
                &self.rpc_bytes,
                owner,
                destination,
                Err(CoreError::NotRunning),
                slot,
                bytes,
            );
            drop(rpcs);
            drop(current);
            EventQueue::notify_wakeup(&self.events, wakeup);
            return Ok(());
        };

        let request_bytes = Self::reserve_rpc_bytes(
            &self.rpc_bytes,
            body_json
                .len()
                .saturating_add(service.len())
                .saturating_add(method.len()),
        )?;
        let budget = Arc::clone(&self.rpc_bytes);
        let events = Arc::clone(&self.events);
        let registry = Arc::clone(&self.rpcs);
        let ssh_remotes = Arc::clone(&self.ssh_remotes);
        let task_key = key.clone();
        let task_owner = owner.clone();
        let (abort, registration) = RpcAbortHandle::new_pair();
        let handle = self.rt.spawn(async move {
            let reply = Abortable::new(
                async {
                    let mut request_bytes = request_bytes;
                    let input_bytes = body_json.len();
                    let payload = if body_json.trim().is_empty() {
                        drop(body_json);
                        if 2 > input_bytes {
                            request_bytes
                                .merge(Self::reserve_rpc_bytes(&budget, 2 - input_bytes)?);
                        }
                        b"{}".to_vec()
                    } else {
                        let raw = RawValue::from_string(body_json).map_err(|error| {
                            CoreError::InvalidInput(format!("invalid json body: {error}"))
                        })?;
                        crate::connect::check_rpc_body_size(raw.get().len(), &method)?;
                        Box::<str>::from(raw).into_string().into_bytes()
                    };

                    if service == crate::ssh_remote::REMOTING_SERVICE
                        && method == "DisconnectRemote"
                    {
                        if let Ok(val) = serde_json::from_slice::<Value>(&payload) {
                            if let Some(rid) = val
                                .get("remoteId")
                                .or_else(|| val.get("remote_id"))
                                .and_then(Value::as_str)
                            {
                                if ssh_remotes.disconnect(rid) {
                                    return Ok(RawValue::from_string("{}".to_owned())
                                        .expect("static valid json"));
                                }
                            }
                        }
                    }

                    let save_remote_fallback_payload =
                        if service == crate::ssh_remote::REMOTING_SERVICE
                            && method == "SaveRemote"
                        {
                            Some(payload.clone())
                        } else {
                            None
                        };

                    let rpc_res = client
                        .call_unary_json(&service, &method, payload, |len| {
                            bytes.merge(Self::reserve_rpc_bytes(&budget, len)?);
                            Ok(())
                        })
                        .await;

                    if service == crate::ssh_remote::REMOTING_SERVICE {
                        let is_unimplemented = matches!(
                            &rpc_res,
                            Err(CoreError::Rpc { code, .. }) if code == "unimplemented"
                        );
                        if is_unimplemented {
                            let fallback_val = match method.as_str() {
                                "ListConnectedRemotes" => Some(ssh_remotes.list_connected_json()),
                                "ListRemotes" => Some(ssh_remotes.list_saved_json()),
                                "SaveRemote" => {
                                    if let Some(raw_payload) = save_remote_fallback_payload {
                                        if let Ok(val) =
                                            serde_json::from_slice::<Value>(&raw_payload)
                                        {
                                            ssh_remotes.save_remote_from_body(&val);
                                        }
                                    }
                                    Some(serde_json::json!({}))
                                }
                                "DisconnectRemote" => Some(serde_json::json!({})),
                                _ => None,
                            };
                            if let Some(val) = fallback_val {
                                let encoded = serde_json::to_string(&val)?;
                                return RawValue::from_string(encoded).map_err(|e| {
                                    CoreError::Transport(format!("{method} fallback json: {e}"))
                                });
                            }
                        }
                    }

                    rpc_res
                },
                registration,
            )
            .await;

            let mut rpcs = lock_or_recover(&registry);
            let Some(pending) = rpcs.pending.get(&task_key) else {
                return;
            };
            if pending.task != tokio::task::id() {
                return;
            }
            let result = if pending.abort.is_aborted() {
                Err(CoreError::Transport(
                    "RPC cancelled because the server stopped".to_string(),
                ))
            } else {
                reply.unwrap_or_else(|_| Err(CoreError::Transport("RPC cancelled".to_string())))
            };
            rpcs.pending.remove(&task_key);
            let wakeup = Self::finish_rpc(
                &events,
                &budget,
                task_owner,
                destination,
                result,
                slot,
                bytes,
            );
            drop(rpcs);
            EventQueue::notify_wakeup(&events, wakeup);
        });
        rpcs.pending.insert(
            key,
            PendingRpc {
                owner,
                abort,
                task: handle.id(),
            },
        );
        Ok(())
    }

    pub(super) fn finish_rpc(
        events: &Mutex<EventQueue>,
        budget: &Arc<Semaphore>,
        owner: EventOwner,
        destination: RpcDestination,
        result: CoreResult<Box<RawValue>>,
        slot: OwnedSemaphorePermit,
        mut bytes: OwnedSemaphorePermit,
    ) -> EventNotice {
        let request_id = match destination {
            RpcDestination::Event(request_id) => request_id,
            RpcDestination::Unary(sender) => {
                let _ = sender.send(result);
                return EventNotice::none();
            }
        };
        let event = match result {
            Ok(data) => CoreEvent::RpcResult {
                request_id,
                ok: true,
                data: Some(data),
                error: None,
            },
            Err(error) => CoreEvent::RpcResult {
                request_id,
                ok: false,
                data: None,
                error: Some(error.to_string()),
            },
        };
        let mut item = QueuedEvent::new(owner, event);
        let extra = item.event_bytes.saturating_sub(bytes.num_permits());
        if extra != 0 {
            match Self::reserve_rpc_bytes(budget, extra) {
                Ok(extra) => bytes.merge(extra),
                Err(error) => {
                    if let CoreEvent::RpcResult {
                        ok,
                        data,
                        error: event_error,
                        ..
                    } = &mut item.event
                    {
                        *ok = false;
                        *data = None;
                        *event_error = Some(error.to_string());
                    }
                    item.event_bytes = event_json_bytes(&item.event);
                }
            }
        }
        let Some(reservation) = bytes.split(item.event_bytes) else {
            crate::diag_log::log_line("ERROR", "RPC", "RPC result exceeds its byte reservation");
            return EventNotice::none();
        };
        item._slot = Some(slot);
        item._rpc_bytes = Some(reservation);
        lock_or_recover(events).insert(item).1
    }
}
