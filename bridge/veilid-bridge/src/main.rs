//! Local Veilid daemon for the Synchronator.
//!
//! Speaks a length-prefixed JSON protocol on a Unix domain socket:
//!   u32be length | UTF-8 JSON object
//!
//! Requests carry an `id`. Replies echo that `id`. Unsolicited Veilid
//! updates are sent as `{"event": ...}` objects.

use anyhow::{anyhow, Context, Result};
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{broadcast, Mutex};
use veilid_core::{
    api_startup, AttachmentState, Crypto, DHTSchema, KeyPair, OperationId, RecordKey, RouteId,
    Target, UpdateCallback, VeilidAPI, VeilidConfig, VeilidUpdate, CRYPTO_KIND_VLD0,
};

const MAX_FRAME: usize = 8 * 1024 * 1024;

#[derive(Debug, Deserialize)]
struct Request {
    id: u64,
    op: String,
    #[serde(default)]
    blob: Option<String>,
    #[serde(default)]
    route_id: Option<String>,
    #[serde(default)]
    payload: Option<String>,
    #[serde(default)]
    timeout_ms: Option<u64>,
    #[serde(default)]
    call_id: Option<String>,
    #[serde(default)]
    record_key: Option<String>,
    #[serde(default)]
    owner: Option<String>,
    #[serde(default)]
    force_refresh: Option<bool>,
}

struct Args {
    socket: PathBuf,
    state_dir: PathBuf,
    namespace: String,
    listen_port: u16,
}

fn parse_args() -> Result<Args> {
    let mut socket = None;
    let mut state_dir = None;
    let mut namespace = None;
    let mut listen_port = 0u16;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--socket" => socket = args.next().map(PathBuf::from),
            "--state-dir" => state_dir = args.next().map(PathBuf::from),
            "--namespace" => namespace = args.next(),
            "--listen-port" => {
                listen_port = args
                    .next()
                    .ok_or_else(|| anyhow!("--listen-port needs a value"))?
                    .parse()
                    .context("listen port")?;
            }
            "--help" | "-h" => {
                eprintln!(
                    "veilid-bridge --socket PATH --state-dir PATH --namespace NAME [--listen-port N]"
                );
                std::process::exit(0);
            }
            other => return Err(anyhow!("unknown argument: {other}")),
        }
    }
    Ok(Args {
        socket: socket.ok_or_else(|| anyhow!("--socket is required"))?,
        state_dir: state_dir.ok_or_else(|| anyhow!("--state-dir is required"))?,
        namespace: namespace.ok_or_else(|| anyhow!("--namespace is required"))?,
        listen_port,
    })
}

fn make_config(args: &Args) -> VeilidConfig {
    let storage = args.state_dir.join("veilid-store");
    let mut config = VeilidConfig::new(
        "omniversal-synchronator",
        "ophelia",
        "",
        Some(storage.to_string_lossy().as_ref()),
        Some(args.state_dir.to_string_lossy().as_ref()),
    );
    config.namespace = args.namespace.clone();
    config.protected_store.always_use_insecure_storage = true;
    config.protected_store.directory = args
        .state_dir
        .join("protected_store")
        .to_string_lossy()
        .to_string();
    config.table_store.directory = args
        .state_dir
        .join("table_store")
        .to_string_lossy()
        .to_string();
    config.block_store.directory = args
        .state_dir
        .join("block_store")
        .to_string_lossy()
        .to_string();
    config.network.upnp = false;
    if args.listen_port != 0 {
        let addr = format!(":{}", args.listen_port);
        config.network.protocol.udp.listen_address = addr.clone();
        config.network.protocol.tcp.listen_address = addr.clone();
        config.network.protocol.ws.listen_address = addr;
    }
    config
}

fn attachment_ready(state: AttachmentState) -> bool {
    matches!(
        state,
        AttachmentState::AttachedGood
            | AttachmentState::AttachedStrong
            | AttachmentState::AttachedFull
    )
}

async fn wait_attached(
    api: &VeilidAPI,
    rx: &mut broadcast::Receiver<VeilidUpdate>,
    timeout_ms: u64,
) -> Result<Value> {
    let deadline = tokio::time::Instant::now() + tokio::time::Duration::from_millis(timeout_ms);
    loop {
        if let Ok(state) = api.get_state().await {
            let attachment = state.attachment;
            if attachment.public_internet_ready && attachment_ready(attachment.state) {
                return Ok(json!({
                    "state": format!("{:?}", attachment.state),
                    "public_internet_ready": attachment.public_internet_ready,
                }));
            }
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(anyhow!("timed out waiting for Veilid attachment"));
        }
        match tokio::time::timeout(remaining, rx.recv()).await {
            Ok(Ok(VeilidUpdate::Attachment(info))) => {
                if info.public_internet_ready && attachment_ready(info.state) {
                    return Ok(json!({
                        "state": format!("{:?}", info.state),
                        "public_internet_ready": info.public_internet_ready,
                    }));
                }
            }
            Ok(Ok(_)) => {}
            Ok(Err(broadcast::error::RecvError::Lagged(_))) => {}
            Ok(Err(broadcast::error::RecvError::Closed)) => {
                return Err(anyhow!("Veilid update channel closed"));
            }
            Err(_) => return Err(anyhow!("timed out waiting for Veilid attachment")),
        }
    }
}

async fn allocate_route(api: &VeilidAPI) -> Result<Value> {
    let mut last_err = anyhow!("route allocation did not run");
    for attempt in 1..=40 {
        match api.new_private_route().await {
            Ok(route) => {
                return Ok(json!({
                    "route_id": route.route_id.to_string(),
                    "blob": B64.encode(route.blob),
                    "attempts": attempt,
                }));
            }
            Err(err) => {
                last_err = anyhow!("new_private_route attempt {attempt}: {err}");
                tokio::time::sleep(tokio::time::Duration::from_millis(1500)).await;
            }
        }
    }
    Err(last_err)
}

fn parse_record_key(value: &str) -> Result<RecordKey> {
    RecordKey::from_str(value).map_err(|e| anyhow!("parse DHT record key: {e}"))
}

fn parse_owner(value: &str) -> Result<KeyPair> {
    KeyPair::from_str(value).map_err(|e| anyhow!("parse DHT owner keypair: {e}"))
}

async fn open_dht_with_retry(
    api: &VeilidAPI,
    record_key: RecordKey,
    writer: Option<KeyPair>,
) -> Result<veilid_core::DHTRecordDescriptor> {
    let mut last_err = anyhow!("open_dht_record did not run");
    for attempt in 1..=30 {
        let rc = api.routing_context()?;
        match rc.open_dht_record(record_key.clone(), writer.clone(), None).await {
            Ok(desc) => return Ok(desc),
            Err(err) => {
                last_err = anyhow!("open_dht_record attempt {attempt}: {err}");
                tokio::time::sleep(tokio::time::Duration::from_millis(1000)).await;
            }
        }
    }
    Err(last_err)
}

async fn ensure_dht_record(api: &VeilidAPI, record_key: Option<String>, owner: Option<String>) -> Result<Value> {
    let rc = api.routing_context()?;
    match (record_key, owner) {
        (Some(key_str), Some(owner_str)) => {
            let key = parse_record_key(&key_str)?;
            let owner_pair = parse_owner(&owner_str)?;
            match open_dht_with_retry(api, key.clone(), Some(owner_pair.clone())).await {
                Ok(desc) => Ok(json!({
                    "record_key": desc.key().to_string(),
                    "owner": owner_str,
                    "created": false,
                })),
                Err(open_err) => {
                    // A wiped local store still owns the same deterministic
                    // record. Recreate it with the persisted owner keypair.
                    let schema = DHTSchema::dflt(1)?;
                    match rc
                        .create_dht_record(CRYPTO_KIND_VLD0, schema, Some(owner_pair))
                        .await
                    {
                        Ok(desc) => Ok(json!({
                            "record_key": desc.key().to_string(),
                            "owner": owner_str,
                            "created": true,
                        })),
                        Err(create_err) => Err(anyhow!(
                            "could not reopen DHT record ({open_err}); recreate failed ({create_err})"
                        )),
                    }
                }
            }
        }
        (None, None) => {
            let owner_pair = Crypto::generate_keypair(CRYPTO_KIND_VLD0)
                .map_err(|e| anyhow!("generate DHT owner keypair: {e}"))?;
            let schema = DHTSchema::dflt(1)?;
            let desc = rc
                .create_dht_record(CRYPTO_KIND_VLD0, schema, Some(owner_pair.clone()))
                .await
                .map_err(|e| anyhow!("create_dht_record: {e}"))?;
            Ok(json!({
                "record_key": desc.key().to_string(),
                "owner": owner_pair.to_string(),
                "created": true,
            }))
        }
        _ => Err(anyhow!(
            "dht_ensure requires both record_key and owner, or neither"
        )),
    }
}

async fn publish_route_blob(api: &VeilidAPI, record_key: &str, owner: &str, blob: Vec<u8>) -> Result<Value> {
    if blob.len() > 32768 {
        return Err(anyhow!(
            "route blob is {} bytes; Veilid DHT values max out at 32768",
            blob.len()
        ));
    }
    let key = parse_record_key(record_key)?;
    let owner_pair = parse_owner(owner)?;
    let _ = open_dht_with_retry(api, key.clone(), Some(owner_pair)).await?;
    let rc = api.routing_context()?;
    rc.set_dht_value(key.clone(), 0, blob, None)
        .await
        .map_err(|e| anyhow!("set_dht_value: {e}"))?;
    let flushed = rc
        .flush_dht_record(key, Some(std::time::Duration::from_secs(30)))
        .await
        .unwrap_or(false);
    Ok(json!({ "flushed": flushed }))
}

async fn resolve_route_blob(api: &VeilidAPI, record_key: &str, force_refresh: bool) -> Result<Value> {
    let key = parse_record_key(record_key)?;
    let _ = open_dht_with_retry(api, key.clone(), None).await?;
    let mut last_err = anyhow!("DHT route blob was empty");
    for attempt in 1..=30 {
        let rc = api.routing_context()?;
        match rc.get_dht_value(key.clone(), 0, force_refresh || attempt > 1).await {
            Ok(Some(value)) => {
                return Ok(json!({
                    "blob": B64.encode(value.data()),
                    "attempts": attempt,
                }));
            }
            Ok(None) => {
                last_err = anyhow!("DHT record {record_key} has no route blob yet");
            }
            Err(err) => {
                last_err = anyhow!("get_dht_value attempt {attempt}: {err}");
            }
        }
        tokio::time::sleep(tokio::time::Duration::from_millis(1000)).await;
    }
    Err(last_err)
}

async fn handle_request(
    api: &VeilidAPI,
    updates: &broadcast::Sender<VeilidUpdate>,
    req: Request,
) -> Value {
    let result: Result<Value> = async {
        match req.op.as_str() {
            "status" => {
                let state = api.get_state().await?;
                let attachment = json!({
                    "state": format!("{:?}", state.attachment.state),
                    "public_internet_ready": state.attachment.public_internet_ready,
                });
                Ok(json!({ "attachment": attachment }))
            }
            "wait_attached" => {
                let mut rx = updates.subscribe();
                wait_attached(api, &mut rx, req.timeout_ms.unwrap_or(90_000)).await
            }
            "new_route" => allocate_route(api).await,
            "dht_ensure" => ensure_dht_record(api, req.record_key, req.owner).await,
            "dht_publish" => {
                let record_key = req
                    .record_key
                    .ok_or_else(|| anyhow!("record_key is required"))?;
                let owner = req.owner.ok_or_else(|| anyhow!("owner is required"))?;
                let blob_b64 = req.blob.ok_or_else(|| anyhow!("blob is required"))?;
                let blob = B64.decode(blob_b64).context("decode route blob")?;
                publish_route_blob(api, &record_key, &owner, blob).await
            }
            "dht_get" => {
                let record_key = req
                    .record_key
                    .ok_or_else(|| anyhow!("record_key is required"))?;
                resolve_route_blob(api, &record_key, req.force_refresh.unwrap_or(true)).await
            }
            "import_route" => {
                let blob_b64 = req.blob.ok_or_else(|| anyhow!("blob is required"))?;
                let blob = B64.decode(blob_b64).context("decode route blob")?;
                let route_id = api.import_remote_private_route(blob)?;
                Ok(json!({ "route_id": route_id.to_string() }))
            }
            "app_message" => {
                let route_id = req.route_id.ok_or_else(|| anyhow!("route_id is required"))?;
                let payload_b64 = req.payload.ok_or_else(|| anyhow!("payload is required"))?;
                let payload = B64.decode(payload_b64).context("decode payload")?;
                if payload.len() > 32768 {
                    return Err(anyhow!(
                        "payload is {} bytes; Veilid app messages max out at 32768",
                        payload.len()
                    ));
                }
                let parsed: RouteId = route_id.parse().context("parse route id")?;
                let rc = api.routing_context()?;
                rc.app_message(Target::RouteId(parsed), payload).await?;
                Ok(json!({}))
            }
            "app_call" => {
                let route_id = req.route_id.ok_or_else(|| anyhow!("route_id is required"))?;
                let payload_b64 = req.payload.ok_or_else(|| anyhow!("payload is required"))?;
                let payload = B64.decode(payload_b64).context("decode payload")?;
                if payload.len() > 32768 {
                    return Err(anyhow!(
                        "payload is {} bytes; Veilid app messages max out at 32768",
                        payload.len()
                    ));
                }
                let parsed: RouteId = route_id.parse().context("parse route id")?;
                let rc = api.routing_context()?;
                let reply = rc.app_call(Target::RouteId(parsed), payload).await?;
                Ok(json!({ "reply": B64.encode(reply) }))
            }
            "app_call_reply" => {
                let call_id = req.call_id.ok_or_else(|| anyhow!("call_id is required"))?;
                let payload_b64 = req.payload.ok_or_else(|| anyhow!("payload is required"))?;
                let payload = B64.decode(payload_b64).context("decode payload")?;
                if payload.len() > 32768 {
                    return Err(anyhow!(
                        "reply is {} bytes; Veilid app messages max out at 32768",
                        payload.len()
                    ));
                }
                let parsed: OperationId = call_id.parse().context("parse call id")?;
                api.app_call_reply(parsed, payload).await?;
                Ok(json!({}))
            }
            "shutdown" => {
                api.detach().await.ok();
                api.clone().shutdown().await;
                Ok(json!({ "shutdown": true }))
            }
            other => Err(anyhow!("unknown op {other}")),
        }
    }
    .await;

    match result {
        Ok(mut value) => {
            if let Some(obj) = value.as_object_mut() {
                obj.insert("id".into(), json!(req.id));
                obj.insert("ok".into(), json!(true));
                value
            } else {
                json!({ "id": req.id, "ok": true, "value": value })
            }
        }
        Err(err) => json!({ "id": req.id, "ok": false, "error": format!("{err:#}") }),
    }
}

fn update_event(update: VeilidUpdate) -> Option<Value> {
    match update {
        VeilidUpdate::AppMessage(msg) => Some(json!({
            "event": "app_message",
            "route_id": msg.route_id().map(|r| r.to_string()),
            "payload": B64.encode(msg.message()),
        })),
        VeilidUpdate::AppCall(call) => Some(json!({
            "event": "app_call",
            "call_id": call.id().to_string(),
            "route_id": call.route_id().map(|r| r.to_string()),
            "payload": B64.encode(call.message()),
        })),
        VeilidUpdate::Attachment(info) => Some(json!({
            "event": "attachment",
            "state": format!("{:?}", info.state),
            "public_internet_ready": info.public_internet_ready,
        })),
        VeilidUpdate::RouteChange(change) => Some(json!({
            "event": "route_change",
            "dead_routes": change.dead_routes.iter().map(|r| r.to_string()).collect::<Vec<_>>(),
            "dead_remote_routes": change.dead_remote_routes.iter().map(|r| r.to_string()).collect::<Vec<_>>(),
        })),
        VeilidUpdate::Shutdown => Some(json!({ "event": "shutdown" })),
        _ => None,
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = parse_args()?;
    std::fs::create_dir_all(&args.state_dir)?;
    if args.socket.exists() {
        std::fs::remove_file(&args.socket)?;
    }
    if let Some(parent) = args.socket.parent() {
        std::fs::create_dir_all(parent)?;
    }

    let (tx, _) = broadcast::channel::<VeilidUpdate>(256);
    let tx_cb = tx.clone();
    let update_callback: UpdateCallback = Arc::new(move |update| {
        let _ = tx_cb.send(update);
    });

    eprintln!("veilid-bridge: starting node namespace={}", args.namespace);
    let api = api_startup(update_callback, make_config(&args))
        .await
        .map_err(|e| anyhow!("api_startup: {e}"))?;
    api.attach()
        .await
        .map_err(|e| anyhow!("attach: {e}"))?;
    eprintln!("veilid-bridge: attach requested");

    let listener = UnixListener::bind(&args.socket)
        .with_context(|| format!("bind {}", args.socket.display()))?;
    eprintln!("veilid-bridge: listening on {}", args.socket.display());

    let api = Arc::new(api);
    let writer_lock = Arc::new(Mutex::new(()));

    loop {
        let (stream, _) = listener.accept().await?;
        let api = api.clone();
        let tx = tx.clone();
        let writer_lock = writer_lock.clone();
        tokio::spawn(async move {
            if let Err(err) = serve_client(stream, api, tx, writer_lock).await {
                eprintln!("veilid-bridge: client error: {err:#}");
            }
        });
    }
}

async fn serve_client(
    stream: UnixStream,
    api: Arc<VeilidAPI>,
    updates: broadcast::Sender<VeilidUpdate>,
    writer_lock: Arc<Mutex<()>>,
) -> Result<()> {
    let (mut reader, writer) = stream.into_split();
    let writer = Arc::new(Mutex::new(writer));
    let mut update_rx = updates.subscribe();

    let writer_events = writer.clone();
    let writer_lock_events = writer_lock.clone();
    let event_task = tokio::spawn(async move {
        loop {
            match update_rx.recv().await {
                Ok(update) => {
                    if let Some(event) = update_event(update) {
                        let _guard = writer_lock_events.lock().await;
                        let mut w = writer_events.lock().await;
                        if write_split_frame(&mut w, &event).await.is_err() {
                            break;
                        }
                    }
                }
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    loop {
        let frame = match read_split_frame(&mut reader).await {
            Ok(Some(v)) => v,
            Ok(None) => break,
            Err(err) => {
                event_task.abort();
                return Err(err);
            }
        };
        let req: Request = serde_json::from_value(frame)?;
        // Handle RPCs concurrently. app_call waits for the remote peer, and
        // that peer's ack arrives as a separate app_call_reply on this socket.
        let api = api.clone();
        let updates = updates.clone();
        let writer = writer.clone();
        let writer_lock = writer_lock.clone();
        tokio::spawn(async move {
            let reply = handle_request(&api, &updates, req).await;
            let shutdown = reply
                .get("shutdown")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let _guard = writer_lock.lock().await;
            let mut w = writer.lock().await;
            if write_split_frame(&mut w, &reply).await.is_ok() && shutdown {
                std::process::exit(0);
            }
        });
    }
    event_task.abort();
    Ok(())
}

async fn write_split_frame(
    writer: &mut tokio::net::unix::OwnedWriteHalf,
    value: &Value,
) -> Result<()> {
    let bytes = serde_json::to_vec(value)?;
    writer.write_u32(bytes.len() as u32).await?;
    writer.write_all(&bytes).await?;
    writer.flush().await?;
    Ok(())
}

async fn read_split_frame(
    reader: &mut tokio::net::unix::OwnedReadHalf,
) -> Result<Option<Value>> {
    let len = match reader.read_u32().await {
        Ok(n) => n as usize,
        Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(err) => return Err(err.into()),
    };
    if len == 0 || len > MAX_FRAME {
        return Err(anyhow!("invalid frame length {len}"));
    }
    let mut buf = vec![0u8; len];
    reader.read_exact(&mut buf).await?;
    Ok(Some(serde_json::from_slice(&buf)?))
}
