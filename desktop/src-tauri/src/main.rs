// Hide the console window on Windows release builds — devs still get one in dev.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

//! Fineshyt desktop shell — Phase C4 (in progress).
//!
//! All three runtime services run **natively** as child processes of this
//! Tauri shell — no Docker:
//!   - **Orchestrator** = native Elixir release (C2).
//!   - **Vision LLM** = native `llama-server` from llama.cpp (C5).
//!   - **AI worker** = native PyApp launcher (C4) — a tiny Rust binary that
//!     bootstraps a Python venv + the FastAPI worker on first run.
//! Since C3 the database is a native SQLite file; Postgres + pgvector are
//! gone.
//!
//! Boot sequence:
//!
//!   1. Spawn the PyApp ai_worker launcher; spawn `llama-server` (both
//!      bind their own ports; they initialise in parallel).
//!   2. TCP-poll both ports until each is listening, failing early if the
//!      process dies. First launch of the ai_worker pip-installs deps into
//!      a per-user venv; first launch of llama-server downloads the vision
//!      GGUFs (~6 GB) *before* it opens its port.
//!   3. Resolve the Phoenix release binary via Tauri's resource path
//!      manager (dev: project layout, bundled: `<App>/Contents/Resources/
//!      phoenix/bin/server`). Fail fast with a "run `make release` first"
//!      message if missing in dev.
//!   4. Ensure SECRET_KEY_BASE: read from `.env` (dev) or
//!      `<app_data_dir>/secret_key_base` (bundled), generating on first
//!      run if missing. Assemble the env block.
//!   5. Run `bin/migrate` (one-shot, idempotent).
//!   6. Spawn `bin/server` as a tracked child process. Stash all `Child`
//!      handles in Tauri managed state so cleanup can find them.
//!   7. TCP-poll 127.0.0.1:4000 until Phoenix is listening.
//!   8. Set `ready` in the startup state; the splash JS sees it and
//!      redirects via `window.location.href` — Rust doesn't navigate.
//!
//! Shutdown sequence on window close or app quit: kill each tracked child
//! (orchestrator, llama-server, ai_worker) and wait for it to exit.
//! Erlang's signal handler does a graceful BEAM shutdown; the PyApp
//! launcher tree is just Python so SIGKILL is fine.

use std::fs::File;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use tauri::{AppHandle, Emitter, Manager};

const PHOENIX_HOST: &str = "127.0.0.1";
const PHOENIX_PORT: u16 = 4000;

/// llama-server (Phase C5) prefers the Ollama-default port. If something
/// already has it (usually Ollama itself, which autostarts) we pick another;
/// see `pick_port`.
const LLAMA_HOST: &str = "127.0.0.1";
const LLAMA_PORT: u16 = 11434;

/// Native ai_worker (Phase C4) — a PyApp launcher built by
/// `make ai-worker-launcher`. It bootstraps a per-user Python venv +
/// FastAPI on first run, then binds this port.
const AI_WORKER_HOST: &str = "127.0.0.1";
const AI_WORKER_PORT: u16 = 8000;
/// Path of the launcher INSIDE a bundled `.app` (relative to
/// `Resources/`). In dev (`cargo run`) Tauri's path manager points
/// resource_dir() at the project's `runtime/` layout so the same
/// relative path resolves either way. See `tauri.conf.json`'s
/// `bundle.resources` for the source-side mapping.
#[cfg(target_os = "windows")]
const AI_WORKER_LAUNCHER_BUNDLED: &str = "bin/fineshyt-ai-worker.exe";
#[cfg(not(target_os = "windows"))]
const AI_WORKER_LAUNCHER_BUNDLED: &str = "bin/fineshyt-ai-worker";

const PHOENIX_TIMEOUT: Duration = Duration::from_secs(180);
/// Cap on the ai_worker's first launch: PyApp downloads Python + pip-installs
/// ~1 GB of deps before uvicorn binds. Generous because `wait_until_listening`
/// already fails immediately if the process dies.
const AI_WORKER_TIMEOUT: Duration = Duration::from_secs(60 * 60);
/// llama-server gets no overall cap, since ~6 GB can take hours on a slow
/// line. Give up only when the download hasn't grown for this long.
const LLAMA_STALL_TIMEOUT: Duration = Duration::from_secs(10 * 60);
const POLL_INTERVAL: Duration = Duration::from_millis(500);
const WATCH_INTERVAL: Duration = Duration::from_secs(1);
/// Crashes further back than this say nothing about the next one.
const CRASH_MEMORY: Duration = Duration::from_secs(30 * 60);
const MAX_SERVER_CRASHES: usize = 3;

/// Written by the app's Settings page, read here.
const SETTINGS_FILE: &str = "settings.json";
/// Written here, read by the app.
const HARDWARE_FILE: &str = "hardware.json";

/// Path of the release binary INSIDE a bundled `.app` (relative to
/// `Resources/`). The whole release tree (~46 MB) ships under `phoenix/`
/// via `tauri.conf.json`'s `bundle.resources` glob. Built by `make
/// release` (which boils down to `MIX_ENV=prod mix release`).
// Phoenix's release-overlay generates both POSIX shell scripts and Windows
// .bat variants. Point at whichever one the current OS knows how to spawn.
#[cfg(target_os = "windows")]
const RELEASE_BIN_BUNDLED: &str = "phoenix/bin/server.bat";
#[cfg(target_os = "windows")]
const RELEASE_MIGRATE_BUNDLED: &str = "phoenix/bin/migrate.bat";
#[cfg(not(target_os = "windows"))]
const RELEASE_BIN_BUNDLED: &str = "phoenix/bin/server";
#[cfg(not(target_os = "windows"))]
const RELEASE_MIGRATE_BUNDLED: &str = "phoenix/bin/migrate";

/// Vision model the shell loads on launch. ggml-org's HuggingFace
/// collection of multimodal GGUFs is the blessed source — llama-server's
/// `-hf` flag auto-fetches both the main model and the mmproj file.
/// Override at build time via env if you want a smaller/larger model.
const LLAMA_MODEL_HF: &str = "ggml-org/Qwen2.5-Omni-7B-GGUF";

/// Path of the `llama-server` binary INSIDE a bundled `.app` / `.msi` /
/// `.AppImage`, relative to the platform's resource root (computed by
/// `resolve_resource`). When this exists we use it; otherwise we fall
/// back to brew probing (macOS dev) or a PATH lookup. Phase 2 of the
/// distribution work — bundling here removes the `brew install llama.cpp`
/// prereq for Mac users AND is the only way to ship to Windows where no
/// such package manager exists by default.
#[cfg(target_os = "windows")]
const LLAMA_SERVER_BUNDLED: &str = "bin/llama/llama-server.exe";
#[cfg(not(target_os = "windows"))]
const LLAMA_SERVER_BUNDLED: &str = "bin/llama/llama-server";

const REOPEN_HELP: &str = "Close Fineshyt and open it again. If this keeps happening, \
    copy the error report and email it to dmtorcode@tutanota.com.";
const REINSTALL_HELP: &str = "Reinstall Fineshyt. If this keeps happening, copy the error \
    report and email it to dmtorcode@tutanota.com.";
const DATA_HELP: &str = "Check that your disk isn't full, then open Fineshyt again. If this \
    keeps happening, copy the error report and email it to dmtorcode@tutanota.com.";

/// Tauri-managed state: child processes we own and need to clean up on
/// quit. None until we successfully spawn each one.
struct OrchestratorChild(Mutex<Option<Child>>);
struct LlamaServerChild(Mutex<Option<Child>>);
/// What llama-server was last started on.
struct LlamaDevice(Mutex<Device>);
/// This computer's GPUs, or why we couldn't tell.
struct GpuList(Mutex<Result<Vec<Card>, String>>);
/// The choices the services were last started with.
struct CurrentSettings(Mutex<Settings>);
struct AiWorkerChild(Mutex<Option<Child>>);

/// Set when the app is closing, so nothing gets started after `shutdown`.
struct Closing(AtomicBool);

/// Held for the life of the process; the OS drops the lock even on a crash.
struct InstanceLock(Mutex<Option<File>>);

/// Last-known startup state, queryable by the splash. Solves the race where
/// Rust emits `services-failed` or `startup-phase` *before* the JS listener
/// is registered — Tauri's `emit` is fire-and-forget, so without this, the
/// fastest failure paths (e.g. llama-server not found) drop the event on
/// the floor and the splash spins forever.
/// What the error screen shows. `title` and `help` are for the person using
/// the app; `report` is what they copy and send when that isn't enough.
#[derive(Clone, serde::Serialize)]
struct Failure {
    title: String,
    help: String,
    summary: String,
    report: String,
}

#[derive(Default, Clone, serde::Serialize)]
struct StartupState {
    phase_label: Option<String>,
    phase_detail: Option<String>,
    failure: Option<Failure>,
    ready: bool,
}

struct StartupStateLock(Mutex<StartupState>);

/// The bundled page; its address differs between systems.
struct SplashUrl(Mutex<Option<tauri::Url>>);

#[tauri::command]
fn get_startup_state(state: tauri::State<'_, StartupStateLock>) -> StartupState {
    state.0.lock().unwrap().clone()
}

/// Show the logs folder in Explorer / Finder / the file manager.
#[tauri::command]
fn open_logs(app: AppHandle) -> Result<(), String> {
    let dir = app.path().app_log_dir().map_err(|e| e.to_string())?;
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    #[cfg(target_os = "windows")]
    let opener = "explorer.exe";
    #[cfg(target_os = "macos")]
    let opener = "/usr/bin/open";
    #[cfg(target_os = "linux")]
    let opener = "xdg-open";
    Command::new(opener).arg(dir).spawn().map(drop).map_err(|e| e.to_string())
}

fn main() {
    tauri::Builder::default()
        .manage(OrchestratorChild(Mutex::new(None)))
        .manage(LlamaServerChild(Mutex::new(None)))
        .manage(LlamaDevice(Mutex::new(Device::Default)))
        .manage(GpuList(Mutex::new(Ok(vec![]))))
        .manage(CurrentSettings(Mutex::new(Settings::default())))
        .manage(AiWorkerChild(Mutex::new(None)))
        .manage(Closing(AtomicBool::new(false)))
        .manage(InstanceLock(Mutex::new(None)))
        .manage(SplashUrl(Mutex::new(None)))
        .manage(StartupStateLock(Mutex::new(StartupState::default())))
        .invoke_handler(tauri::generate_handler![get_startup_state, open_logs])
        .setup(|app| {
            let app_handle = app.handle().clone();
            *app.state::<SplashUrl>().0.lock().unwrap() =
                app.get_webview_window("main").and_then(|w| w.url().ok());
            std::thread::spawn(move || run_startup_pipeline(&app_handle));
            Ok(())
        })
        .on_window_event(|window, event| {
            if matches!(event, tauri::WindowEvent::CloseRequested { .. }) {
                shutdown(window.app_handle());
            }
        })
        .build(tauri::generate_context!())
        .expect("fineshyt-desktop: failed to launch tauri app")
        .run(|app, event| {
            // macOS Cmd+Q quits without a CloseRequested, so without this
            // every service would outlive the app.
            if matches!(event, tauri::RunEvent::Exit) {
                shutdown(app);
            }
        });
}

fn run_startup_pipeline(app: &AppHandle) {
    eprintln!("[fineshyt-desktop] startup: resolving repo root");
    let repo = match repo_root() {
        Ok(p) => p,
        Err(e) => {
            emit_failure(app, "Fineshyt couldn't start", REOPEN_HELP, &e);
            return;
        }
    };

    if let Err(e) = preflight(app) {
        emit_failure(app, "Fineshyt can't start yet", &e, "");
        return;
    }
    let ports = match pick_port(AI_WORKER_PORT)
        .and_then(|ai_worker| Ok(Ports { ai_worker, llama: pick_port(LLAMA_PORT)? }))
    {
        Ok(p) => p,
        Err(e) => {
            emit_failure(app, "Fineshyt couldn't start", REOPEN_HELP, &format!("No free local port: {e}"));
            return;
        }
    };

    if let Some(settings) = read_settings(app) {
        *app.state::<CurrentSettings>().0.lock().unwrap() = settings;
    }

    let first_run_ai = is_first_launch_ai_worker();
    let first_run_llama = is_first_launch_llama(app);

    // No `make compose-init` step here: the bundled app has no Makefile,
    // and the desktop path doesn't use docker-compose anyway. The maintainer
    // can still run `make compose-init` manually in dev for the compose
    // path. SECRET_KEY_BASE is handled below in `ensure_secret_key_base`.

    emit_phase(
        app,
        "Starting AI worker",
        if first_run_ai {
            "First launch — installing Python dependencies (~1 GB, 2–5 min). \
             No progress bar yet, just patience."
        } else {
            "Loading the Python environment."
        },
    );
    eprintln!("[fineshyt-desktop] startup: spawning ai_worker (PyApp launcher)");
    match spawn_ai_worker(app, &repo, ports) {
        Ok(child) => keep_child(app, &app.state::<AiWorkerChild>().0, child),
        Err(e) => {
            emit_failure(app, "The photo analysis service couldn't start", REOPEN_HELP, &e);
            return;
        }
    }

    emit_phase(
        app,
        "Starting vision LLM",
        if first_run_llama {
            "First launch — downloading the Qwen2.5-Omni-7B model (~6 GB, \
             10+ min on a fast connection). It runs entirely on your machine."
        } else {
            "Loading the vision model."
        },
    );
    eprintln!("[fineshyt-desktop] startup: spawning llama-server (vision LLM)");
    if let Err(e) = start_llama_server(app, &repo, ports.llama, pick_device(app)) {
        emit_failure(app, "The vision model couldn't start", REOPEN_HELP, &e);
        return;
    }

    // ai_worker and llama-server initialise in parallel — both children are
    // already spawned. Wait sequentially for each port; total wall time is
    // max(ai_worker_ready, llama_ready), not the sum.
    eprintln!(
        "[fineshyt-desktop] startup: waiting for ai_worker on {AI_WORKER_HOST}:{} \
         (first launch pip-installs ~1 GB of deps into a per-user venv)",
        ports.ai_worker
    );
    let ai_worker = app.state::<AiWorkerChild>();
    let llama = app.state::<LlamaServerChild>();
    let result = wait_until_listening(&ai_worker.0, "ai_worker", ports.ai_worker, |elapsed| {
        check_llama_or_use_cpu(app, &repo, ports.llama)?;
        if first_run_ai {
            emit_phase(
                app,
                "Installing AI worker",
                &format!(
                    "First launch — installing Python dependencies (~1 GB).{}",
                    if first_run_llama { download_note(app) } else { String::new() }
                ),
            );
        }
        within(elapsed, AI_WORKER_TIMEOUT)
    });
    if let Err(e) = result {
        // Both services are watched here, so name the one that failed.
        let title = if check_alive(&llama.0, "llama-server").is_err() {
            "The vision model couldn't start"
        } else {
            "The photo analysis service couldn't start"
        };
        emit_failure(app, title, REOPEN_HELP, &e);
        return;
    }

    eprintln!(
        "[fineshyt-desktop] startup: waiting for llama-server on {LLAMA_HOST}:{} \
         (first launch downloads ~6 GB)",
        ports.llama
    );
    let mut last_size = 0;
    let mut last_growth = Instant::now();
    let mut on_tick = |_| {
        let size = llama_cache_dir(app).map(|d| dir_size(&d)).unwrap_or(0);
        if size != last_size {
            last_size = size;
            last_growth = Instant::now();
        }
        if first_run_llama {
            emit_phase(
                app,
                "Downloading vision model",
                &format!("One-time download, runs entirely on your machine.{}", download_note(app)),
            );
        }
        within(last_growth.elapsed(), LLAMA_STALL_TIMEOUT)
            .map_err(|_| "The model download has stalled. Check the connection and re-launch.".into())
    };
    let mut result = wait_until_listening(&llama.0, "llama-server", ports.llama, &mut on_tick);
    if result.is_err() && check_alive(&llama.0, "llama-server").is_err() {
        result = check_llama_or_use_cpu(app, &repo, ports.llama).and_then(|()| {
            wait_until_listening(&llama.0, "llama-server", ports.llama, &mut on_tick)
        });
    }
    if let Err(e) = result {
        emit_failure(app, "The vision model couldn't start", REOPEN_HELP, &e);
        return;
    }

    eprintln!("[fineshyt-desktop] startup: locating release binary");
    let release_bin = match resolve_resource(app, RELEASE_BIN_BUNDLED) {
        Ok(p) => p,
        Err(e) => {
            emit_failure(app, "Some of Fineshyt's files are missing", REINSTALL_HELP, &e);
            return;
        }
    };
    if !release_bin.is_file() {
        emit_failure(app, "Some of Fineshyt's files are missing", REINSTALL_HELP, &format!("Not found: {} (in development, run `make release`)", release_bin.display()));
        return;
    }

    eprintln!("[fineshyt-desktop] startup: ensuring SECRET_KEY_BASE");
    let secret = match ensure_secret_key_base(app, &repo) {
        Ok(s) => s,
        Err(e) => {
            emit_failure(app, "Fineshyt couldn't open its data folder", DATA_HELP, &e);
            return;
        }
    };

    let env = match release_env(app, &repo, &secret, ports) {
        Ok(env) => env,
        Err(e) => {
            emit_failure(app, "Fineshyt couldn't open its data folder", DATA_HELP, &e);
            return;
        }
    };

    eprintln!("[fineshyt-desktop] startup: running orchestrator migrations");
    if let Err(e) = run_migrate(app, &repo, &env) {
        emit_failure(app, "Fineshyt couldn't prepare its photo library", DATA_HELP, &e);
        return;
    }

    emit_phase(app, "Starting Phoenix", "Warming up the archive UI.");
    eprintln!("[fineshyt-desktop] startup: spawning native orchestrator release");
    let child = match spawn_orchestrator(app, &repo, &env) {
        Ok(c) => c,
        Err(e) => {
            emit_failure(app, "The Fineshyt server couldn't start", REOPEN_HELP, &e);
            return;
        }
    };

    keep_child(app, &app.state::<OrchestratorChild>().0, child);

    eprintln!(
        "[fineshyt-desktop] startup: waiting for Phoenix on {PHOENIX_HOST}:{PHOENIX_PORT}"
    );
    let orchestrator = app.state::<OrchestratorChild>();
    let result = wait_until_listening(&orchestrator.0, "orchestrator", PHOENIX_PORT, |elapsed| {
        within(elapsed, PHOENIX_TIMEOUT)
    });
    if let Err(e) = result {
        emit_failure(app, "The Fineshyt server couldn't start", REOPEN_HELP, &e);
        return;
    }

    eprintln!("[fineshyt-desktop] startup: Phoenix is up; telling the splash to navigate.");
    app.state::<StartupStateLock>().0.lock().unwrap().ready = true;

    watch_services(app, &repo, ports, &env);
}

/// Restart services that stop while the app is open. Photos wait for them, so
/// an import carries on by itself. Returns when the app closes.
fn watch_services(app: &AppHandle, repo: &Path, ports: Ports, env: &[(&'static str, String)]) {
    let orchestrator = app.state::<OrchestratorChild>();
    let ai_worker = app.state::<AiWorkerChild>();
    let llama = app.state::<LlamaServerChild>();
    let services = [
        ("orchestrator", &orchestrator.0),
        ("ai_worker", &ai_worker.0),
        ("llama-server", &llama.0),
    ];
    let mut crashes: [Crashes; 3] = Default::default();

    while !app.state::<Closing>().0.load(Ordering::SeqCst) {
        std::thread::sleep(WATCH_INTERVAL);
        if apply_new_settings(app, repo, ports) {
            // A new choice gets a fresh chance.
            crashes[2] = Crashes::default();
        }
        for ((name, slot), crashes) in services.iter().zip(&mut crashes) {
            let restart_now = match check_alive(slot, name) {
                Ok(()) => continue,
                Err(e) => crashes.restart_due(Instant::now(), || {
                    eprintln!("[fineshyt-desktop] {e}");
                    // Starting over replaces the log, which says what happened.
                    keep_crash_log(app, name);
                }),
            };
            if app.state::<Closing>().0.load(Ordering::SeqCst) {
                return;
            }
            if *name == "orchestrator" && crashes.times.len() > MAX_SERVER_CRASHES {
                // There's no app without it, so say so instead of trying forever.
                let detail = "The Fineshyt server keeps stopping.";
                emit_failure(app, "Fineshyt stopped working", REOPEN_HELP, detail);
                show_splash(app);
                return;
            }
            if !restart_now {
                continue;
            }
            eprintln!("[fineshyt-desktop] restarting {name}");
            let result = match *name {
                "orchestrator" => {
                    spawn_orchestrator(app, repo, env).map(|c| keep_child(app, slot, c))
                }
                "ai_worker" => spawn_ai_worker(app, repo, ports).map(|c| keep_child(app, slot, c)),
                _ => {
                    // Once can be bad luck. Twice on the GPU, and the CPU is
                    // slower but will get there.
                    let device = app.state::<LlamaDevice>().0.lock().unwrap().clone();
                    let device = match device {
                        Device::Gpu(_) if crashes.times.len() > 1 => Device::Cpu,
                        device => device,
                    };
                    start_llama_server(app, repo, ports.llama, device)
                }
            };
            crashes.restarted();
            if let Err(e) = result {
                eprintln!("[fineshyt-desktop] {e}");
            }
        }
    }
}

/// Restart what a change on the Settings page affects. True if there was one.
fn apply_new_settings(app: &AppHandle, repo: &Path, ports: Ports) -> bool {
    let current = app.state::<CurrentSettings>();
    let Some(new) = read_settings(app) else { return false };
    let old = std::mem::replace(&mut *current.0.lock().unwrap(), new.clone());
    if new == old {
        return false;
    }
    eprintln!("[fineshyt-desktop] settings changed: {new:?}");
    let llama = app.state::<LlamaServerChild>();
    let ai_worker = app.state::<AiWorkerChild>();
    let stop = |slot: &Mutex<Option<Child>>| {
        let child = slot.lock().unwrap().take();
        child.map(kill_tree);
    };
    // Anything that fails to start here is picked up as a crash.
    stop(&llama.0);
    let mut results = vec![];
    if new.effort != old.effort {
        stop(&ai_worker.0);
        results.push(spawn_ai_worker(app, repo, ports).map(|c| keep_child(app, &ai_worker.0, c)));
    }
    results.push(start_llama_server(app, repo, ports.llama, pick_device(app)));
    for e in results.into_iter().filter_map(Result::err) {
        eprintln!("[fineshyt-desktop] {e}");
    }
    true
}

/// One service's recent crashes, and when it may next be restarted.
#[derive(Default)]
struct Crashes {
    times: Vec<Instant>,
    /// Set from noticing a crash until restarting.
    restart_at: Option<Instant>,
}

impl Crashes {
    /// Call while the service is down. Runs `on_crash` once per crash.
    fn restart_due(&mut self, now: Instant, on_crash: impl FnOnce()) -> bool {
        if self.restart_at.is_none() {
            on_crash();
            self.times.retain(|t| now.duration_since(*t) < CRASH_MEMORY);
            self.times.push(now);
            // Right away, then slower, so a service that can't run doesn't
            // keep the computer busy.
            let wait = match self.times.len() {
                1 => 0,
                2 => 10,
                3 => 60,
                _ => 300,
            };
            self.restart_at = Some(now + Duration::from_secs(wait));
        }
        self.restart_at.is_some_and(|at| now >= at)
    }

    fn restarted(&mut self) {
        self.restart_at = None;
    }
}

/// Track a service so `shutdown` can stop it, even if the app began closing
/// while it was starting.
fn keep_child(app: &AppHandle, slot: &Mutex<Option<Child>>, child: Child) {
    *slot.lock().unwrap() = Some(child);
    if app.state::<Closing>().0.load(Ordering::SeqCst) {
        if let Some(child) = slot.lock().unwrap().take() {
            kill_tree(child);
        }
    }
}

fn keep_crash_log(app: &AppHandle, name: &str) {
    if let Some(log) = log_path(app, name) {
        let _ = std::fs::copy(&log, log.with_file_name(format!("{name}-crash.log")));
    }
}

/// Go back to the page the window opened with, which shows any failure.
fn show_splash(app: &AppHandle) {
    let url = app.state::<SplashUrl>().0.lock().unwrap().clone();
    if let (Some(window), Some(url)) = (app.get_webview_window("main"), url) {
        if let Err(e) = window.navigate(url) {
            eprintln!("[fineshyt-desktop] couldn't show the error screen: {e}");
        }
    }
}

/// Ports for the services nobody but us talks to, so they can move freely.
#[derive(Clone, Copy)]
struct Ports {
    ai_worker: u16,
    llama: u16,
}

/// Problems worth naming before spawning anything.
fn preflight(app: &AppHandle) -> Result<(), String> {
    // A second copy would run a second set of services on the same database.
    // Phoenix's port can't catch that during a long first-launch download.
    let data_dir = app
        .path()
        .app_data_dir()
        .map_err(|e| format!("couldn't resolve app_data_dir: {e}"))?;
    std::fs::create_dir_all(&data_dir)
        .map_err(|e| format!("couldn't create {}: {e}", data_dir.display()))?;
    let lock_path = data_dir.join("instance.lock");
    let lock = File::create(&lock_path)
        .map_err(|e| format!("couldn't create {}: {e}", lock_path.display()))?;
    if matches!(lock.try_lock(), Err(std::fs::TryLockError::WouldBlock)) {
        return Err("Fineshyt is already running in another window. Close this one.".into());
    }
    *app.state::<InstanceLock>().0.lock().unwrap() = Some(lock);

    #[cfg(target_os = "windows")]
    {
        // The Erlang, llama.cpp and torch binaries all link against these,
        // and a clean Windows install doesn't have them.
        let system32 = system32();
        let missing: Vec<_> = ["vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll"]
            .into_iter()
            .filter(|dll| !system32.join(dll).is_file())
            .collect();
        if !missing.is_empty() {
            return Err(format!(
                "Windows is missing the Microsoft Visual C++ runtime ({}).\n\n\
                 Install it from https://aka.ms/vs/17/release/vc_redist.x64.exe \
                 and re-launch Fineshyt.",
                missing.join(", ")
            ));
        }
    }

    if !port_is_free(PHOENIX_PORT) {
        #[cfg(target_os = "windows")]
        let hint = format!(
            "Look for a leftover erl.exe in Task Manager, or find the owner with:\n  \
             netstat -ano | findstr :{PHOENIX_PORT}"
        );
        #[cfg(not(target_os = "windows"))]
        let hint = format!("Find what's using it with:\n  lsof -nP -iTCP:{PHOENIX_PORT}");
        return Err(format!(
            "Port {PHOENIX_PORT} is already in use, and Fineshyt needs it. Another \
             program or a leftover Fineshyt process has it.\n\n{hint}"
        ));
    }
    Ok(())
}

/// Connect *and* bind: a bind to 127.0.0.1 can succeed while another process
/// listens on 0.0.0.0, and a connect alone misses reserved ports.
fn port_is_free(port: u16) -> bool {
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
    TcpStream::connect_timeout(&addr, Duration::from_millis(200)).is_err()
        && TcpListener::bind(addr).is_ok()
}

/// `preferred` if it's free, otherwise whatever the OS hands out.
fn pick_port(preferred: u16) -> Result<u16, String> {
    if port_is_free(preferred) {
        return Ok(preferred);
    }
    TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .map_err(|e| e.to_string())
}

#[cfg(target_os = "windows")]
fn system32() -> PathBuf {
    std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("C:\\Windows"))
        .join("System32")
}

/// `Command` for a background service: on Windows, without the console window
/// a GUI app's console children otherwise each pop up.
fn quiet_command(program: &Path) -> Command {
    #[allow(unused_mut)]
    let mut cmd = Command::new(program);
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

/// `quiet_command` for the AI services, which can keep every core busy for
/// hours: whatever else the person is doing goes first. Their own child
/// processes inherit this.
fn background_command(program: &Path, effort: Effort) -> Command {
    #[allow(unused_mut)]
    let mut cmd = quiet_command(program);
    let _ = effort;
    #[cfg(target_os = "windows")]
    if effort != Effort::Full {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        const BELOW_NORMAL_PRIORITY_CLASS: u32 = 0x0000_4000;
        // Replaces the flags set by `quiet_command`.
        cmd.creation_flags(CREATE_NO_WINDOW | BELOW_NORMAL_PRIORITY_CLASS);
    }
    cmd
}

/// Choices from the app's Settings page, which writes them to a file.
#[derive(Clone, Debug, PartialEq, serde::Deserialize)]
#[serde(default)]
struct Settings {
    /// `auto`, `cpu`, or the name of a graphics card.
    run_on: String,
    effort: Effort,
    /// Only there so that saving the same choices again is a change.
    saved_at: u64,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { run_on: "auto".into(), effort: Effort::Balanced, saved_at: 0 }
    }
}

/// How much of the processor the AI services may take.
#[derive(Clone, Copy, Debug, PartialEq, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
enum Effort {
    Light,
    Balanced,
    Full,
}

impl Effort {
    /// Threads for the vision model, given how many the computer has. Most PCs
    /// count each core twice, so half is already every real core.
    fn llama_threads(self, all: usize) -> usize {
        match self {
            Effort::Light => all / 4,
            Effort::Balanced => (all / 2).saturating_sub(2),
            Effort::Full => all / 2,
        }
        .max(2)
    }

    /// Threads for PyTorch, which works on two photos at once.
    fn torch_threads(self, all: usize) -> usize {
        match self {
            Effort::Light => 1,
            Effort::Balanced => all / 8,
            Effort::Full => all / 4,
        }
        .max(1)
    }
}

fn all_threads() -> usize {
    std::thread::available_parallelism().map_or(4, |n| n.get())
}

/// None if there's no file yet, or it can't be read.
fn read_settings(app: &AppHandle) -> Option<Settings> {
    let text = std::fs::read(shared_file(app, SETTINGS_FILE).ok()?).ok()?;
    serde_json::from_slice(&text).ok()
}

/// Service logs. Dev inherits the terminal; an installed app has none, so
/// each service gets a file, overwritten per launch.
fn log_path(app: &AppHandle, name: &str) -> Option<PathBuf> {
    if cfg!(debug_assertions) {
        return None;
    }
    let dir = app.path().app_log_dir().ok()?;
    std::fs::create_dir_all(&dir).ok()?;
    Some(dir.join(format!("{name}.log")))
}

fn attach_logs(app: &AppHandle, cmd: &mut Command, name: &str) {
    cmd.stdin(Stdio::null());
    let files = log_path(app, name)
        .and_then(|p| File::create(p).ok())
        .and_then(|f| Some((f.try_clone().ok()?, f)));
    match files {
        Some((out, err)) => cmd.stdout(out).stderr(err),
        None => cmd.stdout(Stdio::inherit()).stderr(Stdio::inherit()),
    };
}

fn repo_root() -> Result<PathBuf, String> {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    manifest_dir
        .parent()
        .and_then(|p| p.parent())
        .map(|p| p.to_path_buf())
        .ok_or_else(|| {
            format!(
                "CARGO_MANIFEST_DIR ({}) has no parent twice over",
                manifest_dir.display()
            )
        })
}

/// Resolve a bundled resource path.
///
/// We don't go through `app.path().resource_dir()` because Tauri's path
/// resolver returns "unknown path" when queried from a setup-spawned thread
/// in some launch contexts (running the inner binary directly, vs being
/// launched via `open`/NSWorkspace). Computing the resource directory from
/// `current_exe()` directly is the same calculation Tauri does internally
/// for bundled .app/.exe layouts, and works deterministically regardless of
/// how the binary was started.
///
/// Bundle layouts differ per platform:
///
///   * **macOS** — `<App>.app/Contents/MacOS/<binary>` with resources at
///     `<App>.app/Contents/Resources/`. Detect via the `MacOS`/`Contents`
///     parent pair.
///   * **Windows** — `<install>\<binary>.exe` with resources in
///     `<install>\resources\` (Tauri's WiX/NSIS layout). Detect via the
///     `.exe` suffix on `current_exe`; the `resources` folder sits next
///     to the binary.
///   * **Linux** — both .deb and .AppImage put the binary in `usr/bin/` and
///     resources in `usr/lib/<productName>/`.
///
/// In dev (`cargo run`) the binary lives at `target/debug/` and we fall
/// through to the repo's `desktop/runtime/` layout — the same paths
/// tauri.conf.json's `bundle.resources` points at.
fn resolve_resource(app: &AppHandle, rel: &str) -> Result<PathBuf, String> {
    let exe = std::env::current_exe()
        .map_err(|e| format!("current_exe failed: {e}"))?;

    // (macOS) Bundle layout: detect via the Contents/MacOS pair.
    let macos_bundle = exe
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        == Some("MacOS")
        && exe
            .parent()
            .and_then(|p| p.parent())
            .and_then(|p| p.file_name())
            .and_then(|n| n.to_str())
            == Some("Contents");

    if macos_bundle {
        let resources = exe
            .parent()
            .and_then(|p| p.parent())
            .map(|p| p.join("Resources"))
            .ok_or_else(|| "couldn't derive Resources from current_exe".to_string())?;
        return Ok(resources.join(rel));
    }

    // (Windows / Linux bundle) The exact layout depends on which Tauri
    // bundler was used. WiX (`.msi`) puts resources directly next to the
    // .exe — so `bin/llama/llama-server.exe` ends up at `<install>\bin\
    // llama\llama-server.exe`. NSIS (`.exe`) sometimes uses a `resources\`
    // subfolder. .deb and .AppImage use `usr/lib/<productName>/`. Probe in
    // priority order: actual file existence at each candidate root.
    if let Some(parent) = exe.parent() {
        let candidates = [
            parent.join(rel),                                  // flat (WiX)
            parent.join("resources").join(rel),                // NSIS subfolder
            parent.join("../lib").join(&app.package_info().name).join(rel), // .deb / AppImage
            parent.join("..").join("Resources").join(rel),     // legacy macOS-ish
        ];
        for candidate in candidates {
            if candidate.exists() {
                return Ok(candidate);
            }
        }
    }

    // Dev fallback: tauri.conf.json's `bundle.resources` source paths are
    // relative to desktop/src-tauri/ — `../runtime/...`. From the repo root
    // that's `desktop/runtime/...`. We map the dest (`bin/...`,
    // `phoenix/...`) back to the source layout so a single resolve call
    // works in both modes.
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let runtime = manifest_dir
        .parent()
        .map(|p| p.join("runtime"))
        .ok_or_else(|| "CARGO_MANIFEST_DIR has no parent".to_string())?;
    Ok(runtime.join(rel))
}

/// Spawn the PyApp ai_worker launcher (Phase C4 — replaces the previous
/// Docker container). The launcher is a ~3 MB Rust binary that on first
/// run pip-installs the FastAPI worker + its deps into a per-user venv
/// (`~/Library/Application Support/pyapp/ai-worker/<hash>/<ver>/`); on
/// subsequent runs it just re-execs the existing venv's Python entry.
///
/// The launcher binary is shipped as a Tauri bundle resource — `app.path()
/// .resource_dir()` works in both dev (resolves to the project layout)
/// and bundled (`<App>/Contents/Resources/`).
fn spawn_ai_worker(app: &AppHandle, repo: &Path, ports: Ports) -> Result<Child, String> {
    let launcher = resolve_resource(app, AI_WORKER_LAUNCHER_BUNDLED)?;
    if !launcher.is_file() {
        return Err(format!(
            "PyApp launcher not built. Expected: {}\n\n\
             Build it once with `make ai-worker-launcher` from the repo \
             root — uses uv + cargo, takes ~1 min.",
            launcher.display()
        ));
    }

    let (uploads_dir, _db_path) = data_paths(app, repo)?;

    let effort = app.state::<CurrentSettings>().0.lock().unwrap().effort;
    let mut cmd = background_command(&launcher, effort);
    // For PyTorch, which otherwise takes every core for each of the two photos
    // it works on, on top of what the vision model uses.
    cmd.env("OMP_NUM_THREADS", effort.torch_threads(all_threads()).to_string());
    cmd.env("AI_WORKER_HOST", AI_WORKER_HOST);
    cmd.env("AI_WORKER_PORT", ports.ai_worker.to_string());
    cmd.env("STATIC_UPLOADS_DIR", &uploads_dir);
    cmd.env("LLM_BASE_URL", format!("http://{LLAMA_HOST}:{}/v1/", ports.llama));
    // Windows Python writes redirected output as cp1252, which can't encode
    // the arrows and dashes in our log lines.
    cmd.env("PYTHONUTF8", "1");
    cmd.env("PYTHONUNBUFFERED", "1");
    attach_logs(app, &mut cmd, "ai_worker");

    cmd.spawn().map_err(|e| {
        format!(
            "couldn't spawn {}: {e}",
            launcher.display()
        )
    })
}

/// Spawn `llama-server` (from `brew install llama.cpp`) with the bundled
/// vision model. Flags:
///   --no-jinja  required for multimodal — the default Jinja chat
///               template doesn't insert image markers, which causes
///               a "bitmaps vs markers" tokenize error on first
///               vision request.
///   -c 8192     larger context window so instructor's retry-with-error
///               cycle fits when the LLM produces a malformed first reply.
///   -hf <repo>  auto-downloads both the main GGUF and the mmproj file
///               from the ggml-org HuggingFace collection on first launch.
///
/// LLAMA_CACHE points at:
///   * dev (`cargo run`): `<repo>/desktop/runtime/models` — keeps downloaded
///     weights alongside the repo so iteration doesn't re-download a 4 GB
///     GGUF on every clean.
///   * bundled `.app` (release): `<app_data_dir>/llama-cache` — a writable
///     per-user dir. The previous behaviour used `env!("CARGO_MANIFEST_DIR")`
///     baked at build time, which resolved to the CI runner's path
///     (`/Users/runner/work/fineshyt/...`) at runtime and crashed on every
///     non-developer install with `Permission denied`.
fn spawn_llama_server(app: &AppHandle, repo: &Path, port: u16, device: &Device) -> Result<Child, String> {
    let cache_dir = llama_cache_dir(app)?;
    std::fs::create_dir_all(&cache_dir)
        .map_err(|e| format!("couldn't create {}: {e}", cache_dir.display()))?;

    let llama_bin = find_llama_server(app).ok_or_else(|| {
        // Error wording is macOS-flavoured because that's the only platform
        // where brew is a viable fallback; the bundled binary should be
        // present on Windows + Linux releases.
        #[cfg(target_os = "macos")]
        let msg = "`llama-server` couldn't be found. Install it with \
                   `brew install llama.cpp`, then re-launch.";
        #[cfg(not(target_os = "macos"))]
        let msg = "`llama-server` couldn't be found inside the app bundle. \
                   The release is built without it — this is a packaging \
                   bug; please file an issue.";
        msg.to_string()
    })?;

    let effort = app.state::<CurrentSettings>().0.lock().unwrap().effort;
    let mut cmd = background_command(&llama_bin, effort);
    cmd.current_dir(spawn_cwd(repo, &llama_bin));
    configure_llama(&mut cmd, port, device, effort);
    cmd.env("LLAMA_CACHE", &cache_dir);
    attach_logs(app, &mut cmd, "llama-server");

    cmd.spawn()
        .map_err(|e| format!("couldn't spawn {}: {e}", llama_bin.display()))
}

/// Arguments for `llama-server`. They must be valid for the pinned build we
/// bundle (`LLAMA_VERSION`), not just for a newer Homebrew one: an unknown
/// flag makes it exit with code 1 before it does anything.
fn configure_llama(cmd: &mut Command, port: u16, device: &Device, effort: Effort) {
    cmd.args(["-hf", LLAMA_MODEL_HF, "--host", LLAMA_HOST, "-c", "8192", "--port"]);
    cmd.arg(port.to_string());
    // Jinja off. The pinned build has no `--no-jinja` (it's off by default
    // there) while newer ones default to on; both accept the env var.
    cmd.env("LLAMA_ARG_JINJA", "0");
    match device {
        Device::Default => {}
        // Both parts of the model: the language half obeys `--device`, the
        // image half has its own flag and would still take a GPU.
        Device::Cpu => {
            cmd.args(["--device", "none", "--no-mmproj-offload"]);
        }
        Device::Gpu(gpu) => {
            cmd.args(["--device", &gpu.id, "-ngl", &gpu.layers.to_string()]);
            cmd.env("MTMD_BACKEND_DEVICE", &gpu.id);
        }
    }
    let cpu_helps = match device {
        Device::Default => false,
        Device::Cpu => true,
        Device::Gpu(gpu) => gpu.layers < ALL_LAYERS,
    };
    if cpu_helps {
        cmd.args(["-t", &effort.llama_threads(all_threads()).to_string()]);
    }
}

/// Where llama-server runs the model.
#[derive(Clone, Debug, PartialEq)]
enum Device {
    /// llama-server's own choice: Metal on a Mac.
    Default,
    Cpu,
    Gpu(Gpu),
}

/// Layers in the language half of LLAMA_MODEL_HF, counting the output.
const ALL_LAYERS: u32 = 29;

#[derive(Clone, Debug, PartialEq)]
struct Gpu {
    /// llama-server's name for it, like `Vulkan0`.
    id: String,
    name: String,
    /// How many of the model's layers fit; the CPU runs the rest.
    layers: u32,
}

impl Device {
    /// For the import screen.
    fn label(&self) -> Option<String> {
        match self {
            Device::Default => None,
            Device::Cpu => Some("CPU".into()),
            Device::Gpu(gpu) if gpu.layers < ALL_LAYERS => Some(format!("{} and CPU", gpu.name)),
            Device::Gpu(gpu) => Some(gpu.name.clone()),
        }
    }
}

/// Only Windows needs choosing: PCs range from no usable GPU to a large one,
/// while the Mac build always has Metal and memory shared with the CPU.
fn pick_device(app: &AppHandle) -> Device {
    if !cfg!(target_os = "windows") {
        return Device::Default;
    }
    let cards = find_llama_server(app)
        .ok_or_else(|| "llama-server not found".to_string())
        .and_then(|bin| list_devices(&bin))
        .map(|list| parse_cards(&list));
    let run_on = app.state::<CurrentSettings>().0.lock().unwrap().run_on.clone();
    let device = choose_device(&run_on, cards.as_deref().unwrap_or_default());
    eprintln!("[fineshyt-desktop] vision model device: {device:?}, from {cards:?}");
    *app.state::<GpuList>().0.lock().unwrap() = cards;
    device
}

/// `run_on` is what the person asked for; see `Settings`.
fn choose_device(run_on: &str, cards: &[Card]) -> Device {
    let gpu = match run_on {
        "cpu" => None,
        // A card that's gone, like an unplugged external one, means automatic.
        name => cards.iter().find(|c| c.name == name).map_or_else(|| best_gpu(cards), Card::gpu),
    };
    gpu.map_or(Device::Cpu, Device::Gpu)
}

/// Output of `llama-server --list-devices`. A bad graphics driver can hang or
/// crash it, so it gets half a minute and any failure means no GPU.
fn list_devices(llama_bin: &Path) -> Result<String, String> {
    let mut child = quiet_command(llama_bin)
        .arg("--list-devices")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    let start = Instant::now();
    while child.try_wait().map_err(|e| e.to_string())?.is_none() {
        if start.elapsed() > Duration::from_secs(30) {
            kill_tree(child);
            return Err("no answer after 30 seconds".into());
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(out.status.to_string());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// A graphics card, and its memory in MiB.
#[derive(Clone, Debug, PartialEq, serde::Serialize)]
struct Card {
    #[serde(skip)]
    id: String,
    name: String,
    total: u32,
    free: u32,
    /// Built into the processor. These report ordinary memory as theirs and
    /// are no faster than the processor at this.
    integrated: bool,
}

impl Card {
    /// How to use this card, if it can at least hold the image half of the
    /// model. That half is most of the work: on a laptop CPU, 35 of the 50
    /// seconds a photo takes. The CPU can run the rest.
    fn gpu(&self) -> Option<Gpu> {
        // Estimates for LLAMA_MODEL_HF at `-c 8192`; revisit when it changes.
        // Always on the GPU: the image half (1430 MiB) and working memory.
        const FIXED_MIB: u32 = 2300;
        // 4.4 GiB of weights over 28 layers and the output, plus their context.
        const LAYER_MIB: u32 = 170;
        let layers = (self.free.checked_sub(FIXED_MIB)? / LAYER_MIB).min(ALL_LAYERS);
        Some(Gpu { id: self.id.clone(), name: self.name.clone(), layers })
    }
}

/// Lines look like `  Vulkan0: NVIDIA GeForce RTX 4060 (8188 MiB, 7401 MiB free)`.
fn parse_cards(list: &str) -> Vec<Card> {
    let parse = |line: &str| {
        let (id, rest) = line.trim().split_once(": ")?;
        let (name, memory) = rest.rsplit_once(" (")?;
        let (total, free) = memory.strip_suffix(" MiB free)")?.split_once(" MiB, ")?;
        id.starts_with("Vulkan").then_some(())?;
        Some(Card {
            id: id.into(),
            name: name.into(),
            total: total.parse().ok()?,
            free: free.parse().ok()?,
            // "Intel(R) Iris(R) Xe Graphics", "AMD Radeon(TM) Graphics".
            // Intel's Arc cards match too, but can be picked in Settings.
            integrated: name.ends_with("Graphics"),
        })
    };
    list.lines().filter_map(parse).collect()
}

/// The real graphics card with the most free memory, if it fits.
fn best_gpu(cards: &[Card]) -> Option<Gpu> {
    cards.iter().filter(|c| !c.integrated).max_by_key(|c| c.free)?.gpu()
}

fn start_llama_server(
    app: &AppHandle,
    repo: &Path,
    port: u16,
    device: Device,
) -> Result<(), String> {
    let child = spawn_llama_server(app, repo, port, &device)?;
    keep_child(app, &app.state::<LlamaServerChild>().0, child);
    write_hardware(app, &device);
    *app.state::<LlamaDevice>().0.lock().unwrap() = device;
    Ok(())
}

/// Tell the running app what we found and what's in use, for its Settings and
/// Import pages and "Report a problem".
fn write_hardware(app: &AppHandle, device: &Device) {
    let cards = app.state::<GpuList>().0.lock().unwrap().clone();
    let run_on = app.state::<CurrentSettings>().0.lock().unwrap().run_on.clone();
    let list: Vec<_> = cards
        .iter()
        .flatten()
        .map(|card| {
            let mut json = serde_json::json!(card);
            json["layers"] = serde_json::json!(card.gpu().map(|g| g.layers));
            json
        })
        .collect();
    let gave_up = *device == Device::Cpu
        && choose_device(&run_on, cards.as_deref().unwrap_or_default()) != Device::Cpu;
    let json = serde_json::json!({
        "device": device.label(),
        "choosable": *device != Device::Default,
        "cards": list,
        "all_layers": ALL_LAYERS,
        "error": cards.err(),
        "gave_up_on_card": gave_up,
    });
    if let Ok(path) = shared_file(app, HARDWARE_FILE) {
        let _ = std::fs::write(path, json.to_string());
    }
}

/// A file the shell and the running app use to talk to each other.
fn shared_file(app: &AppHandle, name: &str) -> Result<PathBuf, String> {
    app.path()
        .app_data_dir()
        .map(|d| d.join(name))
        .map_err(|e| format!("couldn't resolve app_data_dir: {e}"))
}

/// Err if llama-server is gone for good. If it died on the GPU (too little
/// memory, a driver problem), it gets a second chance on the CPU: slow
/// descriptions beat an app that won't open.
fn check_llama_or_use_cpu(app: &AppHandle, repo: &Path, port: u16) -> Result<(), String> {
    let slot = app.state::<LlamaServerChild>();
    let Err(e) = check_alive(&slot.0, "llama-server") else {
        return Ok(());
    };
    let on_gpu = matches!(*app.state::<LlamaDevice>().0.lock().unwrap(), Device::Gpu(_));
    // An empty slot means the user closed the app.
    if !on_gpu || slot.0.lock().unwrap().is_none() {
        return Err(e);
    }
    eprintln!("[fineshyt-desktop] startup: {e} Trying again on the CPU.");
    // Starting over replaces the log, which says what went wrong on the GPU.
    keep_crash_log(app, "llama-server");
    start_llama_server(app, repo, port, Device::Cpu)
}

/// Find the `llama-server` binary, working around a macOS quirk:
/// `.app` bundles launched from Finder don't inherit the user's shell PATH,
/// only the stripped-down launchd PATH (`/usr/bin:/bin:/usr/sbin:/sbin`).
/// Homebrew installs to `/opt/homebrew/bin/` (Apple Silicon) or
/// `/usr/local/bin/` (Intel), neither of which is in that minimal set.
///
/// We try the well-known install locations first, then fall back to a PATH
/// lookup via `which` so dev launches (which DO have the shell PATH) keep
/// working. This is a stopgap — Phase 2 should bundle llama-server into
/// the .app/.msi so users don't need brew at all.
/// Pick a `current_dir` for spawning a release-tree binary that's guaranteed
/// to exist on the *target* machine — not the build machine.
///
/// We used to pass `repo` (`<CARGO_MANIFEST_DIR>/../..`) blindly, which is
/// fine in dev but compile-time-baked to the CI runner's path in release
/// builds (`/Users/runner/work/fineshyt/...`). `Command::spawn` returns
/// `ENOENT` ("No such file or directory") when the `current_dir` doesn't
/// exist, with the binary path in the error message — which made this look
/// like a missing-binary bug for a long time. Same family as the
/// LLAMA_CACHE issue but a different code path.
///
/// In dev (`cargo run`): use `repo` so any relative paths in subprocess
/// behaviour line up with the maintainer's expectations.
///
/// In bundled releases: use the binary's own parent directory. Both the
/// migrate and orchestrator scripts immediately `cd -P -- "$(dirname -- "$0")"`
/// before exec'ing the BEAM, so the starting cwd doesn't matter for them —
/// but it has to be a real directory or `Command::spawn` fails before the
/// script ever runs.
fn spawn_cwd(repo: &Path, bin: &Path) -> PathBuf {
    if cfg!(debug_assertions) {
        return repo.to_path_buf();
    }
    bin.parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| PathBuf::from("/"))
}

/// Find the `llama-server` binary across all the places it could live:
///
///   1. **Bundled inside the .app/.msi** (Phase 2 distribution shape).
///      Preferred when present — works on every platform with no host
///      dependency, removes the `brew install llama.cpp` prereq on macOS.
///   2. **Homebrew install locations** (macOS dev fallback). `.app` bundles
///      launched from Finder don't inherit the user's shell PATH, only the
///      stripped-down launchd PATH (`/usr/bin:/bin:/usr/sbin:/sbin`). Brew
///      lives at `/opt/homebrew/bin/` or `/usr/local/bin/`, neither in that
///      minimal set, so we probe explicitly. macOS-only since neither Linux
///      nor Windows have an analogous well-known location.
///   3. **`which` / `where` PATH lookup** (developer terminal launches).
///      Works when `cargo run` was the entry point and inherits the shell
///      PATH. Falls back to nothing in `.app` launches without a bundled
///      binary.
fn find_llama_server(app: &AppHandle) -> Option<PathBuf> {
    // (1) Bundled — preferred on every platform.
    if let Ok(p) = resolve_resource(app, LLAMA_SERVER_BUNDLED) {
        if p.is_file() {
            return Some(p);
        }
    }

    // (2) Homebrew probe — macOS only.
    #[cfg(target_os = "macos")]
    {
        for candidate in [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
            "/opt/local/bin/llama-server",
        ] {
            let p = PathBuf::from(candidate);
            if p.is_file() {
                return Some(p);
            }
        }
    }

    // (3) PATH lookup — last resort. `which` on Unix, `where` on Windows.
    #[cfg(target_os = "windows")]
    let (cmd, arg) = ("C:\\Windows\\System32\\where.exe", "llama-server.exe");
    #[cfg(not(target_os = "windows"))]
    let (cmd, arg) = ("/usr/bin/which", "llama-server");

    let out = quiet_command(Path::new(cmd)).arg(arg).output().ok()?;
    if !out.status.success() {
        return None;
    }
    let stdout = String::from_utf8(out.stdout).ok()?;
    // `where` can return multiple paths on Windows; take the first.
    let path = stdout.lines().next()?.trim().to_string();
    if path.is_empty() {
        None
    } else {
        Some(PathBuf::from(path))
    }
}

/// Read SECRET_KEY_BASE, generating + persisting one on first run.
///
/// Dev builds keep using the repo `.env` so the maintainer's existing value
/// stays in place. Release builds persist to `<app_data_dir>/secret_key_base`
/// — a one-line file (no .env parsing needed in the bundled shape). 48
/// random bytes, base64-encoded, matching what `mix phx.gen.secret` writes.
fn ensure_secret_key_base(app: &AppHandle, repo: &Path) -> Result<String, String> {
    if cfg!(debug_assertions) {
        return read_or_generate_in_env(repo);
    }

    use tauri::Manager;
    let data_root = app
        .path()
        .app_data_dir()
        .map_err(|e| format!("couldn't resolve app_data_dir: {e}"))?;
    std::fs::create_dir_all(&data_root)
        .map_err(|e| format!("couldn't create {}: {e}", data_root.display()))?;

    let secret_path = data_root.join("secret_key_base");
    if secret_path.is_file() {
        let s = std::fs::read_to_string(&secret_path)
            .map_err(|e| format!("read {}: {e}", secret_path.display()))?;
        let trimmed = s.trim();
        if !trimmed.is_empty() {
            return Ok(trimmed.to_string());
        }
    }

    let secret = generate_secret_key_base();
    std::fs::write(&secret_path, &secret)
        .map_err(|e| format!("write {}: {e}", secret_path.display()))?;
    Ok(secret)
}

fn read_or_generate_in_env(repo: &Path) -> Result<String, String> {
    let env_path = repo.join(".env");

    if env_path.is_file() {
        let contents = std::fs::read_to_string(&env_path)
            .map_err(|e| format!("read {}: {e}", env_path.display()))?;
        for line in contents.lines() {
            if let Some(value) = line.strip_prefix("SECRET_KEY_BASE=") {
                let value = value.trim().trim_matches(|c| c == '"' || c == '\'');
                if !value.is_empty() {
                    return Ok(value.to_string());
                }
            }
        }
    }

    // Generate and append. .env may exist but lack the key, or be missing
    // entirely — append-or-create is fine either way.
    let secret = generate_secret_key_base();
    let line = format!("SECRET_KEY_BASE={secret}\n");
    let combined = match std::fs::read_to_string(&env_path) {
        Ok(s) if s.ends_with('\n') => s + &line,
        Ok(s) => s + "\n" + &line,
        Err(_) => line,
    };
    std::fs::write(&env_path, combined)
        .map_err(|e| format!("write {}: {e}", env_path.display()))?;
    Ok(secret)
}

/// 48 random bytes → base64. Same shape `mix phx.gen.secret` emits.
fn generate_secret_key_base() -> String {
    use base64::Engine;
    use rand::RngCore;
    let mut bytes = [0u8; 48];
    rand::thread_rng().fill_bytes(&mut bytes);
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

/// The env block we pass to bin/migrate and bin/server. Everything the
/// release reads at runtime lives in config/runtime.exs — the values
/// here mirror that file's expected vars.
///
/// `STATIC_UPLOADS_DIR` + `DATABASE_PATH` are environment-split:
///   - **Dev build** (`cargo run` / `make desktop-dev`) — point at the
///     repo's `orchestrator/priv/...` so the maintainer's existing ~12k
///     photo JPEGs + SQLite db keep working.
///   - **Bundled .app** (`cargo tauri build`) — point at the OS-specific
///     app-data dir (macOS: `~/Library/Application Support/Fineshyt/`).
///     The Phoenix app creates the file + parent dir on boot
///     (see `Orchestrator.Application.ensure_db_dir/0` +
///     `Orchestrator.Uploads`).
/// Where the orchestrator's mutable state lives (uploads dir + SQLite db).
/// Dev builds keep using the in-repo `orchestrator/priv/` so the maintainer's
/// existing data carries over; release builds move to the OS-specific app-data
/// dir (Tauri picks the right thing per-OS — `~/Library/Application Support/
/// Fineshyt/` on macOS, `%APPDATA%/Fineshyt/` on Windows, `$XDG_DATA_HOME/
/// Fineshyt/` on Linux). Single source of truth for both `release_env` and
/// `spawn_ai_worker`.
fn data_paths(app: &AppHandle, repo: &Path) -> Result<(PathBuf, PathBuf), String> {
    if cfg!(debug_assertions) {
        let priv_dir = repo.join("orchestrator").join("priv");
        Ok((
            priv_dir.join("static").join("uploads"),
            priv_dir.join("fineshyt.db"),
        ))
    } else {
        use tauri::Manager;
        let data_root = app
            .path()
            .app_data_dir()
            .map_err(|e| format!("couldn't resolve app_data_dir: {e}"))?;
        std::fs::create_dir_all(&data_root)
            .map_err(|e| format!("couldn't create {}: {e}", data_root.display()))?;
        Ok((data_root.join("uploads"), data_root.join("fineshyt.db")))
    }
}

fn release_env(
    app: &AppHandle,
    repo: &Path,
    secret: &str,
    ports: Ports,
) -> Result<Vec<(&'static str, String)>, String> {
    let (uploads_dir, database_path) = data_paths(app, repo)?;
    let uploads_dir = uploads_dir.to_string_lossy().into_owned();
    let database_path = database_path.to_string_lossy().into_owned();

    let mut env = vec![
        ("DATABASE_PATH", database_path),
        ("SECRET_KEY_BASE", secret.to_string()),
        ("PHX_HOST", "localhost".to_string()),
        ("PHX_SCHEME", "http".to_string()),
        ("PHX_URL_PORT", PHOENIX_PORT.to_string()),
        ("PORT", PHOENIX_PORT.to_string()),
        ("AI_WORKER_URL", format!("http://{AI_WORKER_HOST}:{}", ports.ai_worker)),
        // Single-user desktop app: keep it off the LAN.
        ("PHX_BIND_IP", PHOENIX_HOST.to_string()),
        // No Erlang distribution, so no epmd daemon to outlive us and no
        // clash with another node named `orchestrator`.
        ("RELEASE_DISTRIBUTION", "none".to_string()),
        ("STATIC_UPLOADS_DIR", uploads_dir),
        // For "Report a problem" in the running app.
        ("FINESHYT_VERSION", version()),
        ("FINESHYT_HARDWARE_FILE", shared_file(app, HARDWARE_FILE)?.to_string_lossy().into_owned()),
        ("FINESHYT_SETTINGS_FILE", shared_file(app, SETTINGS_FILE)?.to_string_lossy().into_owned()),
    ];
    if let Some(dir) = log_path(app, "orchestrator").as_deref().and_then(Path::parent) {
        env.push(("FINESHYT_LOG_DIR", dir.to_string_lossy().into_owned()));
    }
    Ok(env)
}

fn version() -> String {
    let build = option_env!("GITHUB_REF_NAME").unwrap_or("local build");
    format!("{} ({build})", env!("CARGO_PKG_VERSION"))
}

fn run_migrate(
    app: &AppHandle,
    repo: &Path,
    env: &[(&'static str, String)],
) -> Result<(), String> {
    let migrate_bin = resolve_resource(app, RELEASE_MIGRATE_BUNDLED)?;
    let mut cmd = quiet_command(&migrate_bin);
    cmd.stdin(Stdio::null());
    cmd.current_dir(spawn_cwd(repo, &migrate_bin));
    for (k, v) in env {
        cmd.env(k, v);
    }
    let output = cmd
        .output()
        .map_err(|e| format!("couldn't spawn {}: {e}", migrate_bin.display()))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        return Err(format!(
            "migrate exited with {:?}\nstdout:\n{stdout}\nstderr:\n{stderr}",
            output.status.code()
        ));
    }
    Ok(())
}

fn spawn_orchestrator(
    app: &AppHandle,
    repo: &Path,
    env: &[(&'static str, String)],
) -> Result<Child, String> {
    let server_bin = resolve_resource(app, RELEASE_BIN_BUNDLED)?;
    let mut cmd = quiet_command(&server_bin);
    cmd.current_dir(spawn_cwd(repo, &server_bin));
    for (k, v) in env {
        cmd.env(k, v);
    }
    attach_logs(app, &mut cmd, "orchestrator");

    cmd.spawn()
        .map_err(|e| format!("couldn't spawn {}: {e}", server_bin.display()))
}

/// Err if the service has exited (or was taken by `shutdown`).
fn check_alive(slot: &Mutex<Option<Child>>, name: &str) -> Result<(), String> {
    match slot.lock().unwrap().as_mut().map(Child::try_wait) {
        Some(Ok(None)) => Ok(()),
        Some(Ok(Some(status))) => Err(format!("{name} exited unexpectedly ({status}).")),
        Some(Err(e)) => Err(format!("couldn't check {name} status: {e}")),
        None => Err(format!("{name} was stopped.")),
    }
}

fn within(elapsed: Duration, limit: Duration) -> Result<(), String> {
    if elapsed < limit {
        Ok(())
    } else {
        Err(format!("Gave up after {} minutes.", limit.as_secs() / 60))
    }
}

/// Poll until the service accepts a TCP connection. Fails as soon as the
/// process exits, or when `tick` (called with the time waited so far) says to
/// stop. A successful connect is good enough for "ready" in all cases.
fn wait_until_listening(
    slot: &Mutex<Option<Child>>,
    name: &str,
    port: u16,
    mut tick: impl FnMut(Duration) -> Result<(), String>,
) -> Result<(), String> {
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
    let start = Instant::now();
    loop {
        check_alive(slot, name)?;
        if TcpStream::connect_timeout(&addr, Duration::from_millis(200)).is_ok() {
            return Ok(());
        }
        tick(start.elapsed())?;
        std::thread::sleep(POLL_INTERVAL);
    }
}

/// Kill every tracked child. Runs on window close and again on app exit;
/// `take()` makes the second call a no-op.
fn shutdown(app: &AppHandle) {
    app.state::<Closing>().0.store(true, Ordering::SeqCst);
    let slots = [
        ("orchestrator", app.state::<OrchestratorChild>().inner().0.lock().unwrap().take()),
        ("llama-server", app.state::<LlamaServerChild>().inner().0.lock().unwrap().take()),
        ("ai_worker", app.state::<AiWorkerChild>().inner().0.lock().unwrap().take()),
    ];
    for (name, child) in slots {
        if let Some(child) = child {
            eprintln!("[fineshyt-desktop] shutdown: stopping {name}");
            kill_tree(child);
        }
    }
    let _ = app.emit("services-shutdown", ());
}

/// On Unix the release script and PyApp both `exec`, so the child *is* the
/// service. On Windows they stay around as parents (cmd.exe → erl.exe,
/// launcher → python.exe) and killing only the parent orphans the service.
fn kill_tree(mut child: Child) {
    #[cfg(target_os = "windows")]
    {
        let _ = quiet_command(&system32().join("taskkill.exe"))
            .args(["/T", "/F", "/PID", &child.id().to_string()])
            .output();
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// Emit a phase-change event so the splash can show what we're doing and
/// roughly how long it'll take. `detail` is shown in italic muted text under
/// the headline `label`; pass an empty string to clear it.
///
/// We *both* emit a live event and persist the state to `StartupStateLock`.
/// The split exists because Tauri emits are fire-and-forget — if the splash
/// hasn't registered its listener yet (race common on cold launches), the
/// event is lost. The persisted state lets the splash recover by calling
/// `get_startup_state` after its listeners are wired.
fn emit_phase(app: &AppHandle, label: &str, detail: &str) {
    use tauri::Emitter;
    if let Some(state) = app.try_state::<StartupStateLock>() {
        let mut st = state.0.lock().unwrap();
        st.phase_label = Some(label.to_string());
        st.phase_detail = Some(detail.to_string());
    }
    let _ = app.emit(
        "startup-phase",
        serde_json::json!({ "label": label, "detail": detail }),
    );
}

/// First-launch heuristics. PyApp writes its venv into a per-user dir on
/// first run; llama-server downloads a multi-GB GGUF into LLAMA_CACHE. If
/// neither dir exists yet, the user is about to wait a *long* time — and
/// the splash needs to tell them so they don't think it's hung.
fn is_first_launch_ai_worker() -> bool {
    let (base, rel) = if cfg!(target_os = "windows") {
        ("LOCALAPPDATA", "pyapp")
    } else if cfg!(target_os = "macos") {
        ("HOME", "Library/Application Support/pyapp")
    } else {
        ("HOME", ".local/share/pyapp")
    };
    let Some(base) = std::env::var_os(base) else {
        return true;
    };
    let pyapp_data = PathBuf::from(base).join(rel);
    match std::fs::read_dir(&pyapp_data) {
        Ok(mut iter) => iter.next().is_none(),
        Err(_) => true,
    }
}

/// Where llama-server keeps its GGUFs: the repo in dev, app data otherwise.
fn llama_cache_dir(app: &AppHandle) -> Result<PathBuf, String> {
    if cfg!(debug_assertions) {
        return Ok(repo_root()?.join("desktop").join("runtime").join("models"));
    }
    app.path()
        .app_data_dir()
        .map(|p| p.join("llama-cache"))
        .map_err(|e| format!("couldn't resolve app_data_dir: {e}"))
}

/// The model is two GGUFs, the weights and the mmproj; fewer means an
/// earlier download was interrupted.
fn is_first_launch_llama(app: &AppHandle) -> bool {
    let Ok(entries) = llama_cache_dir(app).and_then(|d| std::fs::read_dir(d).map_err(|e| e.to_string()))
    else {
        return true;
    };
    entries
        .filter_map(Result::ok)
        .filter(|e| e.path().extension().is_some_and(|x| x == "gguf"))
        .count()
        < 2
}

fn download_note(app: &AppHandle) -> String {
    let bytes = llama_cache_dir(app).map(|d| dir_size(&d)).unwrap_or(0);
    format!(" Vision model: {:.1} of about 6 GB downloaded.", bytes as f64 / 1e9)
}

/// Uses `fs::metadata` per file because on Windows the sizes that come with a
/// directory listing are stale for files still being written.
fn dir_size(dir: &Path) -> u64 {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return 0;
    };
    entries
        .filter_map(Result::ok)
        .filter_map(|e| std::fs::metadata(e.path()).ok().map(|m| (e.path(), m)))
        .map(|(path, m)| if m.is_dir() { dir_size(&path) } else { m.len() })
        .sum()
}

fn emit_failure(app: &AppHandle, title: &str, help: &str, detail: &str) {
    let home = app.path().home_dir().ok();
    let detail = redact_home(detail.trim(), home.as_deref());
    let mut report = format!(
        "Fineshyt error report\n\n{title}\n{detail}\n\nVersion: {}\nSystem: {} {}\n",
        version(),
        std::env::consts::OS,
        std::env::consts::ARCH,
    );
    for name in ["llama-server", "ai_worker", "orchestrator"] {
        // Absent in dev, where services log to the terminal.
        if let Some(tail) = log_path(app, name).and_then(|p| log_tail(&p)) {
            report.push_str(&format!("\n--- {name}.log ---\n{tail}\n"));
        }
    }
    let failure = Failure {
        title: title.into(),
        help: help.into(),
        summary: detail.lines().next().unwrap_or_default().into(),
        report: redact_home(&report, home.as_deref()),
    };
    eprintln!("[fineshyt-desktop] startup failed:\n{}", failure.report);
    if let Some(state) = app.try_state::<StartupStateLock>() {
        state.0.lock().unwrap().failure = Some(failure.clone());
    }
    let _ = app.emit("services-failed", failure);
}

/// Reports get pasted into chats and public issues, and the home folder
/// usually contains the person's name.
fn redact_home(text: &str, home: Option<&Path>) -> String {
    match home.map(|h| h.to_string_lossy()) {
        Some(home) if home.len() > 1 => text
            .replace(&*home, "~")
            .replace(&home.replace('\\', "/"), "~")
            .replace(&home.replace('\\', "\\\\"), "~"),
        _ => text.to_string(),
    }
}

/// The last lines of a log. Progress bars redraw one line using `\r`; keep
/// only the final state so they don't push the actual error out.
fn log_tail(path: &Path) -> Option<String> {
    use std::io::{Read, Seek, SeekFrom};
    const MAX_BYTES: u64 = 64 * 1024;
    const MAX_LINES: usize = 40;
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(MAX_BYTES))).ok()?;
    let mut bytes = Vec::new();
    file.take(MAX_BYTES).read_to_end(&mut bytes).ok()?;
    let text = String::from_utf8_lossy(&bytes);
    let lines: Vec<String> = text
        .lines()
        .filter_map(|l| l.split('\r').rfind(|part| !part.trim().is_empty()))
        .map(|l| l.trim_end().chars().take(400).collect())
        .collect();
    (!lines.is_empty()).then(|| lines[lines.len().saturating_sub(MAX_LINES)..].join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Tests run in parallel, and one could be handed the port another has
    /// just let go of and expects to be free.
    static PORTS: Mutex<()> = Mutex::new(());

    #[test]
    fn settings_are_read_and_each_effort_uses_more() {
        let read = |s: &str| serde_json::from_str::<Settings>(s).ok();
        let cpu = Settings { run_on: "cpu".into(), effort: Effort::Light, saved_at: 7 };
        assert_eq!(read(r#"{"run_on":"cpu","effort":"light","saved_at":7}"#), Some(cpu));
        assert_eq!(read("{}"), Some(Settings::default()));
        // Caught halfway through being written: keep the current ones.
        assert_eq!(read(r#"{"run_on":"c"#), None);

        let efforts = [Effort::Light, Effort::Balanced, Effort::Full];
        assert_eq!(efforts.map(|e| e.llama_threads(16)), [4, 6, 8]);
        assert_eq!(efforts.map(|e| e.torch_threads(16)), [1, 2, 4]);
        assert_eq!(efforts.map(|e| e.llama_threads(2)), [2, 2, 2]);
    }

    #[test]
    fn a_crashing_service_restarts_at_once_then_ever_more_slowly() {
        let start = Instant::now();
        let at = |s| start + Duration::from_secs(s);
        let mut crashes = Crashes::default();
        let mut logs_kept = 0;
        let mut due = |crashes: &mut Crashes, s| crashes.restart_due(at(s), || logs_kept += 1);

        assert!(due(&mut crashes, 0));
        crashes.restarted();
        // The second time it waits ten seconds, still counting one crash.
        assert!(!due(&mut crashes, 20));
        assert!(!due(&mut crashes, 29));
        assert!(due(&mut crashes, 30));
        crashes.restarted();
        assert!(!due(&mut crashes, 50));
        assert!(due(&mut crashes, 110));
        crashes.restarted();
        assert_eq!(crashes.times.len(), 3);

        // Hours later, it's treated as a first crash again.
        assert!(due(&mut crashes, 10_000));
        assert_eq!(crashes.times.len(), 1);
        assert_eq!(logs_kept, 4);
    }

    #[test]
    fn pick_port_avoids_a_busy_port() {
        let _ports = PORTS.lock().unwrap_or_else(|e| e.into_inner());
        let busy = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = busy.local_addr().unwrap().port();
        assert!(!port_is_free(port));
        let picked = pick_port(port).unwrap();
        assert_ne!(picked, port);
        assert!(port_is_free(picked));
    }

    #[test]
    fn waiting_succeeds_on_listen_and_stops_on_tick_error_or_missing_child() {
        let _ports = PORTS.lock().unwrap_or_else(|e| e.into_inner());
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let me = std::env::current_exe().unwrap();
        // Any process that outlives the assertions will do.
        #[cfg(unix)]
        let child = Command::new("/bin/sleep").arg("30").spawn().unwrap();
        #[cfg(windows)]
        let child = Command::new("ping").args(["-n", "30", "127.0.0.1"]).spawn().unwrap();
        let slot = Mutex::new(Some(child));
        assert!(wait_until_listening(&slot, "svc", port, |_| Ok(())).is_ok());

        drop(listener);
        let err = wait_until_listening(&slot, "svc", port, |_| Err("stalled".into()));
        assert_eq!(err.unwrap_err(), "stalled");

        kill_tree(slot.lock().unwrap().take().unwrap());
        assert!(check_alive(&slot, "svc").is_err());

        let exits = Command::new(me).arg("--list").stdout(Stdio::null()).spawn().unwrap();
        let slot = Mutex::new(Some(exits));
        let err = wait_until_listening(&slot, "svc", port, |t| within(t, Duration::from_secs(20)));
        assert!(err.unwrap_err().contains("exited unexpectedly"));
    }

    /// `--version` exits during argument parsing, so this loads no model and
    /// opens no port. Skipped when the runtime hasn't been staged, unless
    /// `REQUIRE_LLAMA` is set (CI).
    #[test]
    fn bundled_llama_server_accepts_our_arguments() {
        let bin = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../runtime")
            .join(LLAMA_SERVER_BUNDLED);
        if !bin.is_file() {
            assert!(std::env::var_os("REQUIRE_LLAMA").is_none(), "{} is missing", bin.display());
            return;
        }
        let mut cmd = Command::new(&bin);
        configure_llama(&mut cmd, 1, &Device::Default, Effort::Balanced);
        let out = cmd.arg("--version").output().unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(out.status.success(), "llama-server rejected our arguments: {stderr}");

        let mut cmd = Command::new(&bin);
        configure_llama(&mut cmd, 1, &Device::Cpu, Effort::Balanced);
        let out = cmd.arg("--version").output().unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(out.status.success(), "llama-server rejected CPU mode: {stderr}");

        let list = list_devices(&bin).expect("--list-devices failed");
        assert!(list.starts_with("Available devices:"), "{list}");
        // A build without this could never use a GPU.
        #[cfg(windows)]
        assert!(bin.with_file_name("ggml-vulkan.dll").is_file());
    }

    #[test]
    fn picks_a_gpu_that_fits_at_least_the_image_half() {
        let list = |lines: &[&str]| format!("Available devices:\n{}\n", lines.join("\n"));
        let layers = |line: &str| best_gpu(&parse_cards(&list(&[line]))).map(|g| g.layers);

        let nvidia = "  Vulkan0: NVIDIA GeForce RTX 4060 Laptop GPU (8188 MiB, 7401 MiB free)";
        let gpu = best_gpu(&parse_cards(&list(&[nvidia]))).unwrap();
        assert_eq!(gpu.id, "Vulkan0");
        assert_eq!(gpu.name, "NVIDIA GeForce RTX 4060 Laptop GPU");
        assert_eq!(gpu.layers, 29);

        assert_eq!(layers("  Vulkan0: NVIDIA GeForce RTX 3050 (6144 MiB, 5400 MiB free)"), Some(18));
        assert_eq!(layers("  Vulkan0: NVIDIA GeForce GTX 1650 (4096 MiB, 2300 MiB free)"), Some(0));
        assert_eq!(layers("  Vulkan0: NVIDIA GeForce GTX 1050 (2048 MiB, 1900 MiB free)"), None);
        assert_eq!(layers("  Vulkan0: Intel(R) Iris(R) Xe Graphics (16000 MiB, 15000 MiB free)"), None);
        assert_eq!(layers("  Metal: Apple M3 (12124 MiB, 12123 MiB free)"), None);
        assert_eq!(layers("garbage: ("), None);
        assert_eq!(best_gpu(&parse_cards(&list(&[]))), None);

        // A laptop with both: the integrated one has "more", but isn't used.
        let both = list(&[
            "  Vulkan0: AMD Radeon(TM) Graphics (16000 MiB, 15000 MiB free)",
            "  Vulkan1: AMD Radeon RX 7600M XT (8176 MiB, 7900 MiB free)",
        ]);
        assert_eq!(best_gpu(&parse_cards(&both)).unwrap().id, "Vulkan1");

        // A real 4 GB laptop, with Windows line endings. The CPU helps here.
        let laptop = "Available devices:\r\n  Vulkan0: Intel(R) UHD Graphics (8028 MiB, 7370 MiB free)\r\n  \
                      Vulkan1: NVIDIA GeForce RTX 3050 Ti Laptop GPU (3962 MiB, 3367 MiB free)\r\n";
        let cards = parse_cards(laptop);
        let gpu = best_gpu(&cards).unwrap();
        assert_eq!((gpu.id.as_str(), gpu.layers), ("Vulkan1", 6));
        let label = Device::Gpu(gpu).label().unwrap();
        assert_eq!(label, "NVIDIA GeForce RTX 3050 Ti Laptop GPU and CPU");

        // What the person picks in Settings wins, if it's there.
        let id = |run_on: &str| match choose_device(run_on, &cards) {
            Device::Gpu(gpu) => gpu.id,
            device => format!("{device:?}"),
        };
        assert_eq!(id("auto"), "Vulkan1");
        assert_eq!(id("cpu"), "Cpu");
        assert_eq!(id("Intel(R) UHD Graphics"), "Vulkan0");
        assert_eq!(id("A card that was unplugged"), "Vulkan1");
    }

    #[test]
    fn log_tail_keeps_the_error_after_a_progress_bar() {
        let path = std::env::temp_dir().join(format!("fineshyt-log-{}", std::process::id()));
        assert_eq!(log_tail(&path), None);
        let progress = "  1 4466M\r  2 4466M\r".repeat(5000);
        std::fs::write(&path, format!("{progress}\r\nerror: invalid argument: --x\r\n")).unwrap();
        assert_eq!(log_tail(&path).unwrap(), "  2 4466M\nerror: invalid argument: --x");
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn reports_hide_the_home_folder() {
        let home = Some(Path::new(r"C:\Users\sam"));
        assert_eq!(redact_home(r"at C:\Users\sam\x", home), r"at ~\x");
        assert_eq!(redact_home("at C:/Users/sam/x", home), "at ~/x");
        assert_eq!(redact_home(r"at C:\\Users\\sam\\x", home), r"at ~\\x");
        assert_eq!(redact_home("a/b", Some(Path::new("/"))), "a/b");
    }

    #[test]
    fn dir_size_recurses_and_tolerates_missing_dirs() {
        let dir = std::env::temp_dir().join(format!("fineshyt-size-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        std::fs::write(dir.join("a"), [0; 10]).unwrap();
        std::fs::write(dir.join("sub/b"), [0; 5]).unwrap();
        assert_eq!(dir_size(&dir), 15);
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(dir_size(&dir), 0);
    }
}
