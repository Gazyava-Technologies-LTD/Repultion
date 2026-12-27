use std::sync::Arc;
use std::time::Duration;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde_json::{json, Value};
use tokio::sync::{mpsc, oneshot, watch, Mutex as AsyncMutex};

use crate::connect::ConnectClient;
use crate::diag_log::log_line;
use crate::error::{CoreError, CoreResult};

pub const LANGUAGE_SERVER_SERVICE: &str = "exa.language_server_pb.LanguageServerService";
const MIME_TYPE_PCM_16K: &str = "audio/pcm;rate=16000";
const CHUNK_FLUSH_BYTES: usize = 5760; // 180 ms at 16 kHz, 16-bit mono PCM
const CHUNK_FLUSH_INTERVAL: Duration = Duration::from_millis(200);
const MAX_PREBUFFER_BYTES: usize = 160_000; // 5 s pre-buffer while waiting for AudioStreamReady
const READY_TIMEOUT: Duration = Duration::from_secs(12);
const FINALIZE_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamEvent {
    Ready { session_id: String },
    Transcription { text: String, is_final: bool },
    Complete,
    GoAway { time_left_ms: u64 },
}

pub fn bcp47_language_codes(raw: &str) -> Vec<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
        return Vec::new();
    }
    if trimmed.contains('-') || trimmed.contains('_') {
        return vec![trimmed.replace('_', "-")];
    }
    let lower = trimmed.to_ascii_lowercase();
    let mapped = match lower.as_str() {
        "ru" => "ru-RU",
        "en" => "en-US",
        "uk" => "uk-UA",
        "de" => "de-DE",
        "fr" => "fr-FR",
        "es" => "es-ES",
        "it" => "it-IT",
        "pl" => "pl-PL",
        "pt" => "pt-BR",
        "ja" => "ja-JP",
        "zh" => "zh-CN",
        "ko" => "ko-KR",
        "tr" => "tr-TR",
        "be" => "be-BY",
        other => other,
    };
    vec![mapped.to_string()]
}

pub fn build_start_request(language: &str) -> Value {
    let codes = bcp47_language_codes(language);
    let mut body = json!({
        "mimeType": MIME_TYPE_PCM_16K,
        "continuous": true,
    });
    if !codes.is_empty() {
        if let Some(map) = body.as_object_mut() {
            map.insert("languageCodes".to_string(), json!(codes));
            map.insert("languageCodesExplicit".to_string(), json!(true));
        }
    }
    body
}

pub fn parse_stream_event(msg: &Value) -> Option<StreamEvent> {
    if let Some(ready) = msg.get("ready").and_then(Value::as_object) {
        let session_id = ready
            .get("sessionId")
            .or_else(|| ready.get("session_id"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())?
            .to_string();
        return Some(StreamEvent::Ready { session_id });
    }
    if let Some(tr) = msg.get("transcription").and_then(Value::as_object) {
        let text = tr
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let is_final = tr
            .get("isFinal")
            .or_else(|| tr.get("is_final"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        return Some(StreamEvent::Transcription { text, is_final });
    }
    if msg.get("complete").is_some() {
        return Some(StreamEvent::Complete);
    }
    if let Some(go_away) = msg.get("goAway").or_else(|| msg.get("go_away")) {
        let time_left_ms = go_away
            .get("timeLeftMs")
            .or_else(|| go_away.get("time_left_ms"))
            .and_then(Value::as_u64)
            .unwrap_or(0);
        return Some(StreamEvent::GoAway { time_left_ms });
    }
    None
}

pub fn pcm16_to_le_bytes(samples: &[i16]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(samples.len() * 2);
    for &sample in samples {
        bytes.extend_from_slice(&sample.to_le_bytes());
    }
    bytes
}

/// Runs an end-to-end streaming audio transcription session against `language_server`:
/// 1. Opens `StreamAudioTranscription` (server-streaming) and awaits `AudioStreamReady`.
/// 2. Pre-buffers incoming PCM16 chunks while connecting, then flushes them via
///    `SendAudioChunk` with monotonic `sequenceNumber`.
/// 3. Forwards every `TranscriptionUpdate { text, isFinal }` via `on_transcript`.
/// 4. When `chunk_rx` closes (microphone stopped), flushes remaining audio, sends
///    `EndAudioSession { sessionId, lastSequenceNumber }`, and waits for `complete`.
pub async fn run_antigravity_streaming<F>(
    client: ConnectClient,
    language: String,
    mut chunk_rx: mpsc::Receiver<Vec<u8>>,
    mut cancel_rx: watch::Receiver<bool>,
    on_transcript: F,
) -> CoreResult<bool>
where
    F: Fn(String, bool) + Send + Sync + 'static,
{
    let setup_body = build_start_request(&language);
    let (ready_tx, ready_rx) = oneshot::channel::<String>();
    let ready_tx = Arc::new(std::sync::Mutex::new(Some(ready_tx)));
    let active_session_id = Arc::new(AsyncMutex::new(None::<String>));
    let received_any_text = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (complete_tx, complete_rx) = oneshot::channel::<()>();
    let complete_tx = Arc::new(std::sync::Mutex::new(Some(complete_tx)));

    let on_transcript = Arc::new(on_transcript);
    let stream_client = client.clone();
    let stream_ready_tx = Arc::clone(&ready_tx);
    let stream_session_id = Arc::clone(&active_session_id);
    let stream_received = Arc::clone(&received_any_text);
    let stream_complete_tx = Arc::clone(&complete_tx);
    let stream_cb = Arc::clone(&on_transcript);
    let mut stream_cancel_rx = cancel_rx.clone();

    log_line(
        "INFO",
        "VOICE_STREAM",
        &format!("opening StreamAudioTranscription language={language}"),
    );

    let stream_task = tokio::spawn(async move {
        let fut = stream_client.call_server_stream(
            LANGUAGE_SERVER_SERVICE,
            "StreamAudioTranscription",
            &setup_body,
            move |msg| match parse_stream_event(&msg) {
                Some(StreamEvent::Ready { session_id }) => {
                    log_line(
                        "INFO",
                        "VOICE_STREAM",
                        &format!("ready sessionId={session_id}"),
                    );
                    if let Ok(mut guard) = stream_session_id.try_lock() {
                        *guard = Some(session_id.clone());
                    }
                    if let Ok(mut tx_opt) = stream_ready_tx.lock() {
                        if let Some(tx) = tx_opt.take() {
                            let _ = tx.send(session_id);
                        }
                    }
                }
                Some(StreamEvent::Transcription { text, is_final }) => {
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        stream_received.store(true, std::sync::atomic::Ordering::Release);
                    }
                    stream_cb(text, is_final);
                }
                Some(StreamEvent::Complete) => {
                    log_line("INFO", "VOICE_STREAM", "received AudioStreamComplete");
                    if let Ok(mut tx_opt) = stream_complete_tx.lock() {
                        if let Some(tx) = tx_opt.take() {
                            let _ = tx.send(());
                        }
                    }
                }
                Some(StreamEvent::GoAway { time_left_ms }) => {
                    log_line(
                        "WARN",
                        "VOICE_STREAM",
                        &format!("received AudioStreamGoAway timeLeftMs={time_left_ms}"),
                    );
                }
                None => {}
            },
        );
        tokio::select! {
            res = fut => res,
            _ = stream_cancel_rx.changed() => Err(CoreError::InvalidInput("Transcription cancelled".to_string())),
        }
    });

    // Collect pre-buffer audio while waiting for AudioStreamReady.
    let mut pending_pcm: Vec<u8> = Vec::with_capacity(CHUNK_FLUSH_BYTES * 2);
    let mut mic_closed = false;

    let session_id = {
        let mut ready_fut = std::pin::pin!(ready_rx);
        let sleep = tokio::time::sleep(READY_TIMEOUT);
        tokio::pin!(sleep);
        loop {
            tokio::select! {
                res = &mut ready_fut => {
                    match res {
                        Ok(id) => break id,
                        Err(_) => {
                            let stream_err = match stream_task.await {
                                Ok(Err(e)) => e,
                                _ => CoreError::Transport("Audio transcription stream closed before ready".to_string()),
                            };
                            return Err(stream_err);
                        }
                    }
                }
                maybe_chunk = chunk_rx.recv(), if !mic_closed => {
                    match maybe_chunk {
                        Some(bytes) => {
                            append_bounded_prebuffer(&mut pending_pcm, &bytes);
                        }
                        None => {
                            mic_closed = true;
                        }
                    }
                }
                _ = &mut sleep => {
                    stream_task.abort();
                    return Err(CoreError::Transport(
                        "Timed out waiting for Antigravity speech stream to become ready.".to_string(),
                    ));
                }
                _ = cancel_rx.changed() => {
                    if *cancel_rx.borrow() {
                        stream_task.abort();
                        return Err(CoreError::InvalidInput("Transcription cancelled".to_string()));
                    }
                }
            }
        }
    };

    {
        let mut guard = active_session_id.lock().await;
        *guard = Some(session_id.clone());
    }

    let mut sequence_number: u32 = 0;
    let mut sent_any_chunk = false;
    let mut last_sent_seq: Option<u32> = None;

    // Flush pre-buffered chunks immediately after ready.
    while pending_pcm.len() >= CHUNK_FLUSH_BYTES {
        let chunk: Vec<u8> = pending_pcm.drain(..CHUNK_FLUSH_BYTES).collect();
        if let Err(err) = send_chunk(&client, &session_id, &chunk, sequence_number).await {
            end_session_best_effort(&client, &session_id, last_sent_seq).await;
            stream_task.abort();
            return Err(err);
        }
        last_sent_seq = Some(sequence_number);
        sequence_number = sequence_number.saturating_add(1);
        sent_any_chunk = true;
    }

    // Stream live microphone chunks until mic closes or cancellation occurs.
    let mut flush_tick = tokio::time::interval(CHUNK_FLUSH_INTERVAL);
    flush_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    while !mic_closed {
        tokio::select! {
            maybe_chunk = chunk_rx.recv() => {
                match maybe_chunk {
                    Some(bytes) => {
                        pending_pcm.extend_from_slice(&bytes);
                        while pending_pcm.len() >= CHUNK_FLUSH_BYTES {
                            let chunk: Vec<u8> = pending_pcm.drain(..CHUNK_FLUSH_BYTES).collect();
                            if let Err(err) = send_chunk(&client, &session_id, &chunk, sequence_number).await {
                                end_session_best_effort(&client, &session_id, last_sent_seq).await;
                                stream_task.abort();
                                return Err(err);
                            }
                            last_sent_seq = Some(sequence_number);
                            sequence_number = sequence_number.saturating_add(1);
                            sent_any_chunk = true;
                        }
                    }
                    None => {
                        mic_closed = true;
                    }
                }
            }
            _ = flush_tick.tick(), if !pending_pcm.is_empty() => {
                let chunk = std::mem::take(&mut pending_pcm);
                if let Err(err) = send_chunk(&client, &session_id, &chunk, sequence_number).await {
                    end_session_best_effort(&client, &session_id, last_sent_seq).await;
                    stream_task.abort();
                    return Err(err);
                }
                last_sent_seq = Some(sequence_number);
                sequence_number = sequence_number.saturating_add(1);
                sent_any_chunk = true;
            }
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() {
                    stream_task.abort();
                    let end_client = client.clone();
                    let end_id = session_id.clone();
                    tokio::spawn(async move {
                        end_session_best_effort(&end_client, &end_id, last_sent_seq).await;
                    });
                    return Err(CoreError::InvalidInput("Transcription cancelled".to_string()));
                }
            }
        }
    }

    // Flush any remaining tail bytes after microphone stopped.
    if !pending_pcm.is_empty() {
        let chunk = std::mem::take(&mut pending_pcm);
        if let Err(err) = send_chunk(&client, &session_id, &chunk, sequence_number).await {
            end_session_best_effort(&client, &session_id, last_sent_seq).await;
            stream_task.abort();
            return Err(err);
        }
        last_sent_seq = Some(sequence_number);
        sent_any_chunk = true;
    }

    if !sent_any_chunk {
        end_session_best_effort(&client, &session_id, None).await;
        stream_task.abort();
        return Err(CoreError::InvalidInput("Recording too short".to_string()));
    }

    log_line(
        "INFO",
        "VOICE_STREAM",
        &format!(
            "sending EndAudioSession sessionId={session_id} lastSequenceNumber={last_sent_seq:?}"
        ),
    );
    end_session_best_effort(&client, &session_id, last_sent_seq).await;

    // Wait briefly for the server stream to deliver final transcription + AudioStreamComplete.
    let mut stream_handle = stream_task;
    tokio::select! {
        res = &mut stream_handle => {
            if let Ok(Err(err)) = res {
                if !received_any_text.load(std::sync::atomic::Ordering::Acquire) {
                    return Err(err);
                }
            }
        }
        _ = complete_rx => {
            // Give the HTTP/2 stream a tiny grace window to close cleanly.
            let _ = tokio::time::timeout(Duration::from_millis(500), &mut stream_handle).await;
            stream_handle.abort();
        }
        _ = tokio::time::sleep(FINALIZE_TIMEOUT) => {
            log_line("WARN", "VOICE_STREAM", "timed out waiting for AudioStreamComplete");
            stream_handle.abort();
        }
        _ = cancel_rx.changed() => {
            if *cancel_rx.borrow() {
                stream_handle.abort();
                return Err(CoreError::InvalidInput("Transcription cancelled".to_string()));
            }
        }
    }

    Ok(received_any_text.load(std::sync::atomic::Ordering::Acquire))
}

fn append_bounded_prebuffer(buf: &mut Vec<u8>, bytes: &[u8]) {
    if bytes.is_empty() {
        return;
    }
    if bytes.len() >= MAX_PREBUFFER_BYTES {
        buf.clear();
        let start = (bytes.len() - MAX_PREBUFFER_BYTES) & !1;
        buf.extend_from_slice(&bytes[start..]);
        return;
    }
    let total = buf.len() + bytes.len();
    if total > MAX_PREBUFFER_BYTES {
        let drop_bytes = (total - MAX_PREBUFFER_BYTES + 1) & !1;
        buf.drain(..drop_bytes.min(buf.len()));
    }
    buf.extend_from_slice(bytes);
}

async fn send_chunk(
    client: &ConnectClient,
    session_id: &str,
    pcm_bytes: &[u8],
    sequence_number: u32,
) -> CoreResult<()> {
    let body = json!({
        "sessionId": session_id,
        "data": BASE64.encode(pcm_bytes),
        "sequenceNumber": sequence_number,
    });
    client
        .call_unary(LANGUAGE_SERVER_SERVICE, "SendAudioChunk", &body)
        .await?;
    Ok(())
}

async fn end_session_best_effort(
    client: &ConnectClient,
    session_id: &str,
    last_sequence_number: Option<u32>,
) {
    let body = match last_sequence_number {
        Some(seq) => json!({
            "sessionId": session_id,
            "lastSequenceNumber": seq,
        }),
        None => json!({
            "sessionId": session_id,
        }),
    };
    if let Err(err) = client
        .call_unary(LANGUAGE_SERVER_SERVICE, "EndAudioSession", &body)
        .await
    {
        log_line(
            "WARN",
            "VOICE_STREAM",
            &format!("EndAudioSession failed sessionId={session_id}: {err}"),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bcp47_maps_short_codes_and_skips_auto() {
        assert!(bcp47_language_codes("auto").is_empty());
        assert!(bcp47_language_codes("").is_empty());
        assert_eq!(bcp47_language_codes("ru"), vec!["ru-RU"]);
        assert_eq!(bcp47_language_codes("en"), vec!["en-US"]);
        assert_eq!(bcp47_language_codes("en_GB"), vec!["en-GB"]);
    }

    #[test]
    fn parses_all_stream_transcription_events() {
        assert_eq!(
            parse_stream_event(&json!({"ready": {"sessionId": "sess-1"}})),
            Some(StreamEvent::Ready {
                session_id: "sess-1".to_string()
            })
        );
        assert_eq!(
            parse_stream_event(&json!({
                "transcription": {"text": "привет мир", "isFinal": false}
            })),
            Some(StreamEvent::Transcription {
                text: "привет мир".to_string(),
                is_final: false
            })
        );
        assert_eq!(
            parse_stream_event(&json!({
                "transcription": {"text": "Привет, мир!", "isFinal": true}
            })),
            Some(StreamEvent::Transcription {
                text: "Привет, мир!".to_string(),
                is_final: true
            })
        );
        assert_eq!(
            parse_stream_event(&json!({"complete": {}})),
            Some(StreamEvent::Complete)
        );
        assert_eq!(
            parse_stream_event(&json!({"goAway": {"timeLeftMs": 5000}})),
            Some(StreamEvent::GoAway { time_left_ms: 5000 })
        );
    }

    #[test]
    fn prebuffer_preserves_even_pcm_alignment() {
        let mut buf = vec![0u8; MAX_PREBUFFER_BYTES - 4];
        append_bounded_prebuffer(&mut buf, &[1, 2, 3, 4, 5, 6, 7, 8]);
        assert!(buf.len() <= MAX_PREBUFFER_BYTES);
        assert_eq!(buf.len() % 2, 0);
        assert_eq!(&buf[buf.len() - 4..], &[5, 6, 7, 8]);
    }
}
