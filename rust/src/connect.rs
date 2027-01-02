use std::future::{ready, Future};
use std::time::Duration;

use bytes::{BufMut, Bytes, BytesMut};
use futures_util::{Stream, StreamExt};
use reqwest::header::{HeaderMap, HeaderValue, CONTENT_TYPE};
use serde_json::value::RawValue;
use serde_json::Value;

use crate::error::{CoreError, CoreResult};

pub const CSRF_HEADER: &str = "x-codeium-csrf-token";
pub const CONNECT_PROTOCOL_HEADER: &str = "connect-protocol-version";
pub const CONNECT_FLAG_COMPRESSED: u8 = 0x01;
pub const CONNECT_FLAG_END_STREAM: u8 = 0x02;
pub(crate) const MAX_CONNECT_FRAME_BYTES: usize = 64 * 1024 * 1024;
pub(crate) const MAX_RPC_REQUEST_BYTES: usize = 64 * 1024 * 1024;
pub(crate) const MAX_RPC_RESPONSE_BYTES: usize = 64 * 1024 * 1024;
const MAX_ERROR_BODY_BYTES: usize = 1024 * 1024;

pub(crate) fn check_rpc_body_size(len: usize, operation: &str) -> CoreResult<()> {
    if len > MAX_RPC_REQUEST_BYTES {
        return Err(CoreError::InvalidInput(format!(
            "{operation}: RPC request body too large"
        )));
    }
    Ok(())
}

/// Encodes a single Connect streaming envelope: `[flags:1][length:4 BE][payload]`.
pub fn encode_connect_frame(flags: u8, payload: &[u8]) -> CoreResult<Bytes> {
    let len = u32::try_from(payload.len()).map_err(|_| {
        CoreError::InvalidInput("connect frame payload exceeds u32::MAX bytes".to_string())
    })?;
    let mut buf = BytesMut::with_capacity(5 + payload.len());
    buf.put_u8(flags);
    buf.put_u32(len);
    buf.extend_from_slice(payload);
    Ok(buf.freeze())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectFrame {
    pub flags: u8,
    pub payload: Bytes,
}

impl ConnectFrame {
    pub fn is_end_stream(&self) -> bool {
        (self.flags & CONNECT_FLAG_END_STREAM) != 0
    }

    pub fn is_compressed(&self) -> bool {
        (self.flags & CONNECT_FLAG_COMPRESSED) != 0
    }
}

/// Incremental decoder for Connect streaming envelopes across arbitrary TCP/HTTP2 chunks.
#[derive(Debug, Default)]
pub struct ConnectFrameDecoder {
    buf: BytesMut,
}

impl ConnectFrameDecoder {
    pub fn new() -> Self {
        Self {
            buf: BytesMut::new(),
        }
    }

    pub fn push(&mut self, chunk: &[u8]) {
        self.buf.extend_from_slice(chunk);
    }

    pub fn next_frame(&mut self) -> CoreResult<Option<ConnectFrame>> {
        if self.buf.len() < 5 {
            return Ok(None);
        }
        let flags = self.buf[0];
        let len = u32::from_be_bytes([self.buf[1], self.buf[2], self.buf[3], self.buf[4]]) as usize;
        // Guard against corrupt huge frame lengths (64 MiB max per frame).
        if len > MAX_CONNECT_FRAME_BYTES {
            return Err(CoreError::Transport(format!(
                "connect frame too large: {len} bytes"
            )));
        }
        if self.buf.len() < 5 + len {
            return Ok(None);
        }
        let _header = self.buf.split_to(5);
        let payload = self.buf.split_to(len).freeze();
        Ok(Some(ConnectFrame { flags, payload }))
    }

    fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }
}

/// Localhost HTTPS ConnectRPC v1 client bound to an active `language_server` port and CSRF token.
#[derive(Clone)]
pub struct ConnectClient {
    http: reqwest::Client,
    stream_http: reqwest::Client,
    base_url: String,
    csrf_token: String,
}

struct StreamTimeouts {
    headers: Duration,
    error_body: Duration,
    partial_frame: Duration,
    idle: Option<Duration>,
}

impl Default for StreamTimeouts {
    fn default() -> Self {
        Self {
            headers: Duration::from_secs(30),
            error_body: Duration::from_secs(15),
            partial_frame: Duration::from_secs(30),
            // Opt-in only: terminals, ConnectRemote MFA/password prompts, and Cluster WAITING turns
            // legitimately stay silent without heartbeats, and live LS heartbeat guarantees are unknown.
            idle: None,
        }
    }
}

fn build_http_client() -> CoreResult<reqwest::Client> {
    // Mirrors official `setupLocalCertTrust` / `mendelFlagSync`: strictly loopback 127.0.0.1
    // with the server's bundled self-signed cert, authenticated via x-codeium-csrf-token.
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .danger_accept_invalid_certs(true)
        .connect_timeout(Duration::from_secs(5))
        .tcp_keepalive(Some(Duration::from_secs(30)))
        .http2_keep_alive_interval(Some(Duration::from_secs(15)))
        .http2_keep_alive_timeout(Duration::from_secs(10))
        .no_proxy()
        .build()
        .map_err(|e| CoreError::Transport(e.to_string()))
}

fn reject_redirect(status: reqwest::StatusCode, method: &str) -> CoreResult<()> {
    if status.is_redirection() {
        return Err(CoreError::Transport(format!(
            "{method}: HTTP redirect ({status}) refused for loopback RPC"
        )));
    }
    Ok(())
}

fn content_type_media(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get(CONTENT_TYPE)?.to_str().ok()?;
    let media = raw.split(';').next()?.trim().to_ascii_lowercase();
    if media.is_empty() {
        None
    } else {
        Some(media)
    }
}

fn check_unary_content_type(headers: &HeaderMap, method: &str) -> CoreResult<()> {
    if let Some(media) = content_type_media(headers) {
        if media == "text/html" || media == "application/xhtml+xml" {
            return Err(CoreError::Rpc {
                code: "unimplemented".to_string(),
                message: format!(
                    "{method} is not supported by this language_server (unexpected content-type: {media})"
                ),
            });
        }
    }
    Ok(())
}

fn check_stream_content_type(headers: &HeaderMap, method: &str) -> CoreResult<()> {
    if let Some(media) = content_type_media(headers) {
        if !media.starts_with("application/connect") {
            return Err(CoreError::Rpc {
                code: "unimplemented".to_string(),
                message: format!(
                    "{method} stream is not supported by this language_server (unexpected content-type: {media})"
                ),
            });
        }
    }
    Ok(())
}

fn parse_connect_http_error(status: reqwest::StatusCode, bytes: &[u8]) -> CoreError {
    let text = String::from_utf8_lossy(bytes);
    if let Ok(err_val) = serde_json::from_str::<Value>(&text) {
        let code = err_val
            .get("code")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown")
            .to_string();
        let message = err_val
            .get("message")
            .and_then(|v| v.as_str())
            .unwrap_or(&text)
            .to_string();
        return CoreError::Rpc { code, message };
    }
    CoreError::Rpc {
        code: status.as_u16().to_string(),
        message: text.into_owned(),
    }
}

fn format_timeout(duration: Duration) -> String {
    if duration >= Duration::from_secs(1) && duration.subsec_millis() == 0 {
        format!("{}s", duration.as_secs())
    } else {
        format!("{}ms", duration.as_millis())
    }
}

impl ConnectClient {
    pub fn new(port: u16, csrf_token: String) -> CoreResult<Self> {
        Self::new_with_scheme(port, true, csrf_token)
    }

    pub fn new_with_scheme(port: u16, use_https: bool, csrf_token: String) -> CoreResult<Self> {
        let scheme = if use_https { "https" } else { "http" };
        Self::with_base_url(format!("{scheme}://127.0.0.1:{port}"), csrf_token)
    }

    fn with_base_url(base_url: String, csrf_token: String) -> CoreResult<Self> {
        let http = build_http_client()?;
        let stream_http = build_http_client()?;

        Ok(Self {
            http,
            stream_http,
            base_url,
            csrf_token,
        })
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    pub(crate) fn csrf_token(&self) -> &str {
        &self.csrf_token
    }

    fn build_headers(&self, content_type: &'static str) -> CoreResult<HeaderMap> {
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_TYPE, HeaderValue::from_static(content_type));
        headers.insert(CONNECT_PROTOCOL_HEADER, HeaderValue::from_static("1"));
        let csrf_val = HeaderValue::from_str(&self.csrf_token)
            .map_err(|e| CoreError::InvalidInput(format!("invalid csrf header: {e}")))?;
        headers.insert(CSRF_HEADER, csrf_val);
        Ok(headers)
    }

    /// Executes a Connect Protocol v1 unary JSON RPC.
    pub async fn call_unary(&self, service: &str, method: &str, body: &Value) -> CoreResult<Value> {
        let raw = self
            .call_unary_json(service, method, serde_json::to_vec(body)?, |_| Ok(()))
            .await?;
        serde_json::from_str(raw.get())
            .map_err(|e| CoreError::Transport(format!("{method} invalid json: {e}")))
    }

    pub(crate) async fn call_unary_json(
        &self,
        service: &str,
        method: &str,
        payload: Vec<u8>,
        reserve_response: impl FnMut(usize) -> CoreResult<()>,
    ) -> CoreResult<Box<RawValue>> {
        let url = format!("{}/{service}/{method}", self.base_url);
        let headers = self.build_headers("application/json")?;
        check_rpc_body_size(payload.len(), method)?;
        let timeout = if method == "Login" || method.contains("SignIn") {
            Duration::from_secs(600)
        } else {
            Duration::from_secs(60)
        };

        let resp = self
            .http
            .post(&url)
            .timeout(timeout)
            .headers(headers)
            .body(payload)
            .send()
            .await
            .map_err(|e| {
                if e.is_timeout() {
                    CoreError::Transport(format!(
                        "{method}: timed out after {}s",
                        timeout.as_secs()
                    ))
                } else {
                    CoreError::Transport(format!("{method}: {e}"))
                }
            })?;

        let status = resp.status();
        reject_redirect(status, method)?;
        if status.is_success() {
            check_unary_content_type(resp.headers(), method)?;
        }
        let max_bytes = if status.is_success() {
            MAX_RPC_RESPONSE_BYTES
        } else {
            MAX_ERROR_BODY_BYTES
        };
        let bytes = read_rpc_body(resp, method, max_bytes, reserve_response).await?;

        if !status.is_success() {
            return Err(parse_connect_http_error(status, &bytes));
        }

        let text = String::from_utf8(bytes)
            .map_err(|e| CoreError::Transport(format!("{method} invalid utf-8: {e}")))?;
        if text.trim().is_empty() {
            return Ok(RawValue::from_string("{}".to_owned()).expect("static valid json"));
        }
        RawValue::from_string(text)
            .map_err(|e| CoreError::Transport(format!("{method} invalid json: {e}")))
    }

    /// Executes a Connect Protocol v1 server-streaming JSON RPC (`application/connect+json`).
    pub async fn call_server_stream<F>(
        &self,
        service: &str,
        method: &str,
        body: &Value,
        mut on_message: F,
    ) -> CoreResult<()>
    where
        F: FnMut(Value),
    {
        self.call_server_stream_with_backpressure(service, method, body, |message, _| {
            let result = serde_json::from_str(message.get())
                .map(&mut on_message)
                .map_err(|e| CoreError::Transport(format!("{method} frame json: {e}")));
            ready(result)
        })
        .await
    }

    /// Awaits `on_message` before reading the next decoded JSON message.
    pub(crate) async fn call_server_stream_with_backpressure<F, Fut>(
        &self,
        service: &str,
        method: &str,
        body: &Value,
        on_message: F,
    ) -> CoreResult<()>
    where
        F: FnMut(Box<RawValue>, usize) -> Fut,
        Fut: Future<Output = CoreResult<()>>,
    {
        self.call_server_stream_with_timeouts(
            service,
            method,
            body,
            StreamTimeouts::default(),
            on_message,
        )
        .await
    }

    async fn call_server_stream_with_timeouts<F, Fut>(
        &self,
        service: &str,
        method: &str,
        body: &Value,
        timeouts: StreamTimeouts,
        on_message: F,
    ) -> CoreResult<()>
    where
        F: FnMut(Box<RawValue>, usize) -> Fut,
        Fut: Future<Output = CoreResult<()>>,
    {
        let url = format!("{}/{service}/{method}", self.base_url);
        let headers = self.build_headers("application/connect+json")?;
        let json_bytes = serde_json::to_vec(body)?;
        check_rpc_body_size(json_bytes.len(), method)?;
        let framed = encode_connect_frame(0x00, &json_bytes)?;

        let resp = tokio::time::timeout(
            timeouts.headers,
            self.stream_http
                .post(&url)
                .headers(headers)
                .body(framed)
                .send(),
        )
        .await
        .map_err(|_| {
            CoreError::Transport(format!(
                "{method} stream: timed out waiting for response headers after {}",
                format_timeout(timeouts.headers)
            ))
        })?
        .map_err(|e| CoreError::Transport(format!("{method} stream: {e}")))?;

        let status = resp.status();
        reject_redirect(status, method)?;
        if !status.is_success() {
            let bytes = tokio::time::timeout(
                timeouts.error_body,
                read_rpc_body(resp, method, MAX_ERROR_BODY_BYTES, |_| Ok(())),
            )
            .await
            .map_err(|_| {
                CoreError::Transport(format!(
                    "{method} stream: timed out reading HTTP {status} error body after {}",
                    format_timeout(timeouts.error_body)
                ))
            })??;
            return Err(parse_connect_http_error(status, &bytes));
        }
        check_stream_content_type(resp.headers(), method)?;

        read_connect_stream(
            resp.bytes_stream(),
            method,
            timeouts.partial_frame,
            timeouts.idle,
            on_message,
        )
        .await
    }
}

async fn read_rpc_body(
    mut response: reqwest::Response,
    method: &str,
    max_bytes: usize,
    mut reserve: impl FnMut(usize) -> CoreResult<()>,
) -> CoreResult<Vec<u8>> {
    let too_large = || CoreError::Transport(format!("{method}: response body too large"));
    if response
        .content_length()
        .is_some_and(|len| len > max_bytes as u64)
    {
        return Err(too_large());
    }
    const MAX_PREALLOC_BYTES: usize = 4 * 1024 * 1024;
    let initial_cap = response
        .content_length()
        .map_or(0, |len| (len as usize).min(max_bytes).min(MAX_PREALLOC_BYTES));
    let mut body = Vec::with_capacity(initial_cap);
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|error| CoreError::Transport(format!("{method} body: {error}")))?
    {
        if chunk.len() > max_bytes - body.len() {
            return Err(too_large());
        }
        reserve(chunk.len())?;
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

async fn read_connect_stream<E, F, Fut>(
    chunks: impl Stream<Item = Result<Bytes, E>>,
    method: &str,
    partial_timeout: Duration,
    idle_timeout: Option<Duration>,
    mut on_message: F,
) -> CoreResult<()>
where
    E: std::fmt::Display,
    F: FnMut(Box<RawValue>, usize) -> Fut,
    Fut: Future<Output = CoreResult<()>>,
{
    let mut decoder = ConnectFrameDecoder::new();
    let mut partial_deadline: Option<tokio::time::Instant> = None;
    let mut idle_deadline = idle_timeout.map(|d| tokio::time::Instant::now() + d);
    futures_util::pin_mut!(chunks);
    loop {
        let next_deadline = match (partial_deadline, idle_deadline) {
            (Some(pd), Some(id)) if pd <= id => Some((pd, true)),
            (Some(pd), None) => Some((pd, true)),
            (_, Some(id)) => Some((id, false)),
            (None, None) => None,
        };
        let chunk = match next_deadline {
            None => chunks.next().await,
            Some((deadline, is_partial)) => tokio::time::timeout_at(deadline, chunks.next())
                .await
                .map_err(|_| {
                    if is_partial {
                        CoreError::Transport(format!(
                            "{method} stream: timed out reading incomplete Connect frame after {}",
                            format_timeout(partial_timeout)
                        ))
                    } else {
                        CoreError::Transport(format!(
                            "{method} stream: timed out waiting for Connect frame (idle after {})",
                            format_timeout(idle_timeout.unwrap_or_default())
                        ))
                    }
                })?,
        };
        let Some(chunk) = chunk else { break };
        let chunk =
            chunk.map_err(|e| CoreError::Transport(format!("{method} stream read: {e}")))?;
        decoder.push(&chunk);
        while let Some(frame) = decoder.next_frame()? {
            partial_deadline = None;
            if frame.is_compressed() {
                return Err(CoreError::Transport(format!(
                    "{method}: unexpected compressed Connect frame"
                )));
            }
            if frame.is_end_stream() {
                if !decoder.is_empty() {
                    return Err(CoreError::Transport(format!(
                        "{method}: unexpected bytes after Connect end frame"
                    )));
                }
                let end: serde_json::Map<String, Value> = serde_json::from_slice(&frame.payload)
                    .map_err(|e| CoreError::Transport(format!("{method} end frame JSON: {e}")))?;
                if let Some(error) = end.get("error").filter(|error| !error.is_null()) {
                    let code = error
                        .get("code")
                        .and_then(Value::as_str)
                        .unwrap_or("unknown");
                    let message = error
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("stream error");
                    return Err(CoreError::Rpc {
                        code: code.to_owned(),
                        message: message.to_owned(),
                    });
                }
                return Ok(());
            }
            if !frame.payload.is_empty() {
                let size = frame.payload.len();
                let message: Box<RawValue> = serde_json::from_slice(&frame.payload)
                    .map_err(|e| CoreError::Transport(format!("{method} frame json: {e}")))?;
                drop(frame);
                on_message(message, size).await?;
            }
            if let Some(d) = idle_timeout {
                idle_deadline = Some(tokio::time::Instant::now() + d);
            }
        }
        if !decoder.is_empty() && partial_deadline.is_none() {
            partial_deadline = Some(tokio::time::Instant::now() + partial_timeout);
        }
    }
    let reason = if decoder.is_empty() {
        "HTTP stream closed without a Connect end frame"
    } else {
        "HTTP stream closed with an incomplete Connect frame"
    };
    Err(CoreError::Transport(format!("{method}: {reason}")))
}

#[cfg(test)]
mod tests {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    use super::*;

    #[test]
    fn encodes_and_decodes_fragmented_connect_frames() {
        let f1 = encode_connect_frame(0x00, br#"{"hello":"world"}"#).unwrap();
        let f2 = encode_connect_frame(CONNECT_FLAG_END_STREAM, br#"{}"#).unwrap();
        let mut combined = BytesMut::new();
        combined.extend_from_slice(&f1);
        combined.extend_from_slice(&f2);

        let mut dec = ConnectFrameDecoder::new();
        let mut frames = Vec::new();
        for piece in combined.chunks(3) {
            dec.push(piece);
            while let Some(f) = dec.next_frame().unwrap() {
                frames.push(f);
            }
        }
        assert_eq!(frames.len(), 2);
        assert!(!frames[0].is_end_stream());
        assert_eq!(frames[0].payload.as_ref(), br#"{"hello":"world"}"#);
        assert!(frames[1].is_end_stream());
        assert_eq!(frames[1].payload.as_ref(), br#"{}"#);
    }

    #[test]
    fn rejects_oversized_frame_length() {
        let mut dec = ConnectFrameDecoder::new();
        dec.push(&[0x00, 0xFF, 0xFF, 0xFF, 0xFF]);
        assert!(dec.next_frame().is_err());
    }

    async fn read_test_frames(bytes: Vec<Bytes>) -> CoreResult<Vec<Value>> {
        let mut messages = Vec::new();
        read_connect_stream(
            futures_util::stream::iter(bytes.into_iter().map(Ok::<_, std::io::Error>)),
            "Subscribe",
            StreamTimeouts::default().partial_frame,
            StreamTimeouts::default().idle,
            |message, _| {
                messages.push(serde_json::from_str(message.get()).unwrap());
                ready(Ok(()))
            },
        )
        .await?;
        Ok(messages)
    }

    #[tokio::test]
    async fn eof_without_end_frame_reports_partial_frame_or_missing_end() {
        let frame = encode_connect_frame(0, br#"{"update":1}"#).unwrap();
        for len in [2, frame.len() - 1] {
            let error = read_test_frames(vec![frame.slice(..len)])
                .await
                .unwrap_err();
            assert!(error.to_string().contains("incomplete Connect frame"));
        }
        let error = read_test_frames(vec![frame]).await.unwrap_err();
        assert!(error.to_string().contains("without a Connect end frame"));
    }

    #[tokio::test]
    async fn end_frame_reports_protocol_errors_and_preserves_rpc_error() {
        let frame = encode_connect_frame(0, br#"{"update":1}"#).unwrap();
        let end = encode_connect_frame(CONNECT_FLAG_END_STREAM, b"{}").unwrap();
        let messages = read_test_frames(vec![frame, end.slice(..3), end.slice(3..)])
            .await
            .unwrap();
        assert_eq!(messages, vec![serde_json::json!({"update": 1})]);

        let malformed = encode_connect_frame(CONNECT_FLAG_END_STREAM, b"{").unwrap();
        let error = read_test_frames(vec![malformed]).await.unwrap_err();
        assert!(error.to_string().contains("end frame JSON"));

        let failed = encode_connect_frame(
            CONNECT_FLAG_END_STREAM,
            br#"{"error":{"code":"unavailable","message":"retry"}}"#,
        )
        .unwrap();
        let error = read_test_frames(vec![failed]).await.unwrap_err();
        assert!(
            matches!(error, CoreError::Rpc { code, message } if code == "unavailable" && message == "retry")
        );
    }

    #[tokio::test]
    async fn stream_rejects_oversized_body_before_network_dispatch() {
        let client = ConnectClient::new(1, "tok".to_string()).unwrap();
        let huge = serde_json::json!({ "blob": "a".repeat(MAX_RPC_REQUEST_BYTES + 1) });
        let error = client
            .call_server_stream("svc", "StreamUpdates", &huge, |_| {})
            .await
            .unwrap_err();
        assert!(
            matches!(error, CoreError::InvalidInput(msg) if msg.contains("RPC request body too large"))
        );
    }

    #[tokio::test]
    async fn stream_times_out_waiting_for_headers_but_not_streaming_body() {
        // Part A: Server accepts connection and stalls before sending HTTP headers.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            let _ = socket.read(&mut buf).await;
            tokio::time::sleep(Duration::from_secs(2)).await;
        });

        let client =
            ConnectClient::with_base_url(format!("http://127.0.0.1:{port}"), "tok".to_string())
                .unwrap();
        let start = std::time::Instant::now();
        let error = client
            .call_server_stream_with_timeouts(
                "svc",
                "StreamUpdates",
                &serde_json::json!({}),
                StreamTimeouts {
                    headers: Duration::from_millis(50),
                    ..StreamTimeouts::default()
                },
                |_, _| ready(Ok(())),
            )
            .await
            .unwrap_err();
        assert!(start.elapsed() < Duration::from_millis(500));
        assert!(
            matches!(error, CoreError::Transport(msg) if msg.contains("timed out waiting for response headers")),
        );
        server_task.abort();

        // Part B: Headers arrive immediately; streaming body arrives after header_timeout.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            let _ = socket.read(&mut buf).await;
            socket
                .write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Type: application/connect+json\r\nTransfer-Encoding: chunked\r\n\r\n",
                )
                .await
                .unwrap();
            socket.flush().await.unwrap();

            tokio::time::sleep(Duration::from_millis(80)).await;
            let frame = encode_connect_frame(0x00, br#"{"hello":"stream"}"#).unwrap();
            let end = encode_connect_frame(CONNECT_FLAG_END_STREAM, b"{}").unwrap();
            for part in [frame, end] {
                socket
                    .write_all(format!("{:x}\r\n", part.len()).as_bytes())
                    .await
                    .unwrap();
                socket.write_all(&part).await.unwrap();
                socket.write_all(b"\r\n").await.unwrap();
            }
            socket.write_all(b"0\r\n\r\n").await.unwrap();
            socket.flush().await.unwrap();
        });

        let client =
            ConnectClient::with_base_url(format!("http://127.0.0.1:{port}"), "tok".to_string())
                .unwrap();
        let mut received = Vec::new();
        client
            .call_server_stream_with_timeouts(
                "svc",
                "StreamUpdates",
                &serde_json::json!({}),
                StreamTimeouts {
                    headers: Duration::from_millis(50),
                    ..StreamTimeouts::default()
                },
                |msg, _| {
                    received.push(serde_json::from_str::<Value>(msg.get()).unwrap());
                    ready(Ok(()))
                },
            )
            .await
            .unwrap();
        assert_eq!(received, vec![serde_json::json!({"hello": "stream"})]);
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn stream_parses_connect_json_error_on_non_success_status() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            for response in [
                concat!(
                    "HTTP/1.1 503 Service Unavailable\r\n",
                    "Content-Type: application/json\r\n",
                    "Content-Length: 47\r\n",
                    "Connection: close\r\n\r\n",
                    r#"{"code":"unavailable","message":"backend busy"}"#,
                ),
                concat!(
                    "HTTP/1.1 502 Bad Gateway\r\n",
                    "Content-Type: text/plain\r\n",
                    "Content-Length: 11\r\n",
                    "Connection: close\r\n\r\n",
                    "bad gateway",
                ),
            ] {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 1024];
                let _ = socket.read(&mut buf).await;
                socket.write_all(response.as_bytes()).await.unwrap();
                socket.flush().await.unwrap();
            }
        });

        let client =
            ConnectClient::with_base_url(format!("http://127.0.0.1:{port}"), "tok".to_string())
                .unwrap();

        let err_json = client
            .call_server_stream("svc", "StreamUpdates", &serde_json::json!({}), |_| {})
            .await
            .unwrap_err();
        assert!(
            matches!(err_json, CoreError::Rpc { code, message } if code == "unavailable" && message == "backend busy")
        );

        let err_text = client
            .call_server_stream("svc", "StreamUpdates", &serde_json::json!({}), |_| {})
            .await
            .unwrap_err();
        assert!(
            matches!(err_text, CoreError::Rpc { code, message } if code == "502" && message == "bad gateway")
        );
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn loopback_clients_refuse_redirects() {
        let origin = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let destination = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = ConnectClient::new_with_scheme(
            origin.local_addr().unwrap().port(),
            false,
            "test-token".to_string(),
        )
        .unwrap();
        let response = format!(
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://{}/redirected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            destination.local_addr().unwrap()
        );
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut socket, _) = origin.accept().await.unwrap();
                let mut buf = [0; 1024];
                assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
                socket.write_all(response.as_bytes()).await.unwrap();
            }
        });
        let requests = async {
            let body = serde_json::json!({});
            let unary = client.call_unary("svc", "Unary", &body).await.unwrap_err();
            let stream = client
                .call_server_stream("svc", "Stream", &body, |_| {})
                .await
                .unwrap_err();
            for error in [unary, stream] {
                assert!(error.to_string().contains("HTTP redirect (307"));
            }
        };
        tokio::select! {
            biased;
            connection = destination.accept() => panic!("redirect was followed: {connection:?}"),
            result = tokio::time::timeout(Duration::from_secs(2), requests) => result.unwrap(),
        }
        server.await.unwrap();
    }

    #[tokio::test]
    async fn stream_bounds_stalled_error_body_and_partial_frames() {
        let frame = encode_connect_frame(0, br#"{"update":1}"#).unwrap();
        for (status, prefix, expected) in [
            ("503 Service Unavailable", &b"{"[..], "error body"),
            ("200 OK", &frame[..1], "incomplete Connect frame"),
            (
                "200 OK",
                &frame[..frame.len() - 1],
                "incomplete Connect frame",
            ),
        ] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let client = ConnectClient::new_with_scheme(
                listener.local_addr().unwrap().port(),
                false,
                "test-token".to_string(),
            )
            .unwrap();
            let mut response =
                format!("HTTP/1.1 {status}\r\nContent-Length: 100\r\n\r\n").into_bytes();
            response.extend_from_slice(prefix);
            let server = tokio::spawn(async move {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buf = [0; 1024];
                assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
                socket.write_all(&response).await.unwrap();
                std::future::pending::<()>().await;
            });
            let error = tokio::time::timeout(
                Duration::from_secs(2),
                client.call_server_stream_with_timeouts(
                    "svc",
                    "Stream",
                    &serde_json::json!({}),
                    StreamTimeouts {
                        error_body: Duration::from_millis(40),
                        partial_frame: Duration::from_millis(40),
                        ..StreamTimeouts::default()
                    },
                    |_, _| ready(Ok(())),
                ),
            )
            .await
            .unwrap()
            .unwrap_err();
            assert!(error.to_string().contains(expected), "{error}");
            assert!(error.to_string().contains("timed out"), "{error}");
            server.abort();
        }
    }

    #[tokio::test]
    async fn stream_allows_idle_time_between_complete_frames() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = ConnectClient::new_with_scheme(
            listener.local_addr().unwrap().port(),
            false,
            "test-token".to_string(),
        )
        .unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let frame = encode_connect_frame(0, br#"{"update":1}"#).unwrap();
            let end = encode_connect_frame(CONNECT_FLAG_END_STREAM, b"{}").unwrap();
            let headers = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n",
                frame.len() + end.len()
            );
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket.write_all(&frame).await.unwrap();
            tokio::time::sleep(Duration::from_millis(120)).await;
            socket.write_all(&end).await.unwrap();
        });
        let mut messages = Vec::new();
        tokio::time::timeout(
            Duration::from_secs(2),
            client.call_server_stream_with_timeouts(
                "svc",
                "Stream",
                &serde_json::json!({}),
                StreamTimeouts {
                    partial_frame: Duration::from_millis(40),
                    ..StreamTimeouts::default()
                },
                |message, _| {
                    messages.push(serde_json::from_str::<Value>(message.get()).unwrap());
                    ready(Ok(()))
                },
            ),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(messages, [serde_json::json!({"update":1})]);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn unary_response_over_16mib_is_accepted_up_to_64mib() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = ConnectClient::new_with_scheme(
            listener.local_addr().unwrap().port(),
            false,
            "test-token".to_string(),
        )
        .unwrap();

        let body_len = 16 * 1024 * 1024 + 1024;
        let payload = format!(r#"{{"data":"{}"}}"#, "a".repeat(body_len - 11));
        assert!(payload.len() > 16 * 1024 * 1024);
        let payload_len = payload.len();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let headers = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {payload_len}\r\nConnection: close\r\n\r\n"
            );
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket.write_all(payload.as_bytes()).await.unwrap();
            socket.flush().await.unwrap();

            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let too_big = 64u64 * 1024 * 1024 + 1;
            let headers = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {too_big}\r\nConnection: close\r\n\r\n"
            );
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket.flush().await.unwrap();

            // Chunked response > 64 MiB without Content-Length.
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
            if socket.write_all(headers.as_bytes()).await.is_ok() {
                let chunk = vec![b'a'; 1024 * 1024];
                let chunk_hdr = format!("{:x}\r\n", chunk.len());
                for _ in 0..65 {
                    if socket.write_all(chunk_hdr.as_bytes()).await.is_err()
                        || socket.write_all(&chunk).await.is_err()
                        || socket.write_all(b"\r\n").await.is_err()
                    {
                        break;
                    }
                }
                let _ = socket.write_all(b"0\r\n\r\n").await;
            }
        });

        let ok = client
            .call_unary_json("svc", "GetCascadeTrajectorySteps", b"{}".to_vec(), |_| {
                Ok(())
            })
            .await;
        assert!(
            ok.is_ok(),
            "response over 16 MiB (<= 64 MiB) must be accepted: {ok:?}"
        );

        let err = client
            .call_unary_json("svc", "GetCascadeTrajectorySteps", b"{}".to_vec(), |_| {
                Ok(())
            })
            .await
            .unwrap_err();
        assert!(
            err.to_string().contains("response body too large"),
            "response over 64 MiB must be rejected, got: {err}"
        );

        let chunked_err = client
            .call_unary_json("svc", "GetCascadeTrajectorySteps", b"{}".to_vec(), |_| {
                Ok(())
            })
            .await
            .unwrap_err();
        assert!(
            chunked_err.to_string().contains("response body too large"),
            "chunked response over 64 MiB must be rejected, got: {chunked_err}"
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn oversized_error_body_and_invalid_utf8_unary_response_are_rejected() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = ConnectClient::new_with_scheme(
            listener.local_addr().unwrap().port(),
            false,
            "test-token".to_string(),
        )
        .unwrap();

        let err_too_big = 1024 * 1024 + 1;
        let server = tokio::spawn(async move {
            // 1) Unary 503 with Content-Length > 1 MiB.
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let headers = format!(
                "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {err_too_big}\r\nConnection: close\r\n\r\n"
            );
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket.flush().await.unwrap();

            // 2) Stream 503 with Content-Length > 1 MiB.
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let headers = format!(
                "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {err_too_big}\r\nConnection: close\r\n\r\n"
            );
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket.flush().await.unwrap();

            // 3) Unary 200 with invalid UTF-8 bytes.
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let bad = b"{\"k\":\"\xff\xfe\"}";
            let headers = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                bad.len()
            );
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket.write_all(bad).await.unwrap();
            socket.flush().await.unwrap();
        });

        let unary_err = client
            .call_unary_json("svc", "Unary", b"{}".to_vec(), |_| Ok(()))
            .await
            .unwrap_err();
        assert!(
            unary_err.to_string().contains("response body too large"),
            "oversized unary error body must be rejected, got: {unary_err}"
        );

        let stream_err = client
            .call_server_stream("svc", "Stream", &serde_json::json!({}), |_| {})
            .await
            .unwrap_err();
        assert!(
            stream_err.to_string().contains("response body too large"),
            "oversized stream error body must be rejected, got: {stream_err}"
        );

        let utf8_err = client
            .call_unary_json("svc", "Unary", b"{}".to_vec(), |_| Ok(()))
            .await
            .unwrap_err();
        assert!(
            matches!(utf8_err, CoreError::Transport(ref msg) if msg.contains("invalid utf-8")),
            "invalid utf-8 unary response must return Transport error, got: {utf8_err:?}"
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn idle_stream_without_frames_errors_after_timeout() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = ConnectClient::new_with_scheme(
            listener.local_addr().unwrap().port(),
            false,
            "test-token".to_string(),
        )
        .unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
            let frame = encode_connect_frame(0, br#"{"update":1}"#).unwrap();
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/connect+json\r\nTransfer-Encoding: chunked\r\n\r\n";
            socket.write_all(headers.as_bytes()).await.unwrap();
            socket
                .write_all(format!("{:x}\r\n", frame.len()).as_bytes())
                .await
                .unwrap();
            socket.write_all(&frame).await.unwrap();
            socket.write_all(b"\r\n").await.unwrap();
            socket.flush().await.unwrap();
            std::future::pending::<()>().await;
        });

        let mut messages = Vec::new();
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            client.call_server_stream_with_timeouts(
                "svc",
                "Stream",
                &serde_json::json!({}),
                StreamTimeouts {
                    idle: Some(Duration::from_millis(150)),
                    ..StreamTimeouts::default()
                },
                |message, _| {
                    messages.push(serde_json::from_str::<Value>(message.get()).unwrap());
                    ready(Ok(()))
                },
            ),
        )
        .await;
        server.abort();
        let error = result
            .expect("idle stream must fail after idle timeout instead of hanging")
            .unwrap_err();
        assert_eq!(messages, [serde_json::json!({"update": 1})]);
        assert!(
            error.to_string().contains("timed out") && error.to_string().contains("idle"),
            "expected idle timeout error, got: {error}"
        );
    }

    #[tokio::test]
    async fn html_fallback_on_200_ok_returns_unimplemented_instead_of_frame_error() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = ConnectClient::new_with_scheme(
            listener.local_addr().unwrap().port(),
            false,
            "test-token".to_string(),
        )
        .unwrap();
        let server = tokio::spawn(async move {
            let html = b"<!doctype html><html><body>SPA fallback</body></html>";
            for _ in 0..2 {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 1024];
                assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
                let headers = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    html.len()
                );
                socket.write_all(headers.as_bytes()).await.unwrap();
                socket.write_all(html).await.unwrap();
                socket.flush().await.unwrap();
            }
        });

        let stream_err = client
            .call_server_stream(
                "exa.remoting.RemotingService",
                "ConnectRemote",
                &serde_json::json!({"remoteMultiHop": "ssh://vps"}),
                |_| {},
            )
            .await
            .unwrap_err();
        assert!(
            matches!(stream_err, CoreError::Rpc { ref code, .. } if code == "unimplemented"),
            "expected unimplemented RPC error for HTML stream fallback, got: {stream_err:?}"
        );

        let unary_err = client
            .call_unary_json(
                "exa.remoting.RemotingService",
                "ListRemotes",
                b"{}".to_vec(),
                |_| Ok(()),
            )
            .await
            .unwrap_err();
        assert!(
            matches!(unary_err, CoreError::Rpc { ref code, .. } if code == "unimplemented"),
            "expected unimplemented RPC error for HTML unary fallback, got: {unary_err:?}"
        );
        server.await.unwrap();
    }
}

