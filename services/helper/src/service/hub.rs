use crate::service::hotspot_ics::{
    default_transaction_directory, ApplyRequest, HotspotIcsCoordinator, IcsBackend, LeaseRequest,
};
#[cfg(target_os = "windows")]
use crate::service::windows_ics::{secure_transaction_directory, WindowsIcsBackend};
use once_cell::sync::Lazy;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::VecDeque;
use std::convert::Infallible;
use std::fs::File;
use std::future::Future;
use std::io::{BufRead, Error, Read};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use std::{io, thread};
use warp::{Filter, Reply};

const LISTEN_PORT: u16 = 47890;

#[derive(Debug, Deserialize, Serialize, Clone)]
pub struct StartParams {
    pub path: String,
    pub arg: String,
}

fn sha256_file(path: &str) -> Result<String, Error> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = [0; 4096];

    loop {
        let bytes_read = file.read(&mut buffer)?;
        if bytes_read == 0 {
            break;
        }
        hasher.update(&buffer[..bytes_read]);
    }

    Ok(format!("{:x}", hasher.finalize()))
}

static LOGS: Lazy<Arc<Mutex<VecDeque<String>>>> =
    Lazy::new(|| Arc::new(Mutex::new(VecDeque::with_capacity(100))));
static PROCESS: Lazy<Arc<Mutex<Option<std::process::Child>>>> =
    Lazy::new(|| Arc::new(Mutex::new(None)));

fn start(start_params: StartParams, coordinator: &HotspotIcsCoordinator) -> impl Reply {
    if !cfg!(debug_assertions) {
        let sha256 = sha256_file(start_params.path.as_str()).unwrap_or("".to_string());
        let expected_hash = String::from(env!("TOKEN"));
        if sha256 != expected_hash {
            return format!("The SHA256 hash of the program requesting execution is: {}. The helper program only allows execution of applications with the SHA256 hash: {}.", sha256,  env!("TOKEN"),);
        }
    }
    let stop_error = stop(coordinator);
    if !stop_error.is_empty() {
        return stop_error;
    }
    let mut process = PROCESS.lock().unwrap();
    match Command::new(&start_params.path)
        .stderr(Stdio::piped())
        .arg(&start_params.arg)
        .spawn()
    {
        Ok(child) => {
            *process = Some(child);
            if let Some(ref mut child) = *process {
                let stderr = child.stderr.take().unwrap();
                let reader = io::BufReader::new(stderr);
                thread::spawn(move || {
                    for line in reader.lines() {
                        match line {
                            Ok(output) => {
                                log_message(output);
                            }
                            Err(_) => {
                                break;
                            }
                        }
                    }
                });
            }
            "".to_string()
        }
        Err(e) => {
            log_message(e.to_string());
            e.to_string()
        }
    }
}

fn stop(coordinator: &HotspotIcsCoordinator) -> String {
    let restore_response = coordinator.restore();
    if !restore_response.success {
        let error = restore_response
            .error
            .unwrap_or_else(|| "unknown ICS restore error".to_string());
        log_message(format!(
            "Refusing to stop the core before ICS restore succeeds: {error}"
        ));
        return format!("ICS restore failed before core stop: {error}");
    }
    let mut process = PROCESS.lock().unwrap();
    if let Some(mut child) = process.take() {
        let _ = child.kill();
        let _ = child.wait();
    }
    *process = None;
    "".to_string()
}

fn log_message(message: String) {
    let mut log_buffer = LOGS.lock().unwrap();
    if log_buffer.len() == 100 {
        log_buffer.pop_front();
    }
    log_buffer.push_back(format!("{}\n", message));
}

fn get_logs() -> impl Reply {
    let log_buffer = LOGS.lock().unwrap();
    let value = log_buffer
        .iter()
        .cloned()
        .collect::<Vec<String>>()
        .join("\n");
    warp::reply::with_header(value, "Content-Type", "text/plain")
}

#[cfg(not(all(feature = "windows-service", target_os = "windows")))]
pub async fn run_service() -> anyhow::Result<()> {
    run_service_with_shutdown(std::future::pending()).await
}

fn managed_core_pid() -> u32 {
    let mut process = PROCESS.lock().unwrap();
    let Some(child) = process.as_mut() else {
        return 0;
    };
    match child.try_wait() {
        Ok(None) => child.id(),
        _ => 0,
    }
}

pub async fn run_service_with_shutdown<F>(shutdown: F) -> anyhow::Result<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    let coordinator = create_coordinator()?;
    let startup_recovery = coordinator.recover_on_startup();
    if !startup_recovery.success {
        log_message(format!(
            "ICS startup recovery is pending: {}",
            startup_recovery.error.unwrap_or_default()
        ));
    }
    let watchdog_coordinator = coordinator.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(5));
        loop {
            interval.tick().await;
            let response = watchdog_coordinator.watchdog_tick();
            if !response.success {
                log_message(format!(
                    "ICS watchdog recovery is pending: {}",
                    response.error.unwrap_or_default()
                ));
            }
        }
    });

    let api_ping = warp::get()
        .and(warp::path("ping"))
        .and(warp::path::end())
        .map(|| env!("TOKEN"));

    let api_start = warp::post()
        .and(warp::path("start"))
        .and(warp::path::end())
        .and(warp::body::content_length_limit(64 * 1024))
        .and(warp::body::json())
        .and(with_coordinator(coordinator.clone()))
        .map(
            |start_params: StartParams, coordinator: Arc<HotspotIcsCoordinator>| {
                start(start_params, &coordinator)
            },
        );

    let api_stop = warp::post()
        .and(warp::path("stop"))
        .and(warp::path::end())
        .and(with_coordinator(coordinator.clone()))
        .map(|coordinator: Arc<HotspotIcsCoordinator>| stop(&coordinator));

    let api_logs = warp::get()
        .and(warp::path("logs"))
        .and(warp::path::end())
        .map(get_logs);

    let api_ics_apply = warp::post()
        .and(warp::path!("hotspot-ics" / "apply"))
        .and(warp::body::content_length_limit(1024))
        .and(warp::body::json())
        .and(with_coordinator(coordinator.clone()))
        .map(
            |request: ApplyRequest, coordinator: Arc<HotspotIcsCoordinator>| {
                warp::reply::json(&coordinator.apply(request, managed_core_pid()))
            },
        );

    let api_ics_heartbeat = warp::post()
        .and(warp::path!("hotspot-ics" / "heartbeat"))
        .and(warp::body::content_length_limit(1024))
        .and(warp::body::json())
        .and(with_coordinator(coordinator.clone()))
        .map(
            |request: LeaseRequest, coordinator: Arc<HotspotIcsCoordinator>| {
                warp::reply::json(&coordinator.heartbeat(request))
            },
        );

    let api_ics_restore = warp::post()
        .and(warp::path!("hotspot-ics" / "restore"))
        .and(with_coordinator(coordinator.clone()))
        .map(|coordinator: Arc<HotspotIcsCoordinator>| warp::reply::json(&coordinator.restore()));

    let api_ics_status = warp::get()
        .and(warp::path!("hotspot-ics" / "status"))
        .and(with_coordinator(coordinator.clone()))
        .map(|coordinator: Arc<HotspotIcsCoordinator>| warp::reply::json(&coordinator.status()));

    let routes = api_ping
        .or(api_start)
        .or(api_stop)
        .or(api_logs)
        .or(api_ics_apply)
        .or(api_ics_heartbeat)
        .or(api_ics_restore)
        .or(api_ics_status);
    let (_, server) =
        warp::serve(routes).bind_with_graceful_shutdown(([127, 0, 0, 1], LISTEN_PORT), shutdown);
    server.await;
    restore_until_success(&coordinator).await;
    stop_managed_core();

    Ok(())
}

async fn restore_until_success(coordinator: &HotspotIcsCoordinator) {
    loop {
        let restore_response = coordinator.restore();
        if restore_response.success {
            return;
        }
        log_message(format!(
            "ICS restore failed while stopping helper; retrying: {}",
            restore_response.error.unwrap_or_default()
        ));
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}

fn stop_managed_core() {
    let mut process = PROCESS.lock().unwrap();
    if let Some(mut child) = process.take() {
        let _ = child.kill();
        let _ = child.wait();
    }
}

fn with_coordinator(
    coordinator: Arc<HotspotIcsCoordinator>,
) -> impl Filter<Extract = (Arc<HotspotIcsCoordinator>,), Error = Infallible> + Clone {
    warp::any().map(move || coordinator.clone())
}

fn create_coordinator() -> anyhow::Result<Arc<HotspotIcsCoordinator>> {
    let install_dir = std::env::current_exe()?
        .parent()
        .map(PathBuf::from)
        .ok_or_else(|| anyhow::anyhow!("helper executable has no parent directory"))?;
    let backend: Arc<dyn IcsBackend> = create_backend()?;
    let transaction_directory = default_transaction_directory();
    #[cfg(target_os = "windows")]
    secure_transaction_directory(&transaction_directory)?;
    Ok(Arc::new(HotspotIcsCoordinator::new(
        backend,
        transaction_directory,
        install_dir,
    )?))
}

#[cfg(target_os = "windows")]
fn create_backend() -> anyhow::Result<Arc<dyn IcsBackend>> {
    Ok(Arc::new(WindowsIcsBackend::new()?))
}

#[cfg(not(target_os = "windows"))]
fn create_backend() -> anyhow::Result<Arc<dyn IcsBackend>> {
    anyhow::bail!("Windows ICS is only available on Windows")
}
