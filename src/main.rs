mod config;

use std::{path::PathBuf, sync::Arc, time::Duration};

use axum::{
    extract::State,
    http::{header, HeaderMap, StatusCode},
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
    infisical_path: String,
    default_env: String,
    deploy_timeout: Duration,
    // Ayni anda tek deploy; bosta kapanma da buna bakar.
    deploy_lock: Arc<Mutex<()>>,
    last_activity: Mutex<Instant>,
}

impl AppState {
    fn new(config: &Config) -> Self {
        Self {
            expected_auth: format!("Bearer {}", config.webhook_secret),
            app_dir: config.app_dir.clone(),
            infisical_path: config.infisical_path.clone(),
            default_env: config.default_env.clone(),
            deploy_timeout: config.deploy_timeout,
            deploy_lock: Arc::new(Mutex::new(())),
            last_activity: Mutex::new(Instant::now()),
        }
    }
}

#[derive(Deserialize)]
struct DeployPayload {
    client_id: String,
    client_secret: String,
    env: Option<String>,
}

type Reply = (StatusCode, Json<Value>);

fn reply(code: StatusCode, key: &str, msg: &str) -> Reply {
    (code, Json(json!({ key: msg })))
}

async fn trigger_update(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Reply {
    *state.last_activity.lock().await = Instant::now();

    // Once yetki kontrolu, sonra govdeyi ayristirma.
    let auth = headers
        .get(header::AUTHORIZATION)
        .map(|v| v.as_bytes())
        .unwrap_or_default();
    if !bool::from(auth.ct_eq(state.expected_auth.as_bytes())) {
        return reply(StatusCode::UNAUTHORIZED, "detail", "Unauthorized");
    }

    let Ok(payload) = serde_json::from_slice::<DeployPayload>(&body) else {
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
        let result = match timeout(
            task_state.deploy_timeout,
            deploy(&payload, &deploy_env, &task_state),
        )
        .await
        {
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

async fn deploy(p: &DeployPayload, env_name: &str, state: &AppState) -> Result<(), String> {
    // Secret arguman olarak degil env ile gecer (ps ciktisinda gorunmez).
    let login = Command::new("infisical")
        .args(["login", "--method=universal-auth", "--silent", "--plain"])
        .env("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID", &p.client_id)
        .env("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET", &p.client_secret)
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
        .arg(format!("--env={env_name}"))
        .arg(format!("--path={}", state.infisical_path))
        .args(["--", "docker", "compose", "up", "-d"])
        .args(["--pull", "always", "--remove-orphans"])
        .current_dir(&state.app_dir)
        .env("INFISICAL_TOKEN", token)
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
        eprintln!("ctrl-c sinyali dinlenemedi: {e}");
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
            eprintln!("SIGTERM sinyali dinlenemedi: {e}");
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
        .map_err(|e| format!("LISTEN_ADDR ({listen_addr}) dinlenemedi: {e}").into())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let config = Config::from_env()?;
    let state = Arc::new(AppState::new(&config));

    let listener = bind_listener(&config.listen_addr).await?;
    if let Ok(addr) = listener.local_addr() {
        eprintln!("deploy-agent dinleniyor: http://{addr}");
    }

    let app = Router::new()
        .route(&config.webhook_path, post(trigger_update))
        .with_state(state.clone());

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal(state, config.idle_exit))
        .await?;
    Ok(())
}
