use super::events::EventQueue;
use super::rpc::RpcDestination;
use super::{AgyService, CoreEvent, ServerState, StartServerOptions, MAX_POOL_WORKERS};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::server::ServerStatus;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tokio::sync::watch;

impl AgyService {
    pub(super) fn resolve_server_for_profile(
        &self,
        profile_id: &str,
    ) -> Option<Arc<Mutex<ServerState>>> {
        let trimmed = profile_id.trim();
        if trimmed.is_empty() {
            return Some(Arc::clone(&self.server));
        }
        let active = *lock_or_recover(&self.active_profile_id) == trimmed;
        if active
            && matches!(
                lock_or_recover(&self.server).status.state.as_str(),
                "running" | "starting"
            )
        {
            return Some(Arc::clone(&self.server));
        }
        if let Some(worker) = lock_or_recover(&self.pool).get(trimmed) {
            if lock_or_recover(worker).status.state != "stopped" {
                return Some(Arc::clone(worker));
            }
        }
        active.then(|| Arc::clone(&self.server))
    }

    pub fn pool_statuses(&self) -> HashMap<String, ServerStatus> {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let mut out = HashMap::new();
        let active_id = lock_or_recover(&self.active_profile_id).clone();
        if !active_id.is_empty() {
            out.insert(active_id, self.get_status());
        }
        for (profile, worker) in lock_or_recover(&self.pool).iter() {
            let status = &lock_or_recover(worker).status;
            if status.state != "stopped" {
                out.insert(profile.clone(), status.clone());
            }
        }
        out
    }

    pub fn pool_start_worker_async(&self, opts: StartServerOptions) -> CoreResult<ServerStatus> {
        let profile_id = opts
            .profile_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| CoreError::InvalidInput("profileId is required".to_string()))?
            .to_owned();
        let mut lifecycle = lock_or_recover(&self.lifecycle);
        lock_or_recover(&self.rpcs).ensure_open()?;

        if *lock_or_recover(&self.active_profile_id) == profile_id {
            let (binary, requested_opts) = self.resolve_start_options(&opts, &profile_id, true);
            let primary_active = {
                let primary = lock_or_recover(&self.server);
                if matches!(primary.status.state.as_str(), "running" | "starting") {
                    if requested_opts.is_some() && primary.start_options == requested_opts {
                        let status = primary.status.clone();
                        let wakeup = lock_or_recover(&self.events).push_owned(
                            primary.owner(),
                            CoreEvent::PoolWorkerStatus {
                                profile_id,
                                status: status.clone(),
                            },
                        );
                        drop(primary);
                        EventQueue::notify_wakeup(&self.events, wakeup);
                        return Ok(status);
                    }
                    true
                } else {
                    false
                }
            };
            if primary_active {
                let (binary_path, resolved) = match (binary, requested_opts) {
                    (Ok(path), Some(resolved)) => (path, resolved),
                    (Err(err), _) => return Err(err),
                    (Ok(_), None) => {
                        return Err(CoreError::InvalidInput(
                            "failed to resolve server start options".to_string(),
                        ))
                    }
                };
                let profile_lock = Self::profile_lock(&mut lifecycle, &profile_id);
                let (status, _) = self.queue_start_resolved(
                    Arc::clone(&self.server),
                    profile_lock,
                    &profile_id,
                    opts,
                    Ok(binary_path),
                    Some(resolved),
                );
                let primary = lock_or_recover(&self.server);
                let wakeup = lock_or_recover(&self.events).push_owned(
                    primary.owner(),
                    CoreEvent::PoolWorkerStatus {
                        profile_id,
                        status: status.clone(),
                    },
                );
                drop(primary);
                EventQueue::notify_wakeup(&self.events, wakeup);
                return Ok(status);
            }
        }

        let worker = {
            let mut pool = lock_or_recover(&self.pool);
            if !pool.contains_key(&profile_id) && pool.len() >= MAX_POOL_WORKERS {
                pool.retain(|_, worker| {
                    let worker = lock_or_recover(worker);
                    if worker.has_process() {
                        return true;
                    }
                    lock_or_recover(&self.events).discard_owner_events(&worker.owner());
                    false
                });
                if pool.len() >= MAX_POOL_WORKERS {
                    return Err(CoreError::Transport(
                        "too many active pool workers".to_string(),
                    ));
                }
            }
            Arc::clone(pool.entry(profile_id.clone()).or_insert_with(|| {
                Arc::new(Mutex::new(ServerState {
                    pool_profile: Some(profile_id.clone()),
                    ..ServerState::default()
                }))
            }))
        };
        let (binary, requested_opts) = self.resolve_start_options(&opts, &profile_id, false);
        let worker_active = {
            let current = lock_or_recover(&worker);
            if matches!(current.status.state.as_str(), "running" | "starting") {
                if requested_opts.is_some() && current.start_options == requested_opts {
                    let status = current.status.clone();
                    let wakeup = lock_or_recover(&self.events)
                        .push_owned(current.owner(), current.status_event(status.clone()));
                    drop(current);
                    EventQueue::notify_wakeup(&self.events, wakeup);
                    return Ok(status);
                }
                true
            } else {
                false
            }
        };
        let (binary, requested_opts) = if worker_active {
            match (binary, requested_opts) {
                (Ok(path), Some(resolved)) => (Ok(path), Some(resolved)),
                (Err(err), _) => return Err(err),
                (Ok(_), None) => {
                    return Err(CoreError::InvalidInput(
                        "failed to resolve worker start options".to_string(),
                    ))
                }
            }
        } else {
            (binary, requested_opts)
        };
        let profile_lock = Self::profile_lock(&mut lifecycle, &profile_id);
        Ok(self
            .queue_start_resolved(worker, profile_lock, &profile_id, opts, binary, requested_opts)
            .0)
    }

    pub fn pool_stop_worker(&self, profile_id: &str) -> ServerStatus {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let pool = lock_or_recover(&self.pool);
        if let Some(worker) = pool.get(profile_id.trim()) {
            self.stop_state(worker).0
        } else {
            ServerStatus::default()
        }
    }

    pub fn pool_stop_all(&self) -> Vec<watch::Receiver<bool>> {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        self.stop_pool()
    }

    pub(super) fn stop_pool(&self) -> Vec<watch::Receiver<bool>> {
        lock_or_recover(&self.pool)
            .values()
            .flat_map(|worker| self.stop_state(worker).1)
            .collect()
    }

    pub fn pool_rpc_async(
        &self,
        request_id: String,
        profile_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let target = self.resolve_server_for_profile(&profile_id);
        self.queue_rpc(
            target.as_deref(),
            RpcDestination::Event(request_id),
            service,
            method,
            body_json,
        )
    }

    pub fn pool_start_stream(
        &self,
        stream_id: String,
        profile_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        crate::connect::check_rpc_body_size(body_json.len(), "stream")?;
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let target = self
            .resolve_server_for_profile(&profile_id)
            .ok_or(CoreError::NotRunning)?;
        self.start_stream_on(target, stream_id, service, method, body_json)
    }
}
