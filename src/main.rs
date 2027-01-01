mod config;

use std::{path::PathBuf, sync::Arc, time::Duration};

use axum::{
    body::{Body, Bytes},
    extract::{Request, State},
    http::{header, StatusCode},
    routing::post,
    Json, Router,
};
use serde::Deserialize;
use serde_json::{json, Value};
use subtle::ConstantTimeEq;
use tokio::{
    net::TcpListener,
    process::Command,
    sync::Mutex,
    time::{sleep, timeout, Instant},
};

use crate::config::{valid_env, Config};

struct AppState {
    expected_auth: String,
    app_dir: PathBuf,
    infisical_project_id: String,
    infisical_client_id: String,
    infisical_client_secret: String,
    infisical_path: String,
    default_env: String,
    deploy_timeout: Duration,
    max_body_bytes: usize,
    body_read_timeout: Duration,
    // Ayni anda tek deploy; bosta kapanma da buna bakar.
    deploy_lock: Arc<Mutex<()>>,
    last_activity: Mutex<Instant>,
}

impl AppState {
    fn new(config: &Config) -> Self {
        Self {
            expected_auth: format!("Bearer {}", config.webhook_secret),
            app_dir: config.app_dir.clone(),
            infisical_project_id: config.infisical_project_id.clone(),
            infisical_client_id: config.infisical_client_id.clone(),
            infisical_client_secret: config.infisical_client_secret.clone(),
            infisical_path: config.infisical_path.clone(),
            default_env: config.default_env.clone(),
            deploy_timeout: config.deploy_timeout,
            max_body_bytes: config.max_body_bytes,
            body_read_timeout: config.body_read_timeout,
            deploy_lock: Arc::new(Mutex::new(())),
            last_activity: Mutex::new(Instant::now()),
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DeployPayload {
    env: Option<String>,
}

fn parse_deploy_payload(body: &[u8]) -> Result<DeployPayload, ()> {
    if body.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok(DeployPayload { env: None });
    }
    serde_json::from_slice::<DeployPayload>(body).map_err(|_| ())
}

type Reply = (StatusCode, Json<Value>);

fn reply(code: StatusCode, key: &str, msg: &str) -> Reply {
    (code, Json(json!({ key: msg })))
}

#[derive(Debug, PartialEq, Eq)]
enum BodyReadError {
    TooLarge,
    Timeout,
    Invalid,
}

fn is_length_limit_error(err: &axum::Error) -> bool {
    let mut source = std::error::Error::source(err);
    while let Some(current) = source {
        if current.to_string() == "length limit exceeded" {
            return true;
        }
        source = current.source();
    }
    false
}

async fn read_limited_body(
    body: Body,
    limit: usize,
    read_timeout: Duration,
) -> Result<Bytes, BodyReadError> {
    match timeout(read_timeout, axum::body::to_bytes(body, limit)).await {
        Ok(Ok(bytes)) => Ok(bytes),
        Ok(Err(err)) => {
            if is_length_limit_error(&err) {
                Err(BodyReadError::TooLarge)
            } else {
                Err(BodyReadError::Invalid)
            }
        }
        Err(_) => Err(BodyReadError::Timeout),
    }
}

async fn trigger_update(State(state): State<Arc<AppState>>, request: Request) -> Reply {
    *state.last_activity.lock().await = Instant::now();

    let (parts, body) = request.into_parts();

    // Once yetki kontrolu, sonra govde okuma: yetkisiz istekler govde
    // tamponlayamaz.
    let auth = parts
        .headers
        .get(header::AUTHORIZATION)
        .map(|v| v.as_bytes())
        .unwrap_or_default();
    if !bool::from(auth.ct_eq(state.expected_auth.as_bytes())) {
        return reply(StatusCode::UNAUTHORIZED, "detail", "Unauthorized");
    }

    // Limit ustu Content-Length bildiren istekleri govdeyi okumadan reddet.
    if let Some(len) = parts
        .headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok())
    {
        if len > state.max_body_bytes as u64 {
            return reply(StatusCode::PAYLOAD_TOO_LARGE, "detail", "Payload too large");
        }
    }

    let body = match read_limited_body(body, state.max_body_bytes, state.body_read_timeout).await {
        Ok(body) => body,
        Err(BodyReadError::TooLarge) => {
            return reply(StatusCode::PAYLOAD_TOO_LARGE, "detail", "Payload too large");
        }
        Err(BodyReadError::Timeout) => {
            return reply(StatusCode::REQUEST_TIMEOUT, "detail", "Request timeout");
        }
        Err(BodyReadError::Invalid) => {
            return reply(StatusCode::BAD_REQUEST, "detail", "Invalid payload");
        }
    };

    let Ok(payload) = parse_deploy_payload(&body) else {
        return reply(
            StatusCode::UNPROCESSABLE_ENTITY,
            "detail",
            "Invalid payload",
        );
    };
    let deploy_env = payload
        .env
        .clone()
        .unwrap_or_else(|| state.default_env.clone());
    if !valid_env(&deploy_env) {
        return reply(StatusCode::UNPROCESSABLE_ENTITY, "detail", "Invalid env");
    }

    let Ok(guard) = state.deploy_lock.clone().try_lock_owned() else {
        return reply(StatusCode::CONFLICT, "detail", "Deploy already running");
    };

    // Ayri task: istemci baglantiyi koparsa bile deploy yarida kalmaz.
    let task_state = state.clone();
    let task = tokio::spawn(async move {
        let _guard = guard;
        let result =
            match timeout(task_state.deploy_timeout, deploy(&deploy_env, &task_state)).await {
                Ok(result) => result,
                Err(_) => Err("deploy timed out".to_string()),
            };
        if let Err(e) = &result {
            eprintln!("deploy failed: {e}");
        }
        *task_state.last_activity.lock().await = Instant::now();
        result
    });

    match task.await {
        Ok(Ok(())) => reply(StatusCode::OK, "status", "updated"),
        _ => reply(StatusCode::INTERNAL_SERVER_ERROR, "detail", "Deploy failed"),
    }
}

async fn deploy(env_name: &str, state: &AppState) -> Result<(), String> {
    // Secret arguman olarak degil env ile gecer (ps ciktisinda gorunmez).
    let login = Command::new("infisical")
        .args(["login", "--method=universal-auth", "--silent", "--plain"])
        .env(
            "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID",
            &state.infisical_client_id,
        )
        .env(
            "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET",
            &state.infisical_client_secret,
        )
        .env_remove("INFISICAL_TOKEN")
        .env_remove("DEPLOY_WEBHOOK_SECRET")
        .kill_on_drop(true)
        .output()
        .await
        .map_err(|e| format!("infisical login: {e}"))?;
    if !login.status.success() {
        return Err(format!("infisical login: {}", login.status));
    }
    let token = String::from_utf8_lossy(&login.stdout).trim().to_string();

    // Shell yok: her arguman ayri ayri verilir.
    let status = Command::new("infisical")
        .arg("run")
        .arg(format!("--projectId={}", state.infisical_project_id))
        .arg(format!("--env={env_name}"))
        .arg(format!("--path={}", state.infisical_path))
        .args(["--", "docker", "compose", "up", "-d"])
        .args(["--pull", "always", "--remove-orphans"])
        .current_dir(&state.app_dir)
        .env("INFISICAL_TOKEN", token)
        .env_remove("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID")
        .env_remove("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET")
        .env_remove("DEPLOY_WEBHOOK_SECRET")
        .kill_on_drop(true)
        .status()
        .await
        .map_err(|e| format!("infisical run: {e}"))?;
    if !status.success() {
        return Err(format!("compose: {status}"));
    }
    Ok(())
}

async fn idle(state: Arc<AppState>, limit: Duration) {
    // 0 = bosta kapanma yok (Docker ve dogrudan systemd modu icin).
    if limit.is_zero() {
        return std::future::pending().await;
    }
    loop {
        sleep(Duration::from_secs(5)).await;
        let quiet = state.last_activity.lock().await.elapsed() >= limit;
        if quiet && state.deploy_lock.try_lock().is_ok() {
            return;
        }
    }
}

async fn ctrl_c_signal() {
    if let Err(e) = tokio::signal::ctrl_c().await {
        eprintln!("failed to listen for ctrl-c signal: {e}");
        std::future::pending::<()>().await;
    }
}

#[cfg(unix)]
async fn terminate_signal() {
    use tokio::signal::unix::{signal, SignalKind};

    match signal(SignalKind::terminate()) {
        Ok(mut sig) => {
            sig.recv().await;
        }
        Err(e) => {
            eprintln!("failed to listen for SIGTERM signal: {e}");
            std::future::pending::<()>().await;
        }
    }
}

#[cfg(not(unix))]
async fn terminate_signal() {
    std::future::pending::<()>().await;
}

async fn shutdown_signal(state: Arc<AppState>, idle_limit: Duration) {
    tokio::select! {
        _ = idle(state, idle_limit) => {}
        _ = ctrl_c_signal() => {}
        _ = terminate_signal() => {}
    }
}

#[cfg(unix)]
fn take_systemd_listener() -> std::io::Result<Option<std::net::TcpListener>> {
    listenfd::ListenFd::from_env().take_tcp_listener(0)
}

#[cfg(not(unix))]
fn take_systemd_listener() -> std::io::Result<Option<std::net::TcpListener>> {
    Ok(None)
}

async fn bind_listener(listen_addr: &str) -> Result<TcpListener, Box<dyn std::error::Error>> {
    // systemd soketi verdiyse onu kullan, yoksa kendimiz dinle.
    if let Some(std_listener) = take_systemd_listener()? {
        std_listener.set_nonblocking(true)?;
        return Ok(TcpListener::from_std(std_listener)?);
    }

    TcpListener::bind(listen_addr)
        .await
        .map_err(|e| format!("failed to bind LISTEN_ADDR ({listen_addr}): {e}").into())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let config = Config::from_env()?;
    let state = Arc::new(AppState::new(&config));

    let listener = bind_listener(&config.listen_addr).await?;
    if let Ok(addr) = listener.local_addr() {
        eprintln!("deploy-agent listening on http://{addr}");
    }

    let app = Router::new()
        .route(&config.webhook_path, post(trigger_update))
        .with_state(state.clone());

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal(state, config.idle_exit))
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use http_body::Frame;
    use std::{
        pin::Pin,
        task::{Context, Poll},
    };

    struct PendingBody;

    impl http_body::Body for PendingBody {
        type Data = Bytes;
        type Error = std::io::Error;

        fn poll_frame(
            self: Pin<&mut Self>,
            _cx: &mut Context<'_>,
        ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
            Poll::Pending
        }
    }

    #[tokio::test]
    async fn body_within_limit_is_read() {
        let body = Body::from("hello");
        let result = read_limited_body(body, 5, Duration::from_secs(1)).await;
        assert_eq!(result.unwrap(), Bytes::from_static(b"hello"));
    }

    #[tokio::test]
    async fn oversized_body_is_rejected() {
        let body = Body::from(vec![b'a'; 11]);
        let result = read_limited_body(body, 10, Duration::from_secs(1)).await;
        assert!(matches!(result, Err(BodyReadError::TooLarge)));
    }

    #[tokio::test]
    async fn slow_body_times_out() {
        let body = Body::new(PendingBody);
        let result = read_limited_body(body, 10, Duration::from_millis(20)).await;
        assert!(matches!(result, Err(BodyReadError::Timeout)));
    }

    #[test]
    fn empty_or_env_only_payload_is_accepted() {
        assert_eq!(parse_deploy_payload(b"").unwrap().env, None);
        assert_eq!(parse_deploy_payload(b"  \n").unwrap().env, None);
        assert_eq!(parse_deploy_payload(b"{}").unwrap().env, None);
        assert_eq!(
            parse_deploy_payload(br#"{"env":"prod"}"#).unwrap().env,
            Some("prod".to_owned())
        );
    }

    #[test]
    fn legacy_or_unknown_payload_fields_are_rejected() {
        assert!(parse_deploy_payload(br#"{"client_id":"a","client_secret":"b"}"#).is_err());
        assert!(parse_deploy_payload(br#"{"env":"prod","client_id":"a"}"#).is_err());
        assert!(parse_deploy_payload(br#"{"env":"prod","extra":1}"#).is_err());
        assert!(parse_deploy_payload(b"not json").is_err());
    }
}
