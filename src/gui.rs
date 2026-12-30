use std::cell::RefCell;
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context as _, Result};
use rune::runtime::RuntimeContext;
use rune::Unit;
use serde_json::{json, Value};
use slint::{ComponentHandle, ModelRc, Timer, TimerMode, VecModel};

use crate::host::{self, HostInfo, RuneSource};
use crate::native::ui::{self as native_ui, UiEvent};

slint::include_modules!();

const MAX_LOG_CHARS: usize = 200_000;
const LOG_CHAR_WIDTH: f32 = 7.8;
const LOG_VIEW_PADDING: f32 = 42.0;

#[derive(Clone, Debug)]
struct InstanceRecord {
    name: String,
    version_id: String,
    version_type: String,
    group: String,
    loader: String,
    loader_version: String,
    main_class: String,
    assets_index_id: String,
    java_required: i32,
    java_path: String,
    java_major: i32,
    jvm_args: Vec<String>,
    window_width: i32,
    window_height: i32,
    icon: String,
    icon_variant: i32,
    last_played_unix: i64,
    playtime_secs: i64,
    last_verified_unix: i64,
}

#[derive(Clone, Debug)]
struct VersionRecord {
    id: String,
    kind: String,
    release_time: String,
}

#[derive(Clone, Debug)]
struct JavaRecord {
    path: String,
    major: i32,
    version: String,
    vendor: String,
    arch: String,
    managed: bool,
    healthy: bool,
}

#[derive(Clone, Debug)]
struct AccountRecord {
    uuid: String,
    account_id: String,
    account_type: String,
    name: String,
    active: bool,
    status: String,
    offline_eligible: bool,
    offline_state: String,
    offline_reason: String,
    owned_minecraft: bool,
    needs_reauth: bool,
    avatar_path: String,
}

fn load_avatar_head(path: &str) -> Option<slint::Image> {
    if path.is_empty() {
        return None;
    }
    let skin = image::open(Path::new(path)).ok()?.to_rgba8();
    if skin.width() < 16 || skin.height() < 16 {
        return None;
    }
    let has_overlay = skin.width() >= 48 && skin.height() >= 24;
    let mut buffer = slint::SharedPixelBuffer::<slint::Rgba8Pixel>::new(64, 64);
    let pixels = buffer.make_mut_slice();
    for y in 0..8u32 {
        for x in 0..8u32 {
            let base = skin.get_pixel(8 + x, 8 + y);
            let mut rgba = [base.0[0], base.0[1], base.0[2], base.0[3]];
            if has_overlay {
                let overlay = skin.get_pixel(40 + x, 8 + y);
                let top_a = overlay.0[3] as u32;
                if top_a > 0 {
                    let base_a = rgba[3] as u32;
                    let inv = 255 - top_a;
                    let out_a = top_a + (base_a * inv) / 255;
                    for (channel, value) in rgba.iter_mut().take(3).enumerate() {
                        let blended = (overlay.0[channel] as u32 * top_a
                            + *value as u32 * base_a * inv / 255)
                            / out_a;
                        *value = blended.min(255) as u8;
                    }
                    rgba[3] = out_a.min(255) as u8;
                }
            }
            for sy in 0..8u32 {
                for sx in 0..8u32 {
                    let index = ((y * 8 + sy) * 64 + (x * 8 + sx)) as usize;
                    pixels[index] = slint::Rgba8Pixel {
                        r: rgba[0],
                        g: rgba[1],
                        b: rgba[2],
                        a: rgba[3],
                    };
                }
            }
        }
    }
    Some(slint::Image::from_rgba8(buffer))
}

fn avatar_fallback_variant(name: &str, uuid: &str) -> i32 {
    let hash = format!("{name}:{uuid}")
        .bytes()
        .fold(2_166_136_261u32, |acc, byte| {
            (acc ^ byte as u32).wrapping_mul(16_777_619)
        });
    (hash % 4) as i32
}

fn parse_hex_color(value: &str) -> Option<slint::Color> {
    let bytes = value.as_bytes();
    if bytes.len() != 7 || bytes[0] != b'#' {
        return None;
    }
    let parse = |range: std::ops::Range<usize>| {
        std::str::from_utf8(&bytes[range])
            .ok()
            .and_then(|part| u8::from_str_radix(part, 16).ok())
    };
    Some(slint::Color::from_rgb_u8(
        parse(1..3)?,
        parse(3..5)?,
        parse(5..7)?,
    ))
}

fn apply_appearance(ui: &MainWindow) {
    let theme = ui.global::<Theme>();
    theme.set_mode(ui.get_theme_mode().to_string().into());
    if let Some(accent) = parse_hex_color(&ui.get_accent_color()) {
        let luminance = 0.299 * accent.red() as f32
            + 0.587 * accent.green() as f32
            + 0.114 * accent.blue() as f32;
        theme.set_accent(accent);
        theme.set_text_on_accent(if luminance > 150.0 {
            slint::Color::from_rgb_u8(0x10, 0x17, 0x0c)
        } else {
            slint::Color::from_rgb_u8(0xf8, 0xf8, 0xf5)
        });
    }
    theme.set_translucent(ui.get_transparency_enabled());
}

#[derive(Clone, Debug)]
struct VisualLine {
    text: String,
    severity: i32,
    raw_line: usize,
}

struct AppState {
    instances: Vec<InstanceRecord>,
    versions: Vec<VersionRecord>,
    java: Vec<JavaRecord>,
    accounts: Vec<AccountRecord>,
    selected_instance: Option<String>,
    log_buffer: String,
    log_visual_lines: Vec<VisualLine>,
    log_view_width: f32,
    log_wrap_cols: usize,
    search_query: String,
    search_matches: Vec<usize>,
    search_next: usize,
}

impl AppState {
    fn new() -> Self {
        Self {
            instances: Vec::new(),
            versions: Vec::new(),
            java: Vec::new(),
            accounts: Vec::new(),
            selected_instance: None,
            log_buffer: String::new(),
            log_visual_lines: Vec::new(),
            log_view_width: 640.0,
            log_wrap_cols: 86,
            search_query: String::new(),
            search_matches: Vec::new(),
            search_next: 0,
        }
    }

    fn append_log(&mut self, text: &str) -> bool {
        self.log_buffer.push_str(text);
        if self.log_buffer.len() > MAX_LOG_CHARS {
            let mut cut = self.log_buffer.len() - MAX_LOG_CHARS;
            while cut < self.log_buffer.len() && !self.log_buffer.is_char_boundary(cut) {
                cut += 1;
            }
            self.log_buffer.drain(..cut);
            true
        } else {
            false
        }
    }

    fn reset_search(&mut self) {
        self.search_query.clear();
        self.search_matches.clear();
        self.search_next = 0;
    }
}

struct WorkerConfig {
    rune_source: RuneSource,
    data_dir: String,
    launcher_version: String,
    launcher_name: String,
    mc_os: String,
    mc_arch: String,
    os_version: String,
}

struct WorkerCommand {
    id: u64,
    request_json: String,
}

struct WorkerResponse {
    id: u64,
    result: Result<String, String>,
}

struct Shared {
    worker_tx: Sender<WorkerCommand>,
    next_id: AtomicU64,
    pending_id: AtomicU64,
    pending_action: Mutex<String>,
    busy: AtomicBool,
    login_deadline: Mutex<Option<Instant>>,
    login_cancelled: AtomicBool,
}

pub(crate) struct GuiApp {
    ui: MainWindow,
    state: Rc<RefCell<AppState>>,
    shared: Arc<Shared>,
    ui_rx: Rc<Receiver<UiEvent>>,
    result_rx: Rc<Receiver<WorkerResponse>>,
}

impl GuiApp {
    pub(crate) fn new(rune_source: RuneSource, host: HostInfo) -> Result<Self> {
        let (ui_tx, ui_rx) = mpsc::channel();
        let (result_tx, result_rx) = mpsc::channel();
        let (command_tx, command_rx) = mpsc::channel();
        let config = WorkerConfig {
            rune_source,
            data_dir: host.data_dir.clone(),
            launcher_version: host.launcher_version.clone(),
            launcher_name: host.launcher_name.clone(),
            mc_os: host.mc_os.clone(),
            mc_arch: host.mc_arch.clone(),
            os_version: host.os_version.clone(),
        };
        thread::Builder::new()
            .name("sigilnest-rune-worker".to_string())
            .spawn(move || worker_main(config, command_rx, ui_tx, result_tx))
            .context("spawning Rune GUI worker thread")?;

        let ui = MainWindow::new().map_err(|error| anyhow!("creating Slint window: {error}"))?;
        slint::set_xdg_app_id("com.sigilnest.launcher")
            .map_err(|error| anyhow!("setting SigilNest application ID: {error}"))?;
        let state = Rc::new(RefCell::new(AppState::new()));
        let shared = Arc::new(Shared {
            worker_tx: command_tx,
            next_id: AtomicU64::new(1),
            pending_id: AtomicU64::new(0),
            pending_action: Mutex::new(String::new()),
            busy: AtomicBool::new(false),
            login_deadline: Mutex::new(None),
            login_cancelled: AtomicBool::new(false),
        });
        wire_callbacks(&ui, &state, &shared);

        let app = Self {
            ui,
            state,
            shared,
            ui_rx: Rc::new(ui_rx),
            result_rx: Rc::new(result_rx),
        };
        app.ui.set_data_dir_text(host.data_dir.clone().into());
        app.ui.set_app_version(host.launcher_version.clone().into());
        app.ui.set_windows_mode(host.mc_os == "windows");
        app.ui.set_macos_mode(host.mc_os == "osx");
        app.ui.set_native_frame(host.native_frame);
        app.ui.set_platform_text(
            format!(
                "{} {} · {}",
                display_platform(&host.mc_os),
                host.mc_arch,
                host.os_version
            )
            .into(),
        );
        app.ui.set_status_text("Loading launcher state...".into());
        apply_appearance(&app.ui);
        send_action(&app.ui, &app.shared, json!({"action": "state"}), "state");
        Ok(app)
    }

    #[cfg(test)]
    pub(crate) fn poll_events(&self) {
        poll_impl(
            &self.ui,
            &self.state,
            &self.shared,
            &self.ui_rx,
            &self.result_rx,
        );
    }

    pub(crate) fn run_event_loop(&self) -> Result<()> {
        self.ui
            .run()
            .map_err(|error| anyhow!("Slint event loop failed: {error}"))
    }

    #[cfg(test)]
    fn is_busy(&self) -> bool {
        self.shared.busy.load(Ordering::SeqCst)
    }
}

pub(crate) fn run_gui(rune_source: RuneSource, host: HostInfo) -> Result<()> {
    crate::native::platform::init_windows_gui_identity()
        .map_err(|error| anyhow!("initializing native GUI identity: {error}"))?;
    let app = GuiApp::new(rune_source, host)?;
    let timer = Timer::default();
    let ui_weak = app.ui.as_weak();
    let state = app.state.clone();
    let shared = app.shared.clone();
    let ui_rx = app.ui_rx.clone();
    let result_rx = app.result_rx.clone();
    timer.start(TimerMode::Repeated, Duration::from_millis(40), move || {
        if let Some(ui) = ui_weak.upgrade() {
            poll_impl(&ui, &state, &shared, &ui_rx, &result_rx);
        }
    });
    let result = app.run_event_loop();
    drop(timer);
    result
}

fn worker_main(
    config: WorkerConfig,
    command_rx: Receiver<WorkerCommand>,
    ui_tx: Sender<UiEvent>,
    result_tx: Sender<WorkerResponse>,
) {
    let tokio_runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            for command in command_rx {
                let _ = result_tx.send(WorkerResponse {
                    id: command.id,
                    result: Err(format!("failed to create worker runtime: {error}")),
                });
            }
            return;
        }
    };
    let compiled = host::compile_launcher(&config.rune_source);
    for command in command_rx {
        let result = match &compiled {
            Ok((runtime, unit)) => {
                native_ui::set_sink(ui_tx.clone());
                let request = command.request_json;
                let output = tokio_runtime.block_on(execute_request(
                    runtime.clone(),
                    unit.clone(),
                    &config,
                    request,
                ));
                native_ui::clear_sink();
                output
            }
            Err(error) => Err(format!("{error:#}")),
        };
        if result_tx
            .send(WorkerResponse {
                id: command.id,
                result,
            })
            .is_err()
        {
            break;
        }
    }
}

async fn execute_request(
    runtime: Arc<RuntimeContext>,
    unit: Arc<Unit>,
    config: &WorkerConfig,
    request_json: String,
) -> Result<String, String> {
    let vm = rune::Vm::new(runtime, unit);
    let execution = vm
        .send_execute(
            ["gui", "dispatch"],
            (
                config.data_dir.clone(),
                config.launcher_version.clone(),
                config.launcher_name.clone(),
                config.mc_os.clone(),
                config.mc_arch.clone(),
                config.os_version.clone(),
                request_json,
            ),
        )
        .map_err(|error| format!("starting Rune GUI dispatch failed: {error}"))?;
    let value = execution
        .async_complete()
        .await
        .into_result()
        .map_err(|error| format!("Rune GUI dispatch failed: {error}"))?;
    let response: String = rune::from_value(value)
        .map_err(|error| format!("Rune GUI dispatch must return JSON: {error}"))?;
    Ok(response)
}

fn send_action(ui: &MainWindow, shared: &Arc<Shared>, request: Value, action: &str) -> bool {
    if shared.busy.swap(true, Ordering::SeqCst) {
        ui.set_status_text("Another task is running; cancel it or wait for completion.".into());
        return false;
    }
    let id = shared.next_id.fetch_add(1, Ordering::SeqCst);
    *shared.pending_action.lock().unwrap() = action.to_string();
    shared.pending_id.store(id, Ordering::SeqCst);
    ui.set_busy(true);
    ui.set_progress_visible(false);
    ui.set_progress(0.0);
    if action == "launch" {
        ui.set_launching(true);
    }
    if action == "account_login" || action == "account_reauthenticate" {
        shared.login_cancelled.store(false, Ordering::SeqCst);
        ui.set_status_text("Requesting Microsoft device code...".into());
    } else {
        ui.set_status_text(format!("Working: {action}...").into());
    }
    if let Err(error) = shared.worker_tx.send(WorkerCommand {
        id,
        request_json: request.to_string(),
    }) {
        shared.busy.store(false, Ordering::SeqCst);
        shared.pending_id.store(0, Ordering::SeqCst);
        ui.set_busy(false);
        ui.set_launching(false);
        ui.set_status_text(format!("failed to send GUI request: {error}").into());
        return false;
    }
    true
}

fn poll_impl(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    shared: &Arc<Shared>,
    ui_rx: &Receiver<UiEvent>,
    result_rx: &Receiver<WorkerResponse>,
) {
    let mut log_changed = false;
    let mut reset_search = false;
    loop {
        match ui_rx.try_recv() {
            Ok(UiEvent::Log { stream, line }) => {
                let prefix = if stream == "stderr" { "[stderr] " } else { "" };
                let mut st = state.borrow_mut();
                if st.append_log(&format!("{prefix}{line}\n")) {
                    st.reset_search();
                    reset_search = true;
                }
                log_changed = true;
            }
            Ok(UiEvent::Progress {
                current,
                total,
                message,
            }) => {
                if total > 0 {
                    let ratio = (current as f32 / total as f32).clamp(0.0, 1.0);
                    ui.set_progress(ratio);
                    ui.set_progress_visible(true);
                    if !message.is_empty() {
                        ui.set_status_text(format!("{message} ({current}/{total})").into());
                    }
                } else {
                    ui.set_progress_visible(false);
                    if !message.is_empty() {
                        ui.set_status_text(message.into());
                    }
                }
            }
            Ok(UiEvent::Status { message }) => ui.set_status_text(message.into()),
            Ok(UiEvent::DeviceCode {
                verification_uri,
                user_code,
                expires_in,
            }) => {
                if shared.login_cancelled.load(Ordering::SeqCst) {
                    continue;
                }
                let expires_in = expires_in.clamp(0, 86_400);
                ui.set_login_uri(verification_uri.into());
                ui.set_login_code(user_code.into());
                ui.set_login_error("".into());
                ui.set_login_copy_status("".into());
                ui.set_login_expires_in(expires_in as i32);
                let deadline = if expires_in > 0 {
                    Some(Instant::now() + Duration::from_secs(expires_in as u64))
                } else {
                    None
                };
                *shared.login_deadline.lock().unwrap() = deadline;
                ui.set_login_dialog_open(true);
            }
            Err(TryRecvError::Empty) | Err(TryRecvError::Disconnected) => break,
        }
    }
    {
        let mut deadline = shared.login_deadline.lock().unwrap();
        if ui.get_login_dialog_open() {
            if let Some(target) = *deadline {
                let remaining = target.saturating_duration_since(Instant::now());
                let seconds = remaining.as_secs() + u64::from(remaining.subsec_nanos() > 0);
                ui.set_login_expires_in(seconds.min(i32::MAX as u64) as i32);
                if remaining.is_zero() {
                    *deadline = None;
                    ui.set_login_expires_in(0);
                }
            }
        } else {
            *deadline = None;
        }
    }
    if log_changed {
        let mut st = state.borrow_mut();
        if reset_search {
            ui.set_log_highlight_line(-1);
            ui.set_log_search_status("".into());
            ui.set_log_search_query("".into());
        }
        rebuild_log_display(ui, &mut st);
    }
    while let Ok(response) = result_rx.try_recv() {
        if shared.pending_id.load(Ordering::SeqCst) == response.id {
            handle_response(ui, state, shared, response);
        }
    }
}

fn handle_response(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    shared: &Arc<Shared>,
    response: WorkerResponse,
) {
    shared.busy.store(false, Ordering::SeqCst);
    shared.pending_id.store(0, Ordering::SeqCst);
    let action = std::mem::take(&mut *shared.pending_action.lock().unwrap());
    ui.set_busy(false);
    ui.set_progress_visible(false);
    if action == "launch" {
        ui.set_launching(false);
    }
    match response.result {
        Err(error) => {
            finish_error(ui, state, shared, &action, &error);
        }
        Ok(text) => match serde_json::from_str::<Value>(&text) {
            Err(error) => {
                let message = format!("invalid GUI response for {action}: {error}");
                ui.set_status_text(message.into());
            }
            Ok(value) => {
                if value.get("offline_fallback").and_then(Value::as_bool) == Some(true) {
                    if let Some(state_value) = value.get("state") {
                        apply_state(ui, state, state_value);
                    }
                    let message = value_string(&value, "message");
                    ui.set_offline_fallback_message(message.clone().into());
                    ui.set_offline_fallback_open(true);
                    ui.set_status_text(message.into());
                    return;
                }
                let ok = value.get("ok").and_then(Value::as_bool) == Some(true);
                if ok {
                    let message = value
                        .get("message")
                        .and_then(Value::as_str)
                        .map(ToString::to_string);
                    if let Some(state_value) = value.get("state") {
                        apply_state(ui, state, state_value);
                    }
                    handle_action_success(ui, state, shared, &action, &value, message);
                } else {
                    let error = value
                        .get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("unknown error")
                        .to_string();
                    finish_error(ui, state, shared, &action, &error);
                }
            }
        },
    }
}

fn finish_error(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    shared: &Arc<Shared>,
    action: &str,
    error: &str,
) {
    if action == "loader_versions" {
        ui.set_loader_versions_loading(false);
    }
    if action == "account_login" || action == "account_reauthenticate" {
        *shared.login_deadline.lock().unwrap() = None;
        ui.set_login_expires_in(0);
        ui.set_login_uri("".into());
        ui.set_login_code("".into());
        if shared.login_cancelled.load(Ordering::SeqCst) {
            ui.set_login_dialog_open(false);
            ui.set_login_error("".into());
            ui.set_status_text("Sign-in cancelled.".into());
        } else {
            ui.set_login_error(error.into());
            ui.set_login_dialog_open(true);
            ui.set_status_text(format!("Microsoft sign-in failed: {error}").into());
        }
    } else {
        ui.set_status_text(format!("{action} failed: {error}").into());
    }
    append_console_error(ui, state, error);
}

fn append_console_error(ui: &MainWindow, state: &Rc<RefCell<AppState>>, error: &str) {
    let mut st = state.borrow_mut();
    st.append_log(&format!("error: {error}\n"));
    st.reset_search();
    rebuild_log_display(ui, &mut st);
    ui.set_log_highlight_line(-1);
    ui.set_log_search_status("".into());
}

fn handle_action_success(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    shared: &Arc<Shared>,
    action: &str,
    value: &Value,
    message: Option<String>,
) {
    match action {
        "loader_versions" => {
            apply_loader_versions(ui, value);
            ui.set_status_text(
                message
                    .unwrap_or_else(|| "Loader versions loaded".into())
                    .into(),
            );
        }
        "instance_loader_install" | "instance_loader_remove" | "instance_loader_repair" => {
            if let Some(record) = selected_record(state) {
                ui.set_editor_loader_choice(record.loader.clone().into());
                ui.set_editor_loader_version_choice(record.loader_version.clone().into());
            }
            ui.set_status_text(message.unwrap_or_else(|| "Loader updated".into()).into());
        }
        "java_probe" => {
            if let Some(result) = value.get("result") {
                if let Some(path) = result.get("path").and_then(Value::as_str) {
                    ui.set_config_java_path(path.into());
                }
                let major = result.get("major").and_then(Value::as_i64).unwrap_or(0);
                let version = result.get("version").and_then(Value::as_str).unwrap_or("");
                let arch = result.get("arch").and_then(Value::as_str).unwrap_or("");
                let vendor = result.get("vendor").and_then(Value::as_str).unwrap_or("");
                ui.set_probed_java(format!("Java {major} · {version} · {arch} · {vendor}").into());
            }
            if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
        "logs" => {
            if let Some(logs) = value.get("logs").and_then(Value::as_str) {
                let mut st = state.borrow_mut();
                st.log_buffer = logs.to_string();
                st.reset_search();
                rebuild_log_display(ui, &mut st);
                ui.set_log_highlight_line(-1);
                ui.set_log_search_status("".into());
                ui.set_log_search_query("".into());
            }
            ui.set_status_text("Ready".into());
        }
        "instance_create" => {
            let created = value
                .get("result")
                .and_then(|result| result.get("instance_name"))
                .and_then(Value::as_str)
                .map(ToString::to_string);
            ui.set_create_dialog_open(false);
            ui.set_new_instance_name("".into());
            ui.set_create_loader("Vanilla".into());
            ui.set_create_loader_version("".into());
            ui.set_loader_versions(ModelRc::new(VecModel::from(Vec::new())));
            if let Some(name) = created {
                select_instance_by_name(ui, state, &name, false);
            }
            ui.set_status_text(message.unwrap_or_else(|| "Instance created".into()).into());
        }
        "instance_import" => {
            let imported = ui.get_import_name().trim().to_string();
            ui.set_import_dialog_open(false);
            ui.set_import_name("".into());
            ui.set_import_path("".into());
            if !imported.is_empty() {
                select_instance_by_name(ui, state, &imported, false);
            }
            ui.set_status_text(message.unwrap_or_else(|| "Instance imported".into()).into());
        }
        "instance_copy" => {
            let target = ui.get_copy_target().trim().to_string();
            ui.set_duplicate_dialog_open(false);
            ui.set_copy_target("".into());
            if !target.is_empty() {
                select_instance_by_name(ui, state, &target, false);
            }
            ui.set_status_text(
                message
                    .unwrap_or_else(|| "Instance duplicated".into())
                    .into(),
            );
        }
        "instance_delete" => {
            ui.set_delete_dialog_open(false);
            ui.set_status_text(message.unwrap_or_else(|| "Instance deleted".into()).into());
        }
        "instance_export" => {
            ui.set_export_dialog_open(false);
            ui.set_export_destination("".into());
            ui.set_status_text(message.unwrap_or_else(|| "Instance exported".into()).into());
        }
        "instance_shortcut" => {
            ui.set_shortcut_dialog_open(false);
            ui.set_shortcut_destination("".into());
            ui.set_status_text(message.unwrap_or_else(|| "Shortcut created".into()).into());
        }
        "instance_settings" => {
            ui.set_status_text(
                message
                    .unwrap_or_else(|| "Instance settings saved".into())
                    .into(),
            );
        }
        "config_update" => {
            ui.set_status_text(
                message
                    .unwrap_or_else(|| "Global settings saved".into())
                    .into(),
            );
        }
        "offline_ready" => {
            if let Some(result) = value.get("result") {
                let report = format_offline_report(result);
                let ready = result
                    .get("ready")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let summary = result
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("Offline readiness checked")
                    .to_string();
                ui.set_offline_readiness_report(report.into());
                ui.set_offline_ready(ready);
                ui.set_offline_readiness_text(summary.clone().into());
                ui.set_offline_readiness_open(true);
                ui.set_status_text(summary.into());
            } else if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
        "prepare_offline" => {
            if let Some(result) = value.get("result") {
                let message_text = result
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("Offline preparation complete");
                let java = result.get("java").and_then(Value::as_str).unwrap_or("");
                let verified = result
                    .get("verified")
                    .and_then(|summary| summary.get("verified"))
                    .and_then(Value::as_i64)
                    .unwrap_or(0);
                let total = result
                    .get("verified")
                    .and_then(|summary| summary.get("total"))
                    .and_then(Value::as_i64)
                    .unwrap_or(0);
                let report = format!(
                    "{message_text}\nJava: {java}\nVerified {verified}/{total} managed file(s)."
                );
                ui.set_offline_readiness_report(report.into());
                ui.set_offline_ready(true);
                ui.set_offline_readiness_text(message_text.into());
            }
            if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
        "ui_prefs" => {
            ui.set_status_text("Ready".into());
        }
        "avatar_cache" => {
            if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
        "verify" => {
            if let Some(summary) = value.get("result").and_then(|result| result.get("summary")) {
                let verified = summary.get("verified").and_then(Value::as_i64).unwrap_or(0);
                let total = summary.get("total").and_then(Value::as_i64).unwrap_or(0);
                let missing = summary
                    .get("missing")
                    .and_then(Value::as_array)
                    .map(|items| items.len())
                    .unwrap_or(0);
                let mismatched = summary
                    .get("mismatched")
                    .and_then(Value::as_array)
                    .map(|items| items.len())
                    .unwrap_or(0);
                let mut text = format!("Verified {verified} / {total} managed file(s)");
                if missing > 0 || mismatched > 0 {
                    text.push_str(&format!(" · {missing} missing, {mismatched} mismatched"));
                }
                ui.set_status_text(text.into());
            } else if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
        "plan" => {
            ui.set_status_text(message.unwrap_or_else(|| "Launch plan ready".into()).into());
        }
        "launch" => {
            ui.set_status_text(message.unwrap_or_else(|| "Minecraft exited".into()).into());
        }
        "account_login" | "account_reauthenticate" => {
            *shared.login_deadline.lock().unwrap() = None;
            ui.set_login_expires_in(0);
            ui.set_login_dialog_open(false);
            ui.set_login_uri("".into());
            ui.set_login_code("".into());
            ui.set_login_error("".into());
            ui.set_login_copy_status("".into());
            ui.set_login_target("".into());
            ui.set_login_reauth(false);
            ui.set_status_text(message.unwrap_or_else(|| "Signed in".into()).into());
        }
        "account_refresh" => {
            ui.set_status_text(message.unwrap_or_else(|| "Account refreshed".into()).into());
        }
        "open_url" => {
            // Keep the login dialog's current status visible while the browser opens.
        }
        "open_folder" | "instance_open_folder" => {
            if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
        "state" => {
            ui.set_status_text("Ready".into());
        }
        _ => {
            if let Some(message) = message {
                ui.set_status_text(message.into());
            }
        }
    }
}

fn format_offline_report(result: &Value) -> String {
    let mut lines = Vec::new();
    if let Some(checks) = result.get("checks").and_then(Value::as_array) {
        for check in checks {
            let status = check.get("status").and_then(Value::as_str).unwrap_or("");
            let id = check.get("id").and_then(Value::as_str).unwrap_or("");
            let message = check.get("message").and_then(Value::as_str).unwrap_or("");
            lines.push(format!("[{status}] {id}: {message}"));
        }
    }
    for key in ["missing", "mismatched"] {
        if let Some(items) = result.get(key).and_then(Value::as_array) {
            if !items.is_empty() {
                lines.push(format!("{key}:"));
                for item in items.iter().filter_map(Value::as_str) {
                    lines.push(format!("  {item}"));
                }
            }
        }
    }
    if let Some(message) = result.get("message").and_then(Value::as_str) {
        if !lines.is_empty() {
            lines.push(String::new());
        }
        lines.push(message.to_string());
    }
    lines.join("\n")
}

fn value_string(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

fn value_i32(value: &Value, key: &str) -> i32 {
    value
        .get(key)
        .and_then(Value::as_i64)
        .unwrap_or(0)
        .clamp(i32::MIN as i64, i32::MAX as i64) as i32
}

fn value_i64(value: &Value, key: &str) -> i64 {
    value.get(key).and_then(Value::as_i64).unwrap_or(0)
}

fn display_version_type(kind: &str) -> &str {
    match kind {
        "release" => "Release",
        "snapshot" => "Snapshot",
        "old_beta" => "Old Beta",
        "old_alpha" => "Old Alpha",
        other => other,
    }
}

fn display_platform(platform: &str) -> &str {
    match platform {
        "linux" => "Linux",
        "macos" => "macOS",
        "windows" => "Windows",
        other => other,
    }
}

fn resolve_icon_variant(version_type: &str, loader: &str, icon: &str) -> i32 {
    match icon {
        "release" => 0,
        "snapshot" => 1,
        "modded" => 2,
        "legacy" => 3,
        "lime" => 4,
        "ice" => 5,
        "ember" => 6,
        "violet" => 7,
        "gold" => 8,
        _ if loader == "Fabric" => 9,
        _ if loader == "Quilt" => 10,
        _ if loader == "Forge" => 11,
        _ if loader == "NeoForge" => 12,
        _ if !loader.is_empty() && loader != "Vanilla" => 2,
        _ if version_type == "snapshot" => 1,
        _ if version_type == "release" => 0,
        _ => 3,
    }
}

fn format_timestamp(unix: i64) -> String {
    match chrono::DateTime::from_timestamp(unix, 0) {
        Some(stamp) => stamp
            .with_timezone(&chrono::Local)
            .format("%b %-d, %Y · %H:%M")
            .to_string(),
        None => "Unknown time".to_string(),
    }
}

fn status_text_for(record: &InstanceRecord) -> String {
    if record.last_verified_unix > 0 {
        format!("Verified · {}", format_timestamp(record.last_verified_unix))
    } else {
        "Installed · not verified yet".to_string()
    }
}

fn last_played_text_for(record: &InstanceRecord) -> String {
    if record.last_played_unix > 0 {
        format!("Last played: {}", format_timestamp(record.last_played_unix))
    } else {
        "Never played".to_string()
    }
}

fn format_playtime_duration(secs: i64) -> String {
    let days = secs / 86_400;
    let hours = (secs % 86_400) / 3_600;
    let minutes = (secs % 3_600) / 60;
    let seconds = secs % 60;
    if days > 0 {
        if hours > 0 {
            format!("{days}d {hours}h {minutes}m")
        } else if minutes > 0 {
            format!("{days}d {minutes}m")
        } else {
            format!("{days}d")
        }
    } else if hours > 0 {
        format!("{hours}h {minutes}m")
    } else if minutes > 0 {
        format!("{minutes}m")
    } else {
        format!("{seconds}s")
    }
}

fn playtime_text_for(record: &InstanceRecord) -> String {
    if record.playtime_secs <= 0 {
        return "No playtime recorded".to_string();
    }
    format!(
        "Total playtime: {}",
        format_playtime_duration(record.playtime_secs)
    )
}

fn severity_for_line(line: &str) -> i32 {
    let lower = line.to_lowercase();
    if lower.contains("error")
        || lower.contains("exception")
        || lower.contains("failed")
        || lower.contains("fatal")
        || lower.contains("cancelled")
        || lower.starts_with("panic")
    {
        2
    } else if lower.contains("warn") {
        1
    } else if lower.starts_with("installed")
        || lower.starts_with("verified")
        || lower.starts_with("signed in")
        || lower.starts_with("ready")
        || lower.contains("exited with code 0")
    {
        3
    } else {
        0
    }
}

fn columns_for_width(width: f32) -> usize {
    if !width.is_finite() || width <= 4.0 {
        return 86;
    }
    (((width - LOG_VIEW_PADDING) / LOG_CHAR_WIDTH).floor() as i64).clamp(24, 400) as usize
}

fn wrap_log_line(line: &str, max_chars: usize) -> Vec<String> {
    if max_chars == 0 {
        return vec![line.to_string()];
    }
    let chars: Vec<char> = line.chars().collect();
    if chars.len() <= max_chars {
        return vec![line.to_string()];
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    while start < chars.len() {
        if chars.len() - start <= max_chars {
            out.push(chars[start..].iter().collect());
            break;
        }
        let limit = start + max_chars;
        let mut cut = limit;
        if !chars.get(limit).is_some_and(|ch| ch.is_whitespace()) {
            if let Some(relative) = chars[start..limit]
                .iter()
                .rposition(|ch| ch.is_whitespace())
            {
                if relative > 0 {
                    cut = start + relative;
                }
            }
        }
        if cut <= start {
            cut = limit;
        }
        out.push(chars[start..cut].iter().collect());
        start = cut;
        while start < chars.len() && chars[start] == ' ' {
            start += 1;
        }
    }
    out
}

fn rebuild_log_display(ui: &MainWindow, state: &mut AppState) {
    let wrap = ui.get_log_wrap_lines();
    let cols = columns_for_width(state.log_view_width);
    state.log_wrap_cols = cols;
    let mut visual = Vec::new();
    for (raw_index, raw) in state.log_buffer.lines().enumerate() {
        let severity = severity_for_line(raw);
        let segments = if wrap {
            wrap_log_line(raw, cols)
        } else {
            vec![raw.to_string()]
        };
        for segment in segments {
            visual.push(VisualLine {
                text: segment,
                severity,
                raw_line: raw_index,
            });
        }
    }
    let max_chars = visual
        .iter()
        .map(|line| line.text.chars().count())
        .max()
        .unwrap_or(0);
    let content_width = ((max_chars as f32 * LOG_CHAR_WIDTH) + LOG_VIEW_PADDING).max(80.0);
    let items: Vec<LogLineItem> = visual
        .iter()
        .enumerate()
        .map(|(index, line)| LogLineItem {
            index: index as i32,
            text: line.text.clone().into(),
            severity: line.severity,
        })
        .collect();
    ui.set_log_lines(ModelRc::new(VecModel::from(items)));
    ui.set_log_content_width_px(content_width);
    ui.set_log_text(state.log_buffer.clone().into());
    state.log_visual_lines = visual;
}

fn apply_versions(ui: &MainWindow, state: &AppState) {
    let filter = ui.get_version_filter().to_lowercase();
    let release_only = ui.get_release_only();
    let filtered: Vec<VersionItem> = state
        .versions
        .iter()
        .filter(|version| !release_only || version.kind == "release")
        .filter(|version| filter.is_empty() || version.id.to_lowercase().contains(&filter))
        .map(|version| VersionItem {
            id: version.id.clone().into(),
            kind: version.kind.clone().into(),
            release_time: version.release_time.clone().into(),
        })
        .collect();
    ui.set_versions(ModelRc::new(VecModel::from(filtered)));
}

fn instance_item(record: &InstanceRecord, selected: bool) -> InstanceItem {
    InstanceItem {
        name: record.name.clone().into(),
        version_id: record.version_id.clone().into(),
        version_type: record.version_type.clone().into(),
        group: record.group.clone().into(),
        loader: record.loader.clone().into(),
        loader_version: record.loader_version.clone().into(),
        main_class: record.main_class.clone().into(),
        java_required: record.java_required,
        java_path: record.java_path.clone().into(),
        java_major: record.java_major,
        jvm_args: record.jvm_args.join("\n").into(),
        window_width: record.window_width,
        window_height: record.window_height,
        icon_variant: record.icon_variant,
        selected,
        status_text: status_text_for(record).into(),
        last_played_text: last_played_text_for(record).into(),
        playtime_text: playtime_text_for(record).into(),
    }
}

fn apply_instances(ui: &MainWindow, state: &Rc<RefCell<AppState>>) {
    let st = state.borrow();
    let selected_name = st.selected_instance.clone();
    let make = |filter: Option<&str>| -> Vec<InstanceItem> {
        st.instances
            .iter()
            .filter(|record| filter.is_none_or(|group| record.group == group))
            .map(|record| {
                instance_item(
                    record,
                    selected_name.as_deref() == Some(record.name.as_str()),
                )
            })
            .collect()
    };
    ui.set_all_instances(ModelRc::new(VecModel::from(make(None))));
    ui.set_release_instances(ModelRc::new(VecModel::from(make(Some("Release")))));
    ui.set_snapshot_instances(ModelRc::new(VecModel::from(make(Some("Snapshots")))));
    ui.set_other_instances(ModelRc::new(VecModel::from(make(Some("Other")))));
}

fn apply_selected_instance(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    index: Option<usize>,
    clear_quick_play: bool,
) {
    let record = {
        let mut st = state.borrow_mut();
        let record = index.and_then(|idx| st.instances.get(idx).cloned());
        st.selected_instance = record.as_ref().map(|record| record.name.clone());
        record
    };
    match record {
        Some(record) => {
            let index = state
                .borrow()
                .instances
                .iter()
                .position(|item| item.name == record.name)
                .unwrap_or(0) as i32;
            ui.set_selected_instance(index);
            ui.set_selected_name(record.name.clone().into());
            ui.set_selected_version(record.version_id.clone().into());
            ui.set_selected_type(display_version_type(&record.version_type).into());
            ui.set_selected_loader(record.loader.clone().into());
            ui.set_selected_loader_version(record.loader_version.clone().into());
            ui.set_editor_loader_choice(record.loader.clone().into());
            ui.set_editor_loader_version_choice(record.loader_version.clone().into());
            ui.set_selected_main_class(record.main_class.clone().into());
            ui.set_selected_assets_index_id(record.assets_index_id.clone().into());
            ui.set_selected_java_required(record.java_required);
            ui.set_selected_java_path(record.java_path.clone().into());
            ui.set_selected_java_major(record.java_major);
            ui.set_selected_status_text(status_text_for(&record).into());
            ui.set_selected_last_played_text(last_played_text_for(&record).into());
            ui.set_selected_playtime_text(playtime_text_for(&record).into());
            ui.set_selected_icon_variant(record.icon_variant);
            ui.set_instance_icon(record.icon.clone().into());
            ui.set_instance_java_path(record.java_path.clone().into());
            ui.set_instance_jvm_args(record.jvm_args.join("\n").into());
            ui.set_instance_window_width(record.window_width.to_string().into());
            ui.set_instance_window_height(record.window_height.to_string().into());
            if clear_quick_play {
                ui.set_quick_server("".into());
                ui.set_quick_world("".into());
            }
        }
        None => {
            ui.set_selected_instance(-1);
            ui.set_selected_name("".into());
            ui.set_selected_version("".into());
            ui.set_selected_type("".into());
            ui.set_selected_loader("Vanilla".into());
            ui.set_selected_loader_version("".into());
            ui.set_editor_loader_choice("Vanilla".into());
            ui.set_editor_loader_version_choice("".into());
            ui.set_selected_main_class("".into());
            ui.set_selected_assets_index_id("".into());
            ui.set_selected_java_required(0);
            ui.set_selected_java_path("".into());
            ui.set_selected_java_major(0);
            ui.set_selected_status_text("".into());
            ui.set_selected_last_played_text("".into());
            ui.set_selected_playtime_text("".into());
            ui.set_selected_icon_variant(0);
            ui.set_instance_icon("auto".into());
            ui.set_instance_java_path("".into());
            ui.set_instance_jvm_args("".into());
            ui.set_instance_window_width("0".into());
            ui.set_instance_window_height("0".into());
            ui.set_quick_server("".into());
            ui.set_quick_world("".into());
        }
    }
    apply_instances(ui, state);
}

fn apply_state(ui: &MainWindow, state: &Rc<RefCell<AppState>>, value: &Value) {
    let previous_selection;
    let selected_index;
    let selected_name;
    let mut config_values: Option<Value> = None;
    {
        let mut st = state.borrow_mut();
        previous_selection = st.selected_instance.clone();
        st.instances.clear();
        if let Some(items) = value.get("instances").and_then(Value::as_array) {
            for item in items {
                let jvm_args = item
                    .get("jvm_args")
                    .and_then(Value::as_array)
                    .map(|args| {
                        args.iter()
                            .filter_map(Value::as_str)
                            .map(ToString::to_string)
                            .collect::<Vec<_>>()
                    })
                    .unwrap_or_default();
                let name = value_string(item, "name");
                let version_type = value_string(item, "version_type");
                let loader = match value_string(item, "loader").as_str() {
                    "" => "Vanilla".to_string(),
                    loader => loader.to_string(),
                };
                let icon = match value_string(item, "icon").as_str() {
                    "" => "auto".to_string(),
                    icon => icon.to_string(),
                };
                let icon_variant = resolve_icon_variant(&version_type, &loader, &icon);
                let group = match value_string(item, "group").as_str() {
                    "Release" => "Release".to_string(),
                    "Snapshots" => "Snapshots".to_string(),
                    "Other" => "Other".to_string(),
                    _ if version_type == "release" => "Release".to_string(),
                    _ if version_type == "snapshot" => "Snapshots".to_string(),
                    _ => "Other".to_string(),
                };
                st.instances.push(InstanceRecord {
                    name,
                    version_id: value_string(item, "version_id"),
                    version_type,
                    group,
                    loader,
                    loader_version: value_string(item, "loader_version"),
                    main_class: value_string(item, "main_class"),
                    assets_index_id: value_string(item, "assets_index_id"),
                    java_required: value_i32(item, "java_required"),
                    java_path: value_string(item, "java_path"),
                    java_major: value_i32(item, "java_major"),
                    jvm_args,
                    window_width: value_i32(item, "window_width"),
                    window_height: value_i32(item, "window_height"),
                    icon,
                    icon_variant,
                    last_played_unix: value_i64(item, "last_played_unix"),
                    playtime_secs: value_i64(item, "playtime_secs"),
                    last_verified_unix: value_i64(item, "last_verified_unix"),
                });
            }
        }
        st.versions.clear();
        if let Some(versions) = value
            .get("versions")
            .and_then(|v| v.get("versions"))
            .and_then(Value::as_array)
        {
            for item in versions {
                st.versions.push(VersionRecord {
                    id: value_string(item, "id"),
                    kind: value_string(item, "type"),
                    release_time: value_string(item, "release_time"),
                });
            }
        }
        st.java.clear();
        if let Some(items) = value.get("java").and_then(Value::as_array) {
            for item in items {
                st.java.push(JavaRecord {
                    path: value_string(item, "path"),
                    major: value_i32(item, "major"),
                    version: value_string(item, "version"),
                    vendor: value_string(item, "vendor"),
                    arch: value_string(item, "arch"),
                    managed: item
                        .get("managed")
                        .and_then(Value::as_bool)
                        .unwrap_or(false),
                    healthy: item.get("healthy").and_then(Value::as_bool).unwrap_or(true),
                });
            }
        }
        st.accounts.clear();
        if let Some(account) = value.get("account") {
            if let Some(items) = account.get("accounts").and_then(Value::as_array) {
                for item in items {
                    st.accounts.push(AccountRecord {
                        uuid: value_string(item, "uuid"),
                        account_id: value_string(item, "account_id"),
                        account_type: value_string(item, "account_type"),
                        name: value_string(item, "name"),
                        active: item.get("active").and_then(Value::as_bool).unwrap_or(false),
                        status: value_string(item, "status"),
                        offline_eligible: item
                            .get("offline_eligible")
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        offline_state: value_string(item, "offline_state"),
                        offline_reason: value_string(item, "offline_reason"),
                        owned_minecraft: item
                            .get("owned_minecraft")
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        needs_reauth: item
                            .get("needs_reauth")
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        avatar_path: value_string(item, "avatar"),
                    });
                }
            }
        }
        selected_index = previous_selection
            .as_deref()
            .and_then(|name| st.instances.iter().position(|record| record.name == name))
            .or_else(|| {
                if st.instances.is_empty() {
                    None
                } else {
                    Some(0)
                }
            });
        selected_name = selected_index.map(|idx| st.instances[idx].name.clone());
        st.selected_instance = selected_name.clone();
        if let Some(config) = value.get("config") {
            config_values = Some(config.clone());
        }
    }

    ui.set_data_dir_text(value_string(value, "data_dir").into());
    let launcher_version = value_string(value, "launcher_version");
    if !launcher_version.is_empty() {
        ui.set_app_version(launcher_version.into());
    }
    let platform = value_string(value, "platform");
    let arch = value_string(value, "arch");
    let os_version = value_string(value, "os_version");
    if !platform.is_empty() {
        ui.set_platform_text(
            format!("{} {} · {}", display_platform(&platform), arch, os_version).into(),
        );
    }
    let latest_release = value
        .get("versions")
        .and_then(|versions| versions.get("latest_release"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    ui.set_latest_release(latest_release.clone().into());
    if ui.get_create_version().is_empty() && !latest_release.is_empty() {
        ui.set_create_version(latest_release.into());
    }

    if let Some(account) = value.get("account") {
        let signed_in = account
            .get("signed_in")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        ui.set_signed_in(signed_in);
        ui.set_account_name(value_string(account, "name").into());
        ui.set_account_uuid(value_string(account, "uuid").into());
        ui.set_account_type(value_string(account, "account_type").into());
        ui.set_account_status(value_string(account, "status").into());
        ui.set_account_owned(
            account
                .get("owned_minecraft")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        );
        ui.set_account_needs_reauth(
            account
                .get("needs_reauth")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        );
        ui.set_account_offline_eligible(
            account
                .get("offline_eligible")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        );
        ui.set_account_offline_reason(value_string(account, "offline_reason").into());
    }
    let account_items: Vec<AccountItem> = state
        .borrow()
        .accounts
        .iter()
        .map(|account| {
            let head = load_avatar_head(&account.avatar_path);
            AccountItem {
                uuid: account.uuid.clone().into(),
                account_id: account.account_id.clone().into(),
                account_type: account.account_type.clone().into(),
                name: account.name.clone().into(),
                active: account.active,
                status: account.status.clone().into(),
                offline_eligible: account.offline_eligible,
                offline_state: account.offline_state.clone().into(),
                offline_reason: account.offline_reason.clone().into(),
                owned_minecraft: account.owned_minecraft,
                needs_reauth: account.needs_reauth,
                avatar: head.clone().unwrap_or_default(),
                has_avatar: head.is_some(),
                avatar_variant: avatar_fallback_variant(&account.name, &account.uuid),
            }
        })
        .collect();
    ui.set_accounts(ModelRc::new(VecModel::from(account_items)));
    if let Some(active) = state
        .borrow()
        .accounts
        .iter()
        .find(|account| account.active)
        .cloned()
    {
        let head = load_avatar_head(&active.avatar_path);
        ui.set_account_avatar(head.clone().unwrap_or_default());
        ui.set_account_has_avatar(head.is_some());
        ui.set_account_avatar_variant(avatar_fallback_variant(&active.name, &active.uuid));
    } else {
        ui.set_account_avatar(slint::Image::default());
        ui.set_account_has_avatar(false);
        ui.set_account_avatar_variant(0);
    }

    if let Some(config) = config_values {
        ui.set_config_manifest_url(value_string(&config, "manifest_url").into());
        ui.set_config_resource_url(value_string(&config, "resource_base_url").into());
        ui.set_config_client_id(value_string(&config, "microsoft_client_id").into());
        ui.set_config_java_path(value_string(&config, "java_path").into());
        let jvm_args = config
            .get("jvm_args")
            .and_then(Value::as_array)
            .map(|args| {
                args.iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join("\n")
            })
            .unwrap_or_default();
        ui.set_config_jvm_args(jvm_args.into());
        ui.set_config_concurrency(
            config
                .get("download_concurrency")
                .and_then(Value::as_i64)
                .unwrap_or(16)
                .to_string()
                .into(),
        );
        ui.set_config_retries(
            config
                .get("download_retries")
                .and_then(Value::as_i64)
                .unwrap_or(3)
                .to_string()
                .into(),
        );
        ui.set_config_http_timeout(
            config
                .get("http_timeout_secs")
                .and_then(Value::as_i64)
                .unwrap_or(30)
                .to_string()
                .into(),
        );
        ui.set_config_download_timeout(
            config
                .get("download_timeout_secs")
                .and_then(Value::as_i64)
                .unwrap_or(300)
                .to_string()
                .into(),
        );
        ui.set_config_verify_on_launch(
            config
                .get("verify_on_launch")
                .and_then(Value::as_bool)
                .unwrap_or(true),
        );
        let offline_mode = config
            .get("offline_mode")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        ui.set_config_offline_mode(offline_mode);
        ui.set_offline_mode(offline_mode);
        ui.set_java_auto_install(
            config
                .get("java_auto_install")
                .and_then(Value::as_bool)
                .unwrap_or(true),
        );
        ui.set_list_view(value_string(&config, "ui_instance_view") == "list");
        ui.set_group_instances(
            config
                .get("ui_group_instances")
                .and_then(Value::as_bool)
                .unwrap_or(true),
        );
        let theme_mode = match value_string(&config, "ui_theme").as_str() {
            "light" => "light",
            "system" => "system",
            _ => "dark",
        };
        ui.set_theme_mode(theme_mode.into());
        let accent = value_string(&config, "ui_accent");
        ui.set_accent_color(if parse_hex_color(&accent).is_some() {
            accent.into()
        } else {
            "#92e358".into()
        });
        ui.set_watermark_enabled(
            config
                .get("ui_watermark")
                .and_then(Value::as_bool)
                .unwrap_or(true),
        );
        ui.set_transparency_enabled(
            config
                .get("ui_transparency")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        );
    }
    apply_appearance(ui);

    let java_items: Vec<JavaItem> = state
        .borrow()
        .java
        .iter()
        .map(|record| JavaItem {
            path: record.path.clone().into(),
            major: record.major,
            version: record.version.clone().into(),
            vendor: record.vendor.clone().into(),
            arch: record.arch.clone().into(),
            managed: record.managed,
            healthy: record.healthy,
        })
        .collect();
    ui.set_java_list(ModelRc::new(VecModel::from(java_items)));
    apply_versions(ui, &state.borrow());

    let selection_changed = previous_selection.as_deref() != selected_name.as_deref();
    apply_selected_instance(ui, state, selected_index, selection_changed);
}

fn select_instance_by_name(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    name: &str,
    clear_quick_play: bool,
) {
    let index = state
        .borrow()
        .instances
        .iter()
        .position(|record| record.name == name);
    if let Some(index) = index {
        apply_selected_instance(ui, state, Some(index), clear_quick_play);
    }
}

fn selected_name(state: &Rc<RefCell<AppState>>) -> Option<String> {
    state.borrow().selected_instance.clone()
}

fn selected_record(state: &Rc<RefCell<AppState>>) -> Option<InstanceRecord> {
    let st = state.borrow();
    let name = st.selected_instance.as_deref()?;
    st.instances
        .iter()
        .find(|record| record.name == name)
        .cloned()
}

fn request_loader_versions(
    ui: &MainWindow,
    shared: &Arc<Shared>,
    mc_version: &str,
    loader: &str,
    stable: bool,
) {
    if mc_version.is_empty() || loader.is_empty() || loader == "Vanilla" {
        ui.set_loader_versions(ModelRc::new(VecModel::from(Vec::new())));
        ui.set_loader_versions_loading(false);
        return;
    }
    ui.set_loader_versions_loading(true);
    let sent = send_action(
        ui,
        shared,
        json!({
            "action": "loader_versions",
            "loader": loader,
            "minecraft_version": mc_version,
            "stable": stable,
        }),
        "loader_versions",
    );
    if !sent {
        ui.set_loader_versions_loading(false);
    }
}

fn refresh_active_loader_versions(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    shared: &Arc<Shared>,
) {
    let stable = ui.get_loader_stable_only();
    if ui.get_create_dialog_open() {
        let mc_version = ui.get_create_version().to_string();
        let loader = ui.get_create_loader().to_string();
        request_loader_versions(ui, shared, &mc_version, &loader, stable);
        return;
    }
    if ui.get_editor_section().as_str() == "version" {
        if let Some(record) = selected_record(state) {
            let loader = ui.get_editor_loader_choice().to_string();
            request_loader_versions(ui, shared, &record.version_id, &loader, stable);
        }
    }
}

fn apply_loader_versions(ui: &MainWindow, value: &Value) {
    let versions = value
        .get("result")
        .and_then(|result| result.get("versions"))
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|item| {
                    let version = value_string(item, "version");
                    if version.is_empty() {
                        return None;
                    }
                    Some(LoaderVersionItem {
                        version: version.into(),
                        stable: item.get("stable").and_then(Value::as_bool).unwrap_or(false),
                        loader: value_string(item, "loader").into(),
                    })
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let chosen = versions
        .iter()
        .find(|item| item.stable)
        .or_else(|| versions.first())
        .map(|item| item.version.to_string())
        .unwrap_or_default();
    let create_open = ui.get_create_dialog_open();
    if create_open {
        let current = ui.get_create_loader_version().to_string();
        let exists = versions.iter().any(|item| item.version.as_str() == current);
        if !exists {
            ui.set_create_loader_version(chosen.into());
        }
    } else {
        let current = ui.get_editor_loader_version_choice().to_string();
        let exists = versions.iter().any(|item| item.version.as_str() == current);
        if current.is_empty()
            || (!exists
                && !versions.is_empty()
                && !current.is_empty()
                && current != ui.get_selected_loader_version().as_str())
        {
            ui.set_editor_loader_version_choice(chosen.into());
        }
    }
    ui.set_loader_versions(ModelRc::new(VecModel::from(versions)));
    ui.set_loader_versions_loading(false);
}

fn parse_lines(text: &str) -> Vec<String> {
    text.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(ToString::to_string)
        .collect()
}

fn parse_i64_field(ui: &MainWindow, value: &str, label: &str) -> Option<i64> {
    match value.trim().parse::<i64>() {
        Ok(number) => Some(number),
        Err(_) => {
            ui.set_status_text(format!("{label} must be an integer").into());
            None
        }
    }
}

fn load_logs_for_selected(ui: &MainWindow, state: &Rc<RefCell<AppState>>, shared: &Arc<Shared>) {
    if let Some(name) = selected_name(state) {
        send_action(
            ui,
            shared,
            json!({"action": "logs", "name": name, "max_bytes": 131072}),
            "logs",
        );
    }
}

fn clear_console(ui: &MainWindow, state: &Rc<RefCell<AppState>>) {
    let mut st = state.borrow_mut();
    st.log_buffer.clear();
    st.reset_search();
    rebuild_log_display(ui, &mut st);
    ui.set_log_highlight_line(-1);
    ui.set_log_search_status("".into());
    ui.set_log_search_query("".into());
}

fn handle_log_find_next(ui: &MainWindow, state: &Rc<RefCell<AppState>>, query: &str) {
    let query = query.trim();
    if query.is_empty() {
        ui.set_log_search_status("Enter search text".into());
        ui.set_log_highlight_line(-1);
        return;
    }
    let (status, visual_index) = {
        let mut st = state.borrow_mut();
        if st.search_query != query {
            st.search_query = query.to_string();
            st.search_matches.clear();
            st.search_next = 0;
            let needle = query.to_lowercase();
            let mut matches = Vec::new();
            for (raw_index, line) in st.log_buffer.lines().enumerate() {
                let lower = line.to_lowercase();
                let mut search_from = 0usize;
                while search_from < lower.len() {
                    if let Some(relative) = lower[search_from..].find(&needle) {
                        matches.push(raw_index);
                        search_from += relative + needle.len().max(1);
                    } else {
                        break;
                    }
                }
            }
            st.search_matches = matches;
        }
        if st.search_matches.is_empty() {
            ui.set_log_highlight_line(-1);
            ("No matches".to_string(), None)
        } else {
            let index = st.search_next % st.search_matches.len();
            st.search_next = (index + 1) % st.search_matches.len();
            let raw_line = st.search_matches[index];
            let visual_index = st
                .log_visual_lines
                .iter()
                .position(|line| line.raw_line == raw_line)
                .unwrap_or(0);
            (
                format!("{} of {}", index + 1, st.search_matches.len()),
                Some(visual_index),
            )
        }
    };
    ui.set_log_search_status(status.into());
    if let Some(index) = visual_index {
        ui.set_log_highlight_line(index as i32);
        ui.set_log_scroll_line(index as i32);
        ui.set_log_scroll_request(ui.get_log_scroll_request().wrapping_add(1));
    }
}

fn handle_log_width_changed(ui: &MainWindow, state: &Rc<RefCell<AppState>>, width: f32) {
    if !width.is_finite() || width <= 4.0 {
        return;
    }
    let Ok(mut st) = state.try_borrow_mut() else {
        return;
    };
    if (st.log_view_width - width).abs() < 2.0 {
        return;
    }
    st.log_view_width = width;
    let new_cols = columns_for_width(width);
    if new_cols != st.log_wrap_cols && ui.get_log_wrap_lines() {
        rebuild_log_display(ui, &mut st);
    } else {
        st.log_wrap_cols = new_cols;
    }
}

fn wire_callbacks(ui: &MainWindow, state: &Rc<RefCell<AppState>>, shared: &Arc<Shared>) {
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_refresh_state(move || {
            if let Some(ui) = weak.upgrade() {
                send_action(&ui, &shared, json!({"action": "state"}), "state");
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_refresh_versions(move || {
            if let Some(ui) = weak.upgrade() {
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "refresh_versions"}),
                    "refresh_versions",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_refresh_java(move || {
            if let Some(ui) = weak.upgrade() {
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "java_discover"}),
                    "java_discover",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_probe_java(move || {
            if let Some(ui) = weak.upgrade() {
                let path = ui.get_config_java_path().trim().to_string();
                if path.is_empty() {
                    ui.set_status_text("Enter or select a Java path first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "java_probe", "path": path}),
                    "java_probe",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_set_global_java(move || {
            if let Some(ui) = weak.upgrade() {
                let path = ui.get_config_java_path().trim().to_string();
                if path.is_empty() {
                    ui.set_status_text("Enter or select a Java path first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "config_update", "config": {"java_path": path}}),
                    "config_update",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_install_java(move || {
            if let Some(ui) = weak.upgrade() {
                let text = ui.get_java_install_major().trim().to_string();
                let Ok(major) = text.parse::<i64>() else {
                    ui.set_status_text("Enter a Java major version such as 21.".into());
                    return;
                };
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "java_install", "major": major}),
                    "java_install",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_repair_java(move || {
            if let Some(ui) = weak.upgrade() {
                let path = ui.get_config_java_path().trim().to_string();
                if path.is_empty() {
                    ui.set_status_text("Select a managed Java runtime first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "java_repair", "path": path}),
                    "java_repair",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_remove_java(move || {
            if let Some(ui) = weak.upgrade() {
                let path = ui.get_config_java_path().trim().to_string();
                if path.is_empty() {
                    ui.set_status_text("Select a managed Java runtime first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "java_remove", "path": path}),
                    "java_remove",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_toggle_view_mode(move || {
            if let Some(ui) = weak.upgrade() {
                let next = !ui.get_list_view();
                let view = if next { "list" } else { "grid" };
                if send_action(
                    &ui,
                    &shared,
                    json!({"action": "config_update", "config": {"ui_instance_view": view}}),
                    "ui_prefs",
                ) {
                    ui.set_list_view(next);
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_toggle_group_mode(move || {
            if let Some(ui) = weak.upgrade() {
                let next = !ui.get_group_instances();
                if send_action(
                    &ui,
                    &shared,
                    json!({"action": "config_update", "config": {"ui_group_instances": next}}),
                    "ui_prefs",
                ) {
                    ui.set_group_instances(next);
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_select_instance_by_name(move |name| {
            if let Some(ui) = weak.upgrade() {
                let name = name.to_string();
                let clear_quick =
                    state.borrow().selected_instance.as_deref() != Some(name.as_str());
                select_instance_by_name(&ui, &state, &name, clear_quick);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_navigate_instance(move |dx, dy| {
            if let Some(ui) = weak.upgrade() {
                let instances_len = state.borrow().instances.len();
                if instances_len == 0 {
                    return;
                }
                let current = state
                    .borrow()
                    .selected_instance
                    .as_ref()
                    .and_then(|name| {
                        state
                            .borrow()
                            .instances
                            .iter()
                            .position(|record| &record.name == name)
                    })
                    .unwrap_or(0);
                let window = ui.window();
                let logical_width = window.size().width as f32 / window.scale_factor().max(0.5);
                let library_width = (logical_width * 0.7 - 48.0).max(120.0);
                let columns = if ui.get_list_view() {
                    1
                } else {
                    ((library_width / 110.0).floor() as i32).max(1)
                };
                let step = if dx != 0 {
                    dx
                } else if dy != 0 {
                    dy * columns
                } else {
                    0
                };
                let next = (current as i32 + step).clamp(0, instances_len as i32 - 1) as usize;
                let changed = Some(next) != Some(current);
                apply_selected_instance(&ui, &state, Some(next), changed);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_select_version(move |id| {
            if let Some(ui) = weak.upgrade() {
                ui.set_create_version(id);
                ui.set_create_loader_version("".into());
                if ui.get_create_dialog_open() {
                    let loader = ui.get_create_loader().to_string();
                    if loader != "Vanilla" {
                        let mc_version = ui.get_create_version().to_string();
                        let stable = ui.get_loader_stable_only();
                        request_loader_versions(&ui, &shared, &mc_version, &loader, stable);
                    }
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_select_loader(move |name| {
            if let Some(ui) = weak.upgrade() {
                let name = name.to_string();
                ui.set_create_loader(name.clone().into());
                ui.set_create_loader_version("".into());
                let mc_version = ui.get_create_version().to_string();
                let stable = ui.get_loader_stable_only();
                request_loader_versions(&ui, &shared, &mc_version, &name, stable);
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_select_loader_version(move |version| {
            if let Some(ui) = weak.upgrade() {
                ui.set_create_loader_version(version);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_loader_stable_only_changed(move |value| {
            if let Some(ui) = weak.upgrade() {
                ui.set_loader_stable_only(value);
                refresh_active_loader_versions(&ui, &state, &shared);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_create_dialog_opened(move || {
            if let Some(ui) = weak.upgrade() {
                ui.set_create_loader_version("".into());
                let loader = ui.get_create_loader().to_string();
                if loader != "Vanilla" {
                    let mc_version = ui.get_create_version().to_string();
                    let stable = ui.get_loader_stable_only();
                    request_loader_versions(&ui, &shared, &mc_version, &loader, stable);
                } else {
                    ui.set_loader_versions(ModelRc::new(VecModel::from(Vec::new())));
                    ui.set_loader_versions_loading(false);
                }
                let _ = &state;
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_version_filter_changed(move |text| {
            if let Some(ui) = weak.upgrade() {
                ui.set_version_filter(text);
                apply_versions(&ui, &state.borrow());
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_release_only_changed(move |value| {
            if let Some(ui) = weak.upgrade() {
                ui.set_release_only(value);
                apply_versions(&ui, &state.borrow());
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_create_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let name = ui.get_new_instance_name().trim().to_string();
                let version = ui.get_create_version().trim().to_string();
                let java = ui.get_create_java_path().trim().to_string();
                let loader = ui.get_create_loader().to_string();
                let loader_version = ui.get_create_loader_version().trim().to_string();
                if name.is_empty() || version.is_empty() {
                    ui.set_status_text("Enter an instance name and select a version.".into());
                    return;
                }
                if loader != "Vanilla" && loader_version.is_empty() {
                    ui.set_status_text("Select a compatible loader version.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "instance_create",
                        "name": name,
                        "version_id": version,
                        "java_path": java,
                        "loader": loader,
                        "loader_version": loader_version,
                    }),
                    "instance_create",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_import_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let name = ui.get_import_name().trim().to_string();
                let source = ui.get_import_path().trim().to_string();
                if name.is_empty() || source.is_empty() {
                    ui.set_status_text("Enter an import name and source directory.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_import", "name": name, "source": source}),
                    "instance_import",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_copy_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(source) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let target = ui.get_copy_target().trim().to_string();
                if target.is_empty() {
                    ui.set_status_text("Enter a target instance name.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_copy", "source": source, "target": target}),
                    "instance_copy",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_confirm_delete(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_delete", "name": name}),
                    "instance_delete",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_export_instance_submit(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let destination = ui.get_export_destination().trim().to_string();
                if destination.is_empty() {
                    ui.set_status_text("Enter an export destination directory.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_export", "name": name, "destination": destination}),
                    "instance_export",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_create_shortcut_submit(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let destination = ui.get_shortcut_destination().trim().to_string();
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_shortcut", "name": name, "destination": destination}),
                    "instance_shortcut",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_save_instance_settings(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let width_text = ui.get_instance_window_width().to_string();
                let height_text = ui.get_instance_window_height().to_string();
                let Some(width) = parse_i64_field(&ui, &width_text, "width") else {
                    return;
                };
                let Some(height) = parse_i64_field(&ui, &height_text, "height") else {
                    return;
                };
                let jvm_args = parse_lines(&ui.get_instance_jvm_args());
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "instance_settings",
                        "name": name,
                        "java_path": ui.get_instance_java_path().trim(),
                        "jvm_args": jvm_args,
                        "window_width": width,
                        "window_height": height,
                        "icon": ui.get_instance_icon().to_string(),
                    }),
                    "instance_settings",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_save_global_settings(move || {
            if let Some(ui) = weak.upgrade() {
                let concurrency_text = ui.get_config_concurrency().to_string();
                let retries_text = ui.get_config_retries().to_string();
                let http_text = ui.get_config_http_timeout().to_string();
                let download_text = ui.get_config_download_timeout().to_string();
                let Some(concurrency) =
                    parse_i64_field(&ui, &concurrency_text, "download concurrency")
                else {
                    return;
                };
                let Some(retries) = parse_i64_field(&ui, &retries_text, "download retries") else {
                    return;
                };
                let Some(http_timeout) = parse_i64_field(&ui, &http_text, "HTTP timeout") else {
                    return;
                };
                let Some(download_timeout) =
                    parse_i64_field(&ui, &download_text, "download timeout")
                else {
                    return;
                };
                let config = json!({
                    "manifest_url": ui.get_config_manifest_url().trim(),
                    "resource_base_url": ui.get_config_resource_url().trim(),
                    "download_concurrency": concurrency,
                    "download_retries": retries,
                    "http_timeout_secs": http_timeout,
                    "download_timeout_secs": download_timeout,
                    "java_path": ui.get_config_java_path().trim(),
                    "java_auto_install": ui.get_java_auto_install(),
                    "microsoft_client_id": ui.get_config_client_id().trim(),
                    "jvm_args": parse_lines(&ui.get_config_jvm_args()),
                    "verify_on_launch": ui.get_config_verify_on_launch(),
                    "offline_mode": ui.get_config_offline_mode(),
                    "ui_instance_view": if ui.get_list_view() { "list" } else { "grid" },
                    "ui_group_instances": ui.get_group_instances(),
                    "ui_theme": ui.get_theme_mode().to_string(),
                    "ui_accent": ui.get_accent_color().to_string(),
                    "ui_watermark": ui.get_watermark_enabled(),
                    "ui_transparency": ui.get_transparency_enabled(),
                });
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "config_update", "config": config}),
                    "config_update",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_verify_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "verify", "name": name}),
                    "verify",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_preview_launch(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                clear_console(&ui, &state);
                ui.set_current_view(1);
                ui.set_editor_section("log".into());
                ui.set_launch_options_open(false);
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "plan",
                        "name": name,
                        "server": ui.get_quick_server().trim(),
                        "world": ui.get_quick_world().trim(),
                    }),
                    "plan",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_launch_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let server = ui.get_quick_server().trim().to_string();
                let world = ui.get_quick_world().trim().to_string();
                if !server.is_empty() && !world.is_empty() {
                    ui.set_status_text(
                        "Server and world quick play cannot be used together.".into(),
                    );
                    return;
                }
                clear_console(&ui, &state);
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "launch",
                        "name": name,
                        "server": server,
                        "world": world,
                    }),
                    "launch",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_open_instance_folder(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_open_folder", "name": name}),
                    "instance_open_folder",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_open_data_folder(move || {
            if let Some(ui) = weak.upgrade() {
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "open_folder", "scope": "data"}),
                    "open_folder",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_open_instances_folder(move || {
            if let Some(ui) = weak.upgrade() {
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "open_folder", "scope": "instances"}),
                    "open_folder",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_load_logs(move || {
            if let Some(ui) = weak.upgrade() {
                load_logs_for_selected(&ui, &state, &shared);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_clear_log(move || {
            if let Some(ui) = weak.upgrade() {
                clear_console(&ui, &state);
                ui.set_status_text("Console cleared".into());
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_cancel_task(move || {
            if let Some(ui) = weak.upgrade() {
                native_ui::request_cancel();
                if ui.get_login_dialog_open() {
                    shared.login_cancelled.store(true, Ordering::SeqCst);
                    *shared.login_deadline.lock().unwrap() = None;
                    ui.set_login_expires_in(0);
                }
                ui.set_status_text("Cancelling current task...".into());
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_editor_section_changed(move |section| {
            if let Some(ui) = weak.upgrade() {
                let section = section.to_string();
                ui.set_editor_section(section.clone().into());
                if section == "log" && !ui.get_launching() && selected_name(&state).is_some() {
                    load_logs_for_selected(&ui, &state, &shared);
                }
                if section == "version" {
                    if let Some(record) = selected_record(&state) {
                        ui.set_editor_loader_choice(record.loader.clone().into());
                        ui.set_editor_loader_version_choice(record.loader_version.clone().into());
                        if record.loader != "Vanilla" {
                            let stable = ui.get_loader_stable_only();
                            request_loader_versions(
                                &ui,
                                &shared,
                                &record.version_id,
                                &record.loader,
                                stable,
                            );
                        } else {
                            ui.set_loader_versions(ModelRc::new(VecModel::from(Vec::new())));
                            ui.set_loader_versions_loading(false);
                        }
                    }
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_editor_loader_changed(move |name| {
            if let Some(ui) = weak.upgrade() {
                let name = name.to_string();
                ui.set_editor_loader_choice(name.clone().into());
                ui.set_editor_loader_version_choice("".into());
                if let Some(record) = selected_record(&state) {
                    let stable = ui.get_loader_stable_only();
                    request_loader_versions(&ui, &shared, &record.version_id, &name, stable);
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_editor_loader_version_changed(move |version| {
            if let Some(ui) = weak.upgrade() {
                ui.set_editor_loader_version_choice(version);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_editor_loader_install(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(record) = selected_record(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let loader = ui.get_editor_loader_choice().to_string();
                let version = ui.get_editor_loader_version_choice().trim().to_string();
                if loader == "Vanilla" || version.is_empty() {
                    ui.set_status_text("Select a loader and compatible version.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "instance_loader_install",
                        "name": record.name,
                        "loader": loader,
                        "version": version,
                        "java_path": record.java_path,
                    }),
                    "instance_loader_install",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_editor_loader_remove(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(record) = selected_record(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                if record.loader == "Vanilla" {
                    ui.set_status_text("This instance has no loader installed.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_loader_remove", "name": record.name}),
                    "instance_loader_remove",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_editor_loader_repair(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(record) = selected_record(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                if record.loader == "Vanilla" {
                    ui.set_status_text("This instance has no loader installed.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "instance_loader_repair",
                        "name": record.name,
                        "java_path": record.java_path,
                        "refresh": true,
                    }),
                    "instance_loader_repair",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_log_find_next(move |query| {
            if let Some(ui) = weak.upgrade() {
                handle_log_find_next(&ui, &state, query.as_str());
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_log_display_changed(move |wrap, _color| {
            if let Some(ui) = weak.upgrade() {
                ui.set_log_wrap_lines(wrap);
                if let Ok(mut st) = state.try_borrow_mut() {
                    st.reset_search();
                    rebuild_log_display(&ui, &mut st);
                }
                ui.set_log_highlight_line(-1);
                ui.set_log_search_status("".into());
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_log_view_width_changed(move |width| {
            if let Some(ui) = weak.upgrade() {
                handle_log_width_changed(&ui, &state, width);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_account_select(move |selector| {
            if let Some(ui) = weak.upgrade() {
                let selector = selector.to_string();
                if selector.is_empty() {
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_select", "selector": selector}),
                    "account_select",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_account_logout(move |selector| {
            if let Some(ui) = weak.upgrade() {
                let selector = selector.to_string();
                if selector.is_empty() {
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_logout", "selector": selector}),
                    "account_logout",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_account_add_offline_submit(move |username| {
            if let Some(ui) = weak.upgrade() {
                let username = username.to_string();
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_add_offline", "username": username}),
                    "account_add_offline",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_account_rename_submit(move |selector, username| {
            if let Some(ui) = weak.upgrade() {
                let selector = selector.to_string();
                let username = username.to_string();
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_rename", "selector": selector, "username": username}),
                    "account_rename",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_launch_offline_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let server = ui.get_quick_server().trim().to_string();
                let world = ui.get_quick_world().trim().to_string();
                if !server.is_empty() && !world.is_empty() {
                    ui.set_status_text(
                        "Server and world quick play cannot be used together.".into(),
                    );
                    return;
                }
                clear_console(&ui, &state);
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "launch",
                        "name": name,
                        "offline": true,
                        "server": server,
                        "world": world,
                    }),
                    "launch",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_offline_ready_requested(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                ui.set_status_text("Checking offline readiness...".into());
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "offline_ready", "name": name, "comprehensive": true}),
                    "offline_ready",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_offline_prepare_requested(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                ui.set_status_text("Preparing offline resources...".into());
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "prepare_offline", "name": name}),
                    "prepare_offline",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        let shared = shared.clone();
        ui.on_offline_fallback_confirm(move || {
            if let Some(ui) = weak.upgrade() {
                let Some(name) = selected_name(&state) else {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                };
                let server = ui.get_quick_server().trim().to_string();
                let world = ui.get_quick_world().trim().to_string();
                clear_console(&ui, &state);
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "launch",
                        "name": name,
                        "offline": true,
                        "server": server,
                        "world": world,
                    }),
                    "launch",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_add_account(move || {
            if let Some(ui) = weak.upgrade() {
                ui.set_login_uri("".into());
                ui.set_login_code("".into());
                ui.set_login_error("".into());
                ui.set_login_copy_status("".into());
                ui.set_login_expires_in(0);
                ui.set_login_target("".into());
                ui.set_login_reauth(false);
                *shared.login_deadline.lock().unwrap() = None;
                shared.login_cancelled.store(false, Ordering::SeqCst);
                ui.set_login_dialog_open(true);
                if !send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_login"}),
                    "account_login",
                ) {
                    ui.set_login_error(
                        "Another task is running; cancel it or wait for completion.".into(),
                    );
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_appearance_changed(move || {
            if let Some(ui) = weak.upgrade() {
                apply_appearance(&ui);
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_refresh_avatars(move || {
            if let Some(ui) = weak.upgrade() {
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "avatar_cache", "refresh": true}),
                    "avatar_cache",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_copy_login_code(move || {
            if let Some(ui) = weak.upgrade() {
                let code = ui.get_login_code().trim().to_string();
                if code.is_empty() {
                    ui.set_login_copy_status("No device code to copy.".into());
                    return;
                }
                match crate::native::platform::copy_to_clipboard(&code) {
                    Ok(()) => ui.set_login_copy_status("Copied to clipboard".into()),
                    Err(error) => {
                        ui.set_login_copy_status(format!("Could not copy code: {error}").into())
                    }
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_retry_login(move || {
            if let Some(ui) = weak.upgrade() {
                if shared.busy.load(Ordering::SeqCst) {
                    return;
                }
                ui.set_login_uri("".into());
                ui.set_login_code("".into());
                ui.set_login_error("".into());
                ui.set_login_copy_status("".into());
                ui.set_login_expires_in(0);
                *shared.login_deadline.lock().unwrap() = None;
                shared.login_cancelled.store(false, Ordering::SeqCst);
                let reauth = ui.get_login_reauth();
                let target = ui.get_login_target().to_string();
                let sent = if reauth && !target.is_empty() {
                    send_action(
                        &ui,
                        &shared,
                        json!({"action": "account_reauthenticate", "selector": target}),
                        "account_reauthenticate",
                    )
                } else {
                    send_action(
                        &ui,
                        &shared,
                        json!({"action": "account_login"}),
                        "account_login",
                    )
                };
                if !sent {
                    ui.set_login_error(
                        "Another task is running; cancel it or wait for completion.".into(),
                    );
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_account_refresh(move |selector| {
            if let Some(ui) = weak.upgrade() {
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_refresh", "selector": selector.to_string()}),
                    "account_refresh",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let shared = shared.clone();
        ui.on_account_reauthenticate(move |selector| {
            if let Some(ui) = weak.upgrade() {
                ui.set_login_uri("".into());
                ui.set_login_code("".into());
                ui.set_login_error("".into());
                ui.set_login_copy_status("".into());
                ui.set_login_expires_in(0);
                ui.set_login_target(selector.clone());
                ui.set_login_reauth(true);
                *shared.login_deadline.lock().unwrap() = None;
                shared.login_cancelled.store(false, Ordering::SeqCst);
                ui.set_login_dialog_open(true);
                if !send_action(
                    &ui,
                    &shared,
                    json!({"action": "account_reauthenticate", "selector": selector.to_string()}),
                    "account_reauthenticate",
                ) {
                    ui.set_login_error(
                        "Another task is running; cancel it or wait for completion.".into(),
                    );
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_open_login_url(move || {
            if let Some(ui) = weak.upgrade() {
                let url = ui.get_login_uri().to_string();
                if url.is_empty() {
                    ui.set_status_text("No verification URL is available yet.".into());
                    return;
                }
                // The login worker is busy polling Microsoft, so this callback opens
                // the already-validated device-code URL directly as an OS action.
                if let Err(error) = crate::native::platform::open_http_url(&url) {
                    ui.set_status_text(format!("Could not open browser: {error}").into());
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use slint::Model;
    use std::fs;
    use std::path::PathBuf;
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    fn sha256_hex(bytes: &[u8]) -> String {
        use sha2::{Digest, Sha256};
        let digest = Sha256::digest(bytes);
        digest.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn sha1_hex(bytes: &[u8]) -> String {
        use sha1::{Digest, Sha1};
        let digest = Sha1::digest(bytes);
        digest.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn toml_contains_value(text: &str, value: &str) -> bool {
        let escaped = value.replace('\\', "\\\\").replace('"', "\\\"");
        text.contains(&escaped) || text.contains(value)
    }

    fn init_gui_test_backend() {
        #[cfg(feature = "visual-tests")]
        {
            use i_slint_backend_testing::testing_backend::{TestingBackend, TestingBackendOptions};
            let options = TestingBackendOptions {
                renderer_name: Some("software".into()),
                ..Default::default()
            };
            assert!(
                slint::platform::set_platform(Box::new(TestingBackend::new(options))).is_ok(),
                "testing backend already initialized"
            );
        }
        #[cfg(not(feature = "visual-tests"))]
        {
            i_slint_backend_testing::init_no_event_loop();
        }
    }

    #[cfg(feature = "visual-tests")]
    fn capture_visual(ui: &MainWindow, name: &str, width: f32, height: f32) {
        let Some(output) = std::env::var_os("SIGILNEST_VISUAL_OUT") else {
            return;
        };
        let directory = PathBuf::from(output);
        fs::create_dir_all(&directory).expect("create visual output directory");
        // `i-slint-backend-testing` 1.19.1 has no scale-factor option:
        // `TestingWindow` never overrides `WindowAdapter::scale_factor()`
        // (always 1.0) and hardcodes 1.0 in `set_size` and
        // `update_window_properties`, so snapshots render at logical size (1x).
        // Calling `Window::set_const_scale_factor()` changes only the layout
        // scale while the testing adapter keeps the physical buffer 1:1, which
        // clips the layout instead of producing a HiDPI render. Physical Retina
        // verification is therefore deferred and this harness never claims it.
        let scale = ui.window().scale_factor();
        assert!(
            (scale - 1.0).abs() < f32::EPSILON,
            "headless testing backend must render at scale 1.0, got {scale}"
        );
        let previous = ui.window().size();
        let previous_logical = slint::LogicalSize::new(
            previous.width as f32 / scale,
            previous.height as f32 / scale,
        );
        ui.window().set_size(slint::LogicalSize::new(width, height));
        // Settle short UI transitions (theme switches, hover/press animations)
        // so snapshots reflect steady-state colors instead of interpolated ones.
        i_slint_backend_testing::mock_elapsed_time(Duration::from_millis(300));
        let snapshot = ui
            .window()
            .take_snapshot()
            .expect("take headless software snapshot");
        assert_eq!(
            (snapshot.width(), snapshot.height()),
            (width.round() as u32, height.round() as u32),
            "snapshot dimensions must match the requested logical size at 1x: {name}"
        );
        let image = image::RgbaImage::from_raw(
            snapshot.width(),
            snapshot.height(),
            snapshot.as_bytes().to_vec(),
        )
        .expect("snapshot byte buffer size");
        image
            .save(directory.join(format!("{name}.png")))
            .expect("write visual snapshot PNG");
        ui.window().set_size(previous_logical);
    }

    #[cfg(not(feature = "visual-tests"))]
    fn capture_visual(_ui: &MainWindow, _name: &str, _width: f32, _height: f32) {}

    #[cfg(feature = "visual-tests")]
    fn capture_visual_with_theme(
        ui: &MainWindow,
        name: &str,
        width: f32,
        height: f32,
        theme_mode: &str,
    ) {
        if std::env::var_os("SIGILNEST_VISUAL_OUT").is_none() {
            return;
        }
        let previous = ui.get_theme_mode();
        ui.set_theme_mode(theme_mode.into());
        apply_appearance(ui);
        capture_visual(ui, name, width, height);
        ui.set_theme_mode(previous);
        apply_appearance(ui);
    }

    #[cfg(not(feature = "visual-tests"))]
    fn capture_visual_with_theme(
        _ui: &MainWindow,
        _name: &str,
        _width: f32,
        _height: f32,
        _theme_mode: &str,
    ) {
    }

    #[cfg(feature = "visual-tests")]
    fn capture_visual_macos_mode(ui: &MainWindow, name: &str, width: f32, height: f32) {
        if std::env::var_os("SIGILNEST_VISUAL_OUT").is_none() {
            return;
        }
        let previous_macos = ui.get_macos_mode();
        let previous_native_frame = ui.get_native_frame();
        ui.set_macos_mode(true);
        ui.set_native_frame(true);
        capture_visual(ui, name, width, height);
        ui.set_macos_mode(previous_macos);
        ui.set_native_frame(previous_native_frame);
    }

    #[cfg(not(feature = "visual-tests"))]
    fn capture_visual_macos_mode(_ui: &MainWindow, _name: &str, _width: f32, _height: f32) {}

    fn capture_main_sizes(ui: &MainWindow) {
        capture_visual(ui, "main-dark-900x620", 900.0, 620.0);
        capture_visual(ui, "main-dark-1000x720", 1000.0, 720.0);
        capture_visual(ui, "main-dark-1120x760", 1120.0, 760.0);
        capture_visual(ui, "main-dark-1280x800", 1280.0, 800.0);
        capture_visual(ui, "main-dark-selected-1000x900", 1000.0, 900.0);
    }

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(tag: &str) -> Self {
            let nonce = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "sigilnest-gui-{tag}-{}-{nonce}",
                std::process::id()
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn wait_for_idle(app: &GuiApp) {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            app.poll_events();
            if !app.is_busy() {
                return;
            }
            if Instant::now() >= deadline {
                panic!("GUI worker did not become idle");
            }
            thread::sleep(Duration::from_millis(20));
        }
    }

    fn click_accessible(ui: &MainWindow, label: &str) {
        let handles: Vec<_> =
            i_slint_backend_testing::ElementHandle::find_by_accessible_label(ui, label).collect();
        assert_eq!(
            handles.len(),
            1,
            "expected one accessible element labelled {label:?}, found {}",
            handles.len()
        );
        handles[0].invoke_accessible_default_action();
    }

    fn assert_visible_text_inputs_labeled(ui: &MainWindow) {
        let inputs: Vec<_> = i_slint_backend_testing::ElementQuery::from_root(ui)
            .match_accessible_role(i_slint_backend_testing::AccessibleRole::TextInput)
            .find_all();
        assert!(
            !inputs.is_empty(),
            "expected at least one visible text input for accessibility audit"
        );
        let unlabeled = inputs
            .iter()
            .filter(|element| {
                element
                    .accessible_label()
                    .is_none_or(|label| label.trim().is_empty())
            })
            .count();
        assert_eq!(
            unlabeled, 0,
            "every visible text input must expose a non-empty accessible label"
        );
    }

    fn send_key(ui: &MainWindow, key: &str, pressed: bool) {
        let text = slint::SharedString::from(key);
        let event = if pressed {
            slint::platform::WindowEvent::KeyPressed { text }
        } else {
            slint::platform::WindowEvent::KeyReleased { text }
        };
        ui.window().dispatch_event(event);
    }

    fn send_shortcut(ui: &MainWindow, key: &str) {
        send_key(ui, "\u{0011}", true);
        send_key(ui, key, true);
        send_key(ui, key, false);
        send_key(ui, "\u{0011}", false);
    }

    #[test]
    fn formats_timestamps_and_wraps_log_lines() {
        let expected = chrono::DateTime::from_timestamp(1_800_000_000, 0)
            .unwrap()
            .with_timezone(&chrono::Local)
            .format("%b %-d, %Y · %H:%M")
            .to_string();
        assert_eq!(format_timestamp(1_800_000_000), expected);
        assert!(!format_timestamp(0).contains("UTC"));
        assert_eq!(wrap_log_line("short", 10), vec!["short"]);
        assert_eq!(
            wrap_log_line("alpha beta gamma", 10),
            vec!["alpha beta", "gamma"]
        );
        assert_eq!(wrap_log_line("abcdefghijk", 5), vec!["abcde", "fghij", "k"]);
        assert_eq!(format_playtime_duration(42), "42s");
        assert_eq!(format_playtime_duration(3_725), "1h 2m");
        assert_eq!(format_playtime_duration(93_784), "1d 2h 3m");
    }

    #[test]
    fn resolves_icons_colors_and_avatar_heads() {
        assert_eq!(resolve_icon_variant("release", "Vanilla", "auto"), 0);
        assert_eq!(resolve_icon_variant("snapshot", "Vanilla", "auto"), 1);
        assert_eq!(resolve_icon_variant("release", "Fabric", "auto"), 9);
        assert_eq!(resolve_icon_variant("release", "Quilt", "auto"), 10);
        assert_eq!(resolve_icon_variant("release", "Forge", "auto"), 11);
        assert_eq!(resolve_icon_variant("release", "NeoForge", "auto"), 12);
        assert_eq!(resolve_icon_variant("old_beta", "Vanilla", "auto"), 3);
        assert_eq!(resolve_icon_variant("release", "Forge", "gold"), 8);
        assert_eq!(resolve_icon_variant("release", "Fabric", "modded"), 2);
        assert_eq!(resolve_icon_variant("release", "Vanilla", "modded"), 2);
        assert_eq!(resolve_icon_variant("release", "Vanilla", "gold"), 8);
        assert_eq!(
            parse_hex_color("#92e358"),
            Some(slint::Color::from_rgb_u8(0x92, 0xe3, 0x58))
        );
        assert!(parse_hex_color("92e358").is_none());
        assert!(parse_hex_color("#xyzxyz").is_none());

        let temp = TestDir::new("avatar");
        let skin_path = temp.0.join("skin.png");
        let mut image = image::RgbaImage::from_pixel(64, 64, image::Rgba([0, 0, 0, 0]));
        for y in 8..16u32 {
            for x in 8..16u32 {
                image.put_pixel(x, y, image::Rgba([0xd4, 0x9a, 0x6a, 0xff]));
            }
        }
        for x in 40..48u32 {
            image.put_pixel(x, 8, image::Rgba([0x92, 0xe3, 0x58, 0xff]));
        }
        image.save(&skin_path).unwrap();
        assert!(load_avatar_head(skin_path.to_str().unwrap()).is_some());
        assert!(load_avatar_head("").is_none());
        let invalid = temp.0.join("invalid.png");
        fs::write(&invalid, b"not an image").unwrap();
        assert!(load_avatar_head(invalid.to_str().unwrap()).is_none());
    }

    #[test]
    fn headless_gui_smoke_test() {
        let _ui_guard = crate::native::ui::UI_TEST_LOCK
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        init_gui_test_backend();
        let temp = TestDir::new("smoke");
        let data_dir = temp.0.join("data");
        fs::create_dir_all(data_dir.join("meta/versions")).unwrap();
        fs::create_dir_all(data_dir.join("assets/indexes")).unwrap();
        fs::write(
            data_dir.join("config.toml"),
            "verify_on_launch = false\n\
             download_retries = 0\n\
             http_timeout_secs = 1\n\
             fabric_meta_url = \"http://127.0.0.1:1/fabric/v2\"\n\
             quilt_meta_url = \"http://127.0.0.1:1/quilt/v3\"\n\
             forge_maven_url = \"http://127.0.0.1:1/forge\"\n\
             neoforge_maven_url = \"http://127.0.0.1:1/neoforge\"\n\
             libraries_url = \"http://127.0.0.1:1/minecraft\"\n",
        )
        .unwrap();
        let asset_index = b"{\"objects\":{}}".to_vec();
        fs::write(
            data_dir.join("assets/indexes/test-assets.json"),
            &asset_index,
        )
        .unwrap();
        let version_json = json!({
            "id": "test-release",
            "type": "release",
            "mainClass": "com.example.Main",
            "javaVersion": {"majorVersion": 17},
            "assetIndex": {
                "id": "test-assets",
                "url": "http://example.invalid/assets.json",
                "sha1": sha1_hex(&asset_index),
                "size": asset_index.len()
            },
            "downloads": {
                "client": {
                    "url": "http://example.invalid/client.jar",
                    "sha1": "1111111111111111111111111111111111111111",
                    "size": 1
                }
            },
            "arguments": {
                "jvm": ["-Djava.library.path=${natives_directory}", "-cp", "${classpath}"],
                "game": ["--username", "${auth_player_name}", "--accessToken", "${auth_access_token}"]
            },
            "libraries": []
        });
        let version_bytes = serde_json::to_vec(&version_json).unwrap();
        fs::write(
            data_dir.join("meta/versions/test-release.json"),
            &version_bytes,
        )
        .unwrap();
        let manifest = json!({
            "latest": {"release": "test-release", "snapshot": "test-snapshot"},
            "versions": [
                {
                    "id": "test-release",
                    "type": "release",
                    "releaseTime": "2026-01-01T00:00:00Z",
                    "complianceLevel": 1,
                    "url": "http://example.invalid/version.json",
                    "sha1": sha1_hex(&version_bytes),
                    "size": version_bytes.len()
                },
                {"id": "test-snapshot", "type": "snapshot", "releaseTime": "2026-01-02T00:00:00Z", "complianceLevel": 1}
            ]
        });
        fs::write(
            data_dir.join("meta/version_manifest_v2.json"),
            serde_json::to_vec(&manifest).unwrap(),
        )
        .unwrap();
        let fake_jdk = temp.0.join("fake-jdk");
        fs::create_dir_all(fake_jdk.join("bin")).unwrap();
        let host_arch = std::env::consts::ARCH;
        let fake_java = fake_jdk.join(if cfg!(windows) {
            "bin/java.exe"
        } else {
            "bin/java"
        });
        let fake_java_bytes = fs::read(env!("SIGILNEST_TEST_HELPER")).unwrap();
        fs::write(&fake_java, &fake_java_bytes).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&fake_java, fs::Permissions::from_mode(0o755)).unwrap();
        }
        fs::write(
            fake_jdk.join("release"),
            format!(
                "IMPLEMENTOR=\"SigilNest Tests\"\nJAVA_VERSION=\"17.0.2\"\nOS_ARCH=\"{host_arch}\"\n"
            ),
        )
        .unwrap();
        let fake_java_canonical = fs::canonicalize(&fake_java).unwrap();
        let managed_home = data_dir.join("java/21");
        fs::create_dir_all(managed_home.join("bin")).unwrap();
        let managed_release = format!(
            "IMPLEMENTOR=\"Eclipse Adoptium\"\nJAVA_VERSION=\"21.0.2\"\nOS_ARCH=\"{host_arch}\"\n"
        );
        fs::write(managed_home.join("release"), &managed_release).unwrap();
        let managed_executable = if cfg!(windows) {
            "bin/java.exe"
        } else {
            "bin/java"
        };
        let managed_java = managed_home.join(managed_executable);
        let managed_java_bytes = fs::read(env!("SIGILNEST_TEST_HELPER")).unwrap();
        fs::write(&managed_java, &managed_java_bytes).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&managed_java, fs::Permissions::from_mode(0o755)).unwrap();
        }
        fs::write(
            managed_home.join(".sigilnest-java.json"),
            serde_json::to_vec(&json!({
                "schema": 1,
                "major": 21,
                "version": "21.0.2",
                "vendor": "Eclipse Adoptium",
                "arch": host_arch,
                "home": "",
                "executable": managed_executable,
                "archive_url": "https://example.invalid/jdk21.tar.gz",
                "archive_sha256": "a".repeat(64),
                "archive_size": 1234,
                "archive_format": "tar.gz",
                "package_name": "OpenJDK21U-jdk.tar.gz",
                "release_name": "jdk-21.0.2+1",
                "os": "linux",
                "api_arch": "x64",
                "file_count": 2,
                "release_sha256": sha256_hex(managed_release.as_bytes()),
                "executable_sha256": sha256_hex(&managed_java_bytes),
                "installed_unix": 1
            }))
            .unwrap(),
        )
        .unwrap();
        let instance_dir = data_dir.join("instances/Demo");
        fs::create_dir_all(instance_dir.join("minecraft")).unwrap();
        fs::write(
            instance_dir.join("instance.json"),
            serde_json::to_vec(&json!({
                "schema": 1,
                "name": "Demo",
                "version_id": "test-release",
                "version_type": "release",
                "main_class": "com.example.Main",
                "assets_index_id": "test-assets",
                "java_required": 17,
                "java_path": fake_java_canonical.to_string_lossy(),
                "java_major": 17,
                "created_unix": 1,
                "jvm_args": [],
                "window_width": 0,
                "window_height": 0
            }))
            .unwrap(),
        )
        .unwrap();

        let host = HostInfo::detect(Some(data_dir.clone())).expect("detect host info");
        let app = GuiApp::new(RuneSource::Embedded, host).expect("create GUI app");
        app.ui
            .window()
            .set_size(slint::LogicalSize::new(1000.0, 900.0));
        wait_for_idle(&app);

        assert_eq!(app.ui.get_all_instances().row_count(), 1);
        assert_eq!(app.ui.get_all_instances().row_data(0).unwrap().name, "Demo");
        assert_eq!(app.ui.get_selected_name(), "Demo");
        assert_eq!(app.ui.get_selected_instance(), 0);
        assert_eq!(app.ui.get_selected_version(), "test-release");
        assert_eq!(app.ui.get_selected_loader(), "Vanilla");
        assert_eq!(app.ui.get_selected_last_played_text(), "Never played");
        assert_eq!(app.ui.get_selected_playtime_text(), "No playtime recorded");
        assert!(
            app.ui.get_versions().row_count() >= 2,
            "version picker should list cached manifest versions"
        );
        assert_eq!(app.ui.get_status_text(), "Ready");
        assert!(!app.ui.get_signed_in());
        assert!(app.ui.get_account_name().to_string().is_empty());
        assert!(!app.ui.get_account_has_avatar());
        assert!(app.ui.get_watermark_enabled());
        assert!(!app.ui.get_transparency_enabled());
        assert_eq!(app.ui.get_theme_mode(), "dark");
        assert_eq!(app.ui.get_accent_color(), "#92e358");
        assert!(app.ui.get_java_auto_install());
        let java_list = app.ui.get_java_list();
        let managed_rows = (0..java_list.row_count())
            .filter_map(|index| java_list.row_data(index))
            .filter(|item| item.managed)
            .collect::<Vec<_>>();
        assert_eq!(managed_rows.len(), 1);
        assert_eq!(managed_rows[0].major, 21);
        assert!(managed_rows[0].healthy);
        assert_eq!(
            app.ui.get_config_manifest_url(),
            "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"
        );
        let expected_launcher_version =
            option_env!("SIGILNEST_LAUNCHER_VERSION").unwrap_or(env!("CARGO_PKG_VERSION"));
        assert_eq!(app.ui.get_app_version(), expected_launcher_version);
        capture_main_sizes(&app.ui);
        capture_visual_with_theme(&app.ui, "main-light-900x620", 900.0, 620.0, "light");
        capture_visual_with_theme(&app.ui, "main-light-1000x720", 1000.0, 720.0, "light");
        capture_visual_with_theme(&app.ui, "main-light-1120x760", 1120.0, 760.0, "light");
        capture_visual_with_theme(&app.ui, "main-light-1280x800", 1280.0, 800.0, "light");
        capture_visual_macos_mode(&app.ui, "main-macos-1000x720", 1000.0, 720.0);

        // Real keyboard events drive the global shortcuts and Escape handling.
        send_shortcut(&app.ui, "n");
        app.poll_events();
        assert!(app.ui.get_create_dialog_open());
        assert_visible_text_inputs_labeled(&app.ui);
        capture_visual(&app.ui, "create-instance-dialog", 1000.0, 900.0);
        capture_visual(&app.ui, "create-instance-dialog-900x620", 900.0, 620.0);
        capture_visual_with_theme(
            &app.ui,
            "create-instance-dialog-light-1000x900",
            1000.0,
            900.0,
            "light",
        );
        send_key(&app.ui, "\u{001b}", true);
        send_key(&app.ui, "\u{001b}", false);
        app.poll_events();
        assert!(!app.ui.get_create_dialog_open());
        send_shortcut(&app.ui, "e");
        app.poll_events();
        assert_eq!(app.ui.get_current_view(), 1);
        capture_visual(&app.ui, "instance-editor", 1000.0, 900.0);
        capture_visual(&app.ui, "instance-editor-900x620", 900.0, 620.0);
        send_key(&app.ui, "\u{001b}", true);
        send_key(&app.ui, "\u{001b}", false);
        app.poll_events();
        assert_eq!(app.ui.get_current_view(), 0);
        send_shortcut(&app.ui, ",");
        app.poll_events();
        assert_eq!(app.ui.get_current_view(), 2);
        capture_visual(&app.ui, "settings-general", 1000.0, 900.0);
        capture_visual(&app.ui, "settings-general-900x620", 900.0, 620.0);
        send_key(&app.ui, "\u{001b}", true);
        send_key(&app.ui, "\u{001b}", false);
        app.poll_events();
        assert_eq!(app.ui.get_current_view(), 0);

        // macOS window lifecycle shortcuts: Command arrives as modifiers.control in Slint.
        assert_eq!(app.ui.get_macos_mode(), cfg!(target_os = "macos"));
        let close_requests = Rc::new(std::cell::Cell::new(0u32));
        let close_counter = close_requests.clone();
        app.ui.window().on_close_requested(move || {
            close_counter.set(close_counter.get() + 1);
            slint::CloseRequestResponse::KeepWindowShown
        });
        app.ui.set_macos_mode(true);
        assert!(!app.ui.window().is_minimized());
        send_shortcut(&app.ui, "m");
        app.poll_events();
        assert!(app.ui.window().is_minimized());
        app.ui.window().set_minimized(false);
        send_shortcut(&app.ui, "q");
        app.poll_events();
        assert_eq!(close_requests.get(), 1);
        send_shortcut(&app.ui, "w");
        app.poll_events();
        assert_eq!(close_requests.get(), 2);
        send_shortcut(&app.ui, ",");
        app.poll_events();
        assert_eq!(app.ui.get_current_view(), 2);
        send_key(&app.ui, "\u{001b}", true);
        send_key(&app.ui, "\u{001b}", false);
        app.poll_events();
        assert_eq!(app.ui.get_current_view(), 0);
        app.ui.set_macos_mode(false);
        send_shortcut(&app.ui, "q");
        app.poll_events();
        assert_eq!(close_requests.get(), 2);

        // Preview launch switches to the log console and streams a redacted plan.
        app.ui.invoke_preview_launch();
        wait_for_idle(&app);
        assert_eq!(app.ui.get_current_view(), 1);
        assert_eq!(app.ui.get_editor_section(), "log");
        let plan_log = app.ui.get_log_text().to_string();
        assert!(
            plan_log.contains("Command (access token redacted)"),
            "plan log: {plan_log}"
        );
        assert!(plan_log.contains("test-release"), "plan log: {plan_log}");
        assert!(app.ui.get_log_lines().row_count() > 0);

        // Log viewer toggles and find-next update state.
        app.ui.set_log_search_query("test-release".into());
        click_accessible(&app.ui, "Find");
        assert!(!app.ui.get_log_search_status().is_empty());
        click_accessible(&app.ui, "Bottom");
        click_accessible(&app.ui, "Copy");
        click_accessible(&app.ui, "Color lines");
        assert!(!app.ui.get_log_color_lines());
        click_accessible(&app.ui, "Color lines");
        assert!(app.ui.get_log_color_lines());
        click_accessible(&app.ui, "Wrap lines");
        assert!(!app.ui.get_log_wrap_lines());
        click_accessible(&app.ui, "Wrap lines");
        assert!(app.ui.get_log_wrap_lines());
        click_accessible(&app.ui, "Clear");
        assert_eq!(app.ui.get_log_lines().row_count(), 0);
        assert!(app.ui.get_log_text().is_empty());

        // Return to launcher and duplicate via the real accessible button.
        click_accessible(&app.ui, "Close Instance Editor");
        assert_eq!(app.ui.get_current_view(), 0);
        click_accessible(&app.ui, "Duplicate Instance");
        assert!(app.ui.get_duplicate_dialog_open());
        capture_visual(&app.ui, "duplicate-instance-dialog-900x620", 900.0, 620.0);
        app.ui.set_copy_target("DemoCopy".into());
        click_accessible(&app.ui, "Duplicate");
        wait_for_idle(&app);
        assert!(!app.ui.get_duplicate_dialog_open());
        let names: Vec<String> = (0..app.ui.get_all_instances().row_count())
            .map(|index| {
                app.ui
                    .get_all_instances()
                    .row_data(index)
                    .unwrap()
                    .name
                    .to_string()
            })
            .collect();
        assert!(names.contains(&"Demo".to_string()));
        assert!(names.contains(&"DemoCopy".to_string()));
        assert!(data_dir.join("instances/DemoCopy/instance.json").is_file());

        // Export and shortcut actions write safe artifacts.
        app.ui.invoke_select_instance_by_name("Demo".into());
        let export_path = temp.0.join("exported-demo");
        click_accessible(&app.ui, "Export Instance");
        capture_visual(&app.ui, "export-instance-dialog-900x620", 900.0, 620.0);
        app.ui
            .set_export_destination(export_path.to_string_lossy().to_string().into());
        click_accessible(&app.ui, "Export");
        wait_for_idle(&app);
        assert!(export_path.join("instance.json").is_file());
        assert!(!app.ui.get_export_dialog_open());

        let shortcut_path = temp.0.join(if cfg!(windows) {
            "demo.lnk"
        } else if cfg!(target_os = "macos") {
            "demo.command"
        } else {
            "demo.desktop"
        });
        click_accessible(&app.ui, "Create Shortcut");
        capture_visual(&app.ui, "shortcut-instance-dialog-900x620", 900.0, 620.0);
        app.ui
            .set_shortcut_destination(shortcut_path.to_string_lossy().to_string().into());
        click_accessible(&app.ui, "Save Shortcut");
        wait_for_idle(&app);
        if cfg!(windows) {
            let shortcut_bytes = fs::read(&shortcut_path).unwrap();
            assert!(
                shortcut_bytes.starts_with(&[0x4c, 0x00, 0x00, 0x00]),
                "expected a Windows Shell Link"
            );
        } else {
            let shortcut_text = fs::read_to_string(&shortcut_path).unwrap();
            if cfg!(target_os = "macos") {
                assert!(shortcut_text.starts_with("#!/bin/sh"), "{shortcut_text}");
            } else {
                assert!(shortcut_text.contains("[Desktop Entry]"), "{shortcut_text}");
            }
        }
        assert!(!app.ui.get_shortcut_dialog_open());

        // Import the exported directory through the toolbar menu and dialog.
        click_accessible(&app.ui, "Import and Download Menu");
        click_accessible(&app.ui, "Import Instance");
        assert!(app.ui.get_import_dialog_open());
        capture_visual(&app.ui, "import-instance-dialog-900x620", 900.0, 620.0);
        app.ui.set_import_name("DemoImported".into());
        app.ui
            .set_import_path(export_path.to_string_lossy().to_string().into());
        click_accessible(&app.ui, "Import");
        wait_for_idle(&app);
        assert!(!app.ui.get_import_dialog_open());
        assert!(data_dir
            .join("instances/DemoImported/instance.json")
            .is_file());
        app.ui.invoke_select_instance_by_name("Demo".into());

        // Version search filter callback updates the picker model.
        app.ui.set_version_filter("snapshot".into());
        app.ui.invoke_version_filter_changed("snapshot".into());
        assert_eq!(app.ui.get_versions().row_count(), 1);
        assert_eq!(
            app.ui.get_versions().row_data(0).unwrap().id,
            "test-snapshot"
        );
        app.ui.set_version_filter("".into());
        app.ui.invoke_version_filter_changed("".into());

        // Edit instance settings through the dedicated editor sidebar.
        click_accessible(&app.ui, "Edit Instance");
        wait_for_idle(&app);
        assert_eq!(app.ui.get_current_view(), 1);
        click_accessible(&app.ui, "Settings");
        click_accessible(&app.ui, "Select Modded icon");
        assert_eq!(app.ui.get_instance_icon(), "modded");
        app.ui.set_instance_jvm_args("-Xmx2G".into());
        app.ui.set_instance_window_width("1024".into());
        app.ui.set_instance_window_height("768".into());
        assert_visible_text_inputs_labeled(&app.ui);
        assert!(
            i_slint_backend_testing::ElementHandle::find_by_accessible_label(
                &app.ui,
                "Instance JVM arguments"
            )
            .next()
            .is_some(),
            "instance JVM arguments text area must expose its accessible label"
        );
        capture_visual(&app.ui, "editor-settings-dark-1000x900", 1000.0, 900.0);
        click_accessible(&app.ui, "Save Settings");
        wait_for_idle(&app);
        let metadata: Value =
            serde_json::from_str(&fs::read_to_string(instance_dir.join("instance.json")).unwrap())
                .unwrap();
        assert_eq!(metadata["jvm_args"], json!(["-Xmx2G"]));
        assert_eq!(metadata["window_width"], json!(1024));
        assert_eq!(metadata["window_height"], json!(768));
        assert_eq!(metadata["icon"], json!("modded"));
        assert_eq!(app.ui.get_selected_icon_variant(), 2);

        // Loading latest.log through the editor log section.
        fs::create_dir_all(instance_dir.join("logs")).unwrap();
        fs::write(
            instance_dir.join("logs/latest.log"),
            "[12:00:00] [INFO] Starting Minecraft test-release\n\
             [12:00:01] [WARN] Synthetic warning for visual QA\n\
             [12:00:02] [ERROR] Synthetic error for visual QA\n\
             log line one\n",
        )
        .unwrap();
        click_accessible(&app.ui, "Minecraft Log");
        wait_for_idle(&app);
        assert!(app.ui.get_log_text().contains("log line one"));
        assert_visible_text_inputs_labeled(&app.ui);
        assert!(
            i_slint_backend_testing::ElementHandle::find_by_accessible_label(&app.ui, "Search log")
                .next()
                .is_some(),
            "log search field must expose an accessible label"
        );
        capture_visual(&app.ui, "log-viewer-dark-1000x900", 1000.0, 900.0);
        capture_visual(&app.ui, "log-viewer-dark-900x620", 900.0, 620.0);

        click_accessible(&app.ui, "Close Instance Editor");
        app.ui.invoke_select_instance_by_name("DemoCopy".into());
        click_accessible(&app.ui, "Delete Instance");
        assert!(app.ui.get_delete_dialog_open());
        capture_visual(&app.ui, "delete-instance-dialog-900x620", 900.0, 620.0);
        click_accessible(&app.ui, "Delete");
        wait_for_idle(&app);
        assert_eq!(app.ui.get_all_instances().row_count(), 2);
        assert!(data_dir.join("instances/DemoImported").is_dir());
        assert!(!data_dir.join("instances/DemoCopy").exists());

        // Global settings: view/grouping toggles persist, downloads save, Java probe/apply.
        click_accessible(&app.ui, "Switch to List View");
        wait_for_idle(&app);
        assert!(app.ui.get_list_view());
        capture_visual(&app.ui, "main-dark-list-1000x720", 1000.0, 720.0);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(config_text.contains("ui_instance_view = \"list\""));
        click_accessible(&app.ui, "Global Settings");
        assert_eq!(app.ui.get_current_view(), 2);
        click_accessible(&app.ui, "Appearance");
        click_accessible(&app.ui, "Group instances by version type");
        click_accessible(&app.ui, "System");
        assert_eq!(app.ui.get_theme_mode(), "system");
        assert_eq!(app.ui.global::<Theme>().get_mode(), "system");
        click_accessible(&app.ui, "Light");
        click_accessible(&app.ui, "Sky accent");
        click_accessible(&app.ui, "Show library watermark");
        click_accessible(&app.ui, "Translucent window background (where supported)");
        assert_eq!(app.ui.get_theme_mode(), "light");
        assert_eq!(app.ui.get_accent_color(), "#64b5ff");
        assert_eq!(app.ui.global::<Theme>().get_mode(), "light");
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        capture_visual(&app.ui, "settings-light", 1000.0, 900.0);
        capture_visual(&app.ui, "settings-light-900x620", 900.0, 620.0);
        assert!(!app.ui.get_group_instances());
        assert!(!app.ui.get_watermark_enabled());
        assert!(app.ui.get_transparency_enabled());
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(config_text.contains("ui_group_instances = false"));
        assert!(
            config_text.contains("ui_theme = \"light\""),
            "config: {config_text}"
        );
        assert!(
            config_text.contains("ui_accent = \"#64b5ff\""),
            "config: {config_text}"
        );
        assert!(
            config_text.contains("ui_watermark = false"),
            "config: {config_text}"
        );
        assert!(
            config_text.contains("ui_transparency = true"),
            "config: {config_text}"
        );
        click_accessible(&app.ui, "Dark");
        click_accessible(&app.ui, "Lime accent");
        click_accessible(&app.ui, "Show library watermark");
        click_accessible(&app.ui, "Translucent window background (where supported)");
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        capture_visual(&app.ui, "settings-dark", 1000.0, 900.0);
        capture_visual(&app.ui, "settings-dark-900x620", 900.0, 620.0);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("ui_theme = \"dark\""),
            "config: {config_text}"
        );
        assert!(
            config_text.contains("ui_accent = \"#92e358\""),
            "config: {config_text}"
        );
        assert!(
            config_text.contains("ui_watermark = true"),
            "config: {config_text}"
        );
        assert!(
            config_text.contains("ui_transparency = false"),
            "config: {config_text}"
        );
        click_accessible(&app.ui, "Downloads");
        app.ui.set_config_concurrency("8".into());
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("download_concurrency = 8"),
            "config: {config_text}"
        );
        app.ui
            .window()
            .set_size(slint::LogicalSize::new(1000.0, 1050.0));
        click_accessible(&app.ui, "Java");
        capture_visual(&app.ui, "java-manager", 1000.0, 1050.0);
        capture_visual(&app.ui, "java-manager-900x620", 900.0, 620.0);
        app.ui
            .set_config_java_path(fake_java_canonical.to_string_lossy().to_string().into());
        click_accessible(&app.ui, "Probe");
        wait_for_idle(&app);
        assert!(app.ui.get_probed_java().contains("Java 17"));
        click_accessible(&app.ui, "Use Global");
        wait_for_idle(&app);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        let fake_java_path = fake_java_canonical.to_string_lossy().to_string();
        assert!(toml_contains_value(&config_text, &fake_java_path));

        click_accessible(&app.ui, "Select Java 21 managed for global default");
        click_accessible(&app.ui, "Use Global");
        wait_for_idle(&app);
        let managed_java_path = fs::canonicalize(data_dir.join("java/21").join(managed_executable))
            .unwrap()
            .to_string_lossy()
            .into_owned();
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            toml_contains_value(&config_text, &managed_java_path),
            "config: {config_text}"
        );
        click_accessible(&app.ui, "Repair Selected");
        wait_for_idle(&app);
        assert!(app.ui.get_status_text().contains("healthy"));
        click_accessible(
            &app.ui,
            "Automatically install a matching Temurin JDK when required",
        );
        assert!(!app.ui.get_java_auto_install());
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("java_auto_install = false"),
            "config: {config_text}"
        );
        click_accessible(
            &app.ui,
            "Automatically install a matching Temurin JDK when required",
        );
        assert!(app.ui.get_java_auto_install());
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        app.ui.set_java_install_major("abc".into());
        click_accessible(&app.ui, "Install Temurin");
        assert!(app.ui.get_status_text().contains("Java major version"));
        click_accessible(&app.ui, "Remove Selected");
        wait_for_idle(&app);
        assert!(app
            .ui
            .get_status_text()
            .contains("Removed managed Java 21 runtime"));
        assert!(!data_dir.join("java/21").exists());
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("java_path = \"\""),
            "config: {config_text}"
        );

        // Account selection uses non-secret metadata; add-account fails closed without client ID.
        let accounts_json = json!({
            "schema": 1,
            "active": "11111111111111111111111111111111",
            "accounts": [
                {
                    "uuid": "11111111111111111111111111111111",
                    "name": "Alpha",
                    "xuid": "1",
                    "user_type": "msa",
                    "client_id": "00000000-0000-0000-0000-000000000000",
                    "minecraft_expires_at": 0,
                    "owned_minecraft": true,
                    "needs_reauth": false,
                    "added_at": 1
                },
                {
                    "uuid": "22222222222222222222222222222222",
                    "name": "Beta",
                    "xuid": "2",
                    "user_type": "msa",
                    "client_id": "00000000-0000-0000-0000-000000000000",
                    "minecraft_expires_at": 0,
                    "owned_minecraft": false,
                    "needs_reauth": false,
                    "added_at": 2
                }
            ]
        });
        fs::write(
            data_dir.join("accounts.json"),
            serde_json::to_vec(&accounts_json).unwrap(),
        )
        .unwrap();
        let avatar_dir = data_dir.join("cache/avatars");
        fs::create_dir_all(&avatar_dir).unwrap();
        let mut avatar = image::RgbaImage::new(64, 64);
        for y in 8..16u32 {
            for x in 8..16u32 {
                avatar.put_pixel(x, y, image::Rgba([0xe0, 0x8a, 0xf0, 0xff]));
            }
        }
        avatar
            .save(avatar_dir.join("11111111111111111111111111111111.png"))
            .unwrap();
        click_accessible(&app.ui, "General");
        click_accessible(&app.ui, "Refresh State");
        wait_for_idle(&app);
        assert!(app.ui.get_signed_in());
        assert_eq!(app.ui.get_account_name(), "Alpha");
        assert!(app.ui.get_account_has_avatar());
        assert!(app.ui.get_accounts().row_data(0).unwrap().has_avatar);
        assert!(!app.ui.get_accounts().row_data(1).unwrap().has_avatar);
        click_accessible(&app.ui, "Accounts");
        click_accessible(&app.ui, "Refresh Avatars");
        wait_for_idle(&app);
        capture_visual(&app.ui, "accounts-dialog", 1000.0, 900.0);
        capture_visual_with_theme(&app.ui, "accounts-light-1000x900", 1000.0, 900.0, "light");
        assert!(app.ui.get_status_text().contains("Cached"));
        click_accessible(&app.ui, "Switch to account Beta");
        wait_for_idle(&app);
        assert_eq!(app.ui.get_account_name(), "Beta");
        let accounts_after: Value =
            serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap())
                .unwrap();
        assert_eq!(accounts_after["active"], "22222222222222222222222222222222");
        app.ui.set_config_offline_mode(true);
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        click_accessible(&app.ui, "Add Microsoft Account");
        wait_for_idle(&app);
        assert!(app.ui.get_login_dialog_open());
        assert!(app.ui.get_login_error().contains("offline mode"));
        assert!(app.ui.get_status_text().contains("failed"));
        capture_visual(&app.ui, "login-dialog-error-dark-1000x900", 1000.0, 900.0);
        click_accessible(&app.ui, "Retry Microsoft sign-in");
        wait_for_idle(&app);
        assert!(app.ui.get_login_dialog_open());
        click_accessible(&app.ui, "Cancel Microsoft sign-in");
        assert!(!app.ui.get_login_dialog_open());
        assert_eq!(app.ui.get_login_error(), "");
        app.ui.set_config_offline_mode(false);
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        // Synthetic pending device-code state: no real URL, code, or credential.
        app.ui.set_login_dialog_open(true);
        app.ui
            .set_login_uri("https://example.invalid/device".into());
        app.ui.set_login_code("ABCD-EFGH".into());
        app.ui.set_login_expires_in(540);
        app.ui.set_login_copy_status("Copied to clipboard".into());
        app.ui
            .set_status_text("Waiting for Microsoft authorization...".into());
        assert_visible_text_inputs_labeled(&app.ui);
        capture_visual(&app.ui, "login-dialog-dark-1000x900", 1000.0, 900.0);
        capture_visual(&app.ui, "login-dialog-dark-900x620", 900.0, 620.0);
        app.ui.set_login_dialog_open(false);
        app.ui.set_login_uri("".into());
        app.ui.set_login_code("".into());
        app.ui.set_login_expires_in(0);
        app.ui.set_login_copy_status("".into());
        app.ui.set_status_text("Ready".into());
        app.ui.set_login_uri("file:///etc/passwd".into());
        app.ui.invoke_open_login_url();
        assert!(app.ui.get_status_text().contains("Could not open browser"));
        app.ui.set_login_uri("".into());
        app.ui.set_settings_section("advanced".into());
        wait_for_idle(&app);
        assert_visible_text_inputs_labeled(&app.ui);
        assert!(
            i_slint_backend_testing::ElementHandle::find_by_accessible_label(
                &app.ui,
                "Global JVM arguments"
            )
            .next()
            .is_some(),
            "global JVM arguments text area must expose its accessible label"
        );
        capture_visual(&app.ui, "settings-advanced-dark-900x620", 900.0, 620.0);
        click_accessible(&app.ui, "Close Settings");
        assert_eq!(app.ui.get_current_view(), 0);
        click_accessible(&app.ui, "Account menu, active account Beta");
        assert!(app.ui.get_account_menu_open());
        app.ui.set_account_menu_open(false);

        // Loader UI: create dialog chips, editor Version section, and loader removal.
        let loader_id = "fabric-loader-0.16.10-test-release";
        let loader_profile = format!(
            "{{\"id\":\"{loader_id}\",\"inheritsFrom\":\"test-release\",\"mainClass\":\"net.fabricmc.loader.impl.launch.knot.KnotClient\",\"libraries\":[]}}"
        );
        let profile_path = data_dir
            .join("meta/loaders/test-release")
            .join(format!("{loader_id}.json"));
        fs::create_dir_all(profile_path.parent().unwrap()).unwrap();
        fs::write(&profile_path, &loader_profile).unwrap();
        let instance_meta_path = data_dir.join("instances/Demo/instance.json");
        let mut instance_meta: Value =
            serde_json::from_slice(&fs::read(&instance_meta_path).unwrap()).unwrap();
        instance_meta["loader"] = json!("Fabric");
        instance_meta["loader_version"] = json!("0.16.10");
        instance_meta["loader_id"] = json!(loader_id);
        instance_meta["loader_profile_sha256"] = json!(sha256_hex(loader_profile.as_bytes()));
        instance_meta["base_main_class"] = json!("com.example.Main");
        instance_meta["main_class"] = json!("net.fabricmc.loader.impl.launch.knot.KnotClient");
        instance_meta["loader_outputs"] = json!([]);
        fs::write(
            &instance_meta_path,
            serde_json::to_vec(&instance_meta).unwrap(),
        )
        .unwrap();
        let keep_file = data_dir.join("instances/Demo/minecraft/keep-loader-data.txt");
        fs::create_dir_all(keep_file.parent().unwrap()).unwrap();
        fs::write(&keep_file, b"keep").unwrap();
        app.ui.invoke_refresh_state();
        wait_for_idle(&app);
        assert_eq!(app.ui.get_selected_loader(), "Fabric");
        assert_eq!(app.ui.get_selected_loader_version(), "0.16.10");
        assert_eq!(
            app.ui.get_selected_icon_variant(),
            2,
            "explicit custom icon must survive a loader change"
        );
        instance_meta["icon"] = json!("auto");
        fs::write(
            &instance_meta_path,
            serde_json::to_vec(&instance_meta).unwrap(),
        )
        .unwrap();
        app.ui.invoke_refresh_state();
        wait_for_idle(&app);
        assert_eq!(
            app.ui.get_selected_icon_variant(),
            9,
            "auto Fabric instances use Fabric-default artwork"
        );

        app.ui.set_create_dialog_open(true);
        app.ui.invoke_create_dialog_opened();
        for label in [
            "Select loader Vanilla",
            "Select loader Fabric",
            "Select loader Quilt",
            "Select loader Forge",
            "Select loader NeoForge",
        ] {
            assert!(
                i_slint_backend_testing::ElementHandle::find_by_accessible_label(&app.ui, label)
                    .next()
                    .is_some(),
                "missing loader chip {label}"
            );
        }
        app.ui.set_create_dialog_open(false);

        click_accessible(&app.ui, "Edit Instance");
        click_accessible(&app.ui, "Version");
        wait_for_idle(&app);
        assert_eq!(app.ui.get_editor_loader_choice(), "Fabric");
        assert_eq!(app.ui.get_editor_loader_version_choice(), "0.16.10");
        capture_visual(&app.ui, "editor-version-dark-1000x900", 1000.0, 900.0);
        click_accessible(&app.ui, "Remove Loader");
        wait_for_idle(&app);
        assert_eq!(app.ui.get_selected_loader(), "Vanilla");
        assert_eq!(app.ui.get_selected_loader_version(), "");
        assert_eq!(
            app.ui.get_selected_icon_variant(),
            0,
            "auto Vanilla release instances use Vanilla release artwork"
        );
        let removed_meta: Value =
            serde_json::from_slice(&fs::read(&instance_meta_path).unwrap()).unwrap();
        assert_eq!(removed_meta["loader"], json!("Vanilla"));
        assert_eq!(fs::read(&keep_file).unwrap(), b"keep");
        assert!(!data_dir.join("instances/.locks/Demo.lock").exists());

        // Loader-default artwork in the library (Fabric/Quilt/Forge/NeoForge).
        for (name, loader, loader_version, loader_id) in [
            (
                "FabricLab",
                "Fabric",
                "0.16.10",
                "fabric-loader-0.16.10-test-release",
            ),
            (
                "QuiltLab",
                "Quilt",
                "0.30.2",
                "quilt-loader-0.30.2-test-release",
            ),
            ("ForgeLab", "Forge", "52.1.22", "forge-52.1.22-test-release"),
            (
                "NeoForgeLab",
                "NeoForge",
                "21.1.269",
                "neoforge-21.1.269-test-release",
            ),
        ] {
            let dir = data_dir.join("instances").join(name);
            fs::create_dir_all(dir.join("minecraft")).unwrap();
            let mut meta = removed_meta.clone();
            meta["name"] = json!(name);
            meta["loader"] = json!(loader);
            meta["loader_version"] = json!(loader_version);
            meta["loader_id"] = json!(loader_id);
            meta["loader_profile_sha256"] = json!("b".repeat(64));
            meta["icon"] = json!("auto");
            fs::write(
                dir.join("instance.json"),
                serde_json::to_vec(&meta).unwrap(),
            )
            .unwrap();
        }
        app.ui.set_current_view(0);
        app.ui.invoke_refresh_state();
        wait_for_idle(&app);
        app.ui.invoke_select_instance_by_name("ForgeLab".into());
        assert_eq!(app.ui.get_selected_loader(), "Forge");
        assert_eq!(
            app.ui.get_selected_icon_variant(),
            11,
            "auto Forge instances use Forge-default artwork"
        );
        capture_visual(&app.ui, "main-loaders-dark-1000x720", 1000.0, 720.0);
        capture_visual(&app.ui, "main-loaders-dark-900x620", 900.0, 620.0);
        capture_visual_with_theme(
            &app.ui,
            "main-loaders-light-1000x720",
            1000.0,
            720.0,
            "light",
        );
        app.ui.invoke_select_instance_by_name("Demo".into());

        // Offline mode setting, offline account management, and readiness UI.
        app.ui.set_current_view(2);
        app.ui.set_settings_section("general".into());
        wait_for_idle(&app);
        click_accessible(&app.ui, "Offline mode");
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("offline_mode = true"),
            "config: {config_text}"
        );
        assert!(app.ui.get_offline_mode());
        click_accessible(&app.ui, "Offline mode");
        click_accessible(&app.ui, "Save Changes");
        wait_for_idle(&app);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("offline_mode = false"),
            "config: {config_text}"
        );
        assert!(!app.ui.get_offline_mode());

        app.ui.set_settings_section("accounts".into());
        wait_for_idle(&app);
        click_accessible(&app.ui, "Add Offline Account");
        assert_visible_text_inputs_labeled(&app.ui);
        capture_visual(&app.ui, "offline-account-dialog", 1000.0, 900.0);
        capture_visual(&app.ui, "offline-account-dialog-900x620", 900.0, 620.0);
        assert!(app.ui.get_offline_account_open());
        app.ui.set_offline_account_username("LocalGui".into());
        click_accessible(&app.ui, "Create Offline Account");
        wait_for_idle(&app);
        assert!(!app.ui.get_offline_account_open());
        let accounts = app.ui.get_accounts();
        let offline_item = (0..accounts.row_count())
            .filter_map(|index| accounts.row_data(index))
            .find(|item| item.name == "LocalGui")
            .expect("offline account appears in GUI");
        assert_eq!(offline_item.account_type, "offline");
        assert_eq!(
            offline_item.uuid.to_string(),
            app.ui.get_account_uuid().to_string()
        );
        assert!(!offline_item.account_id.to_string().is_empty());
        assert_eq!(app.ui.get_account_name(), "LocalGui");
        assert!(app
            .ui
            .get_account_status()
            .to_string()
            .contains("local offline"));
        let gui_store: Value =
            serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap())
                .unwrap();
        let local_id = gui_store["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["name"] == "LocalGui")
            .unwrap()["account_id"]
            .as_str()
            .unwrap()
            .to_string();
        click_accessible(&app.ui, "Rename offline account LocalGui");
        assert!(app.ui.get_offline_account_open());
        app.ui.set_offline_account_username("LocalRenamed".into());
        click_accessible(&app.ui, "Rename Account");
        wait_for_idle(&app);
        let accounts = app.ui.get_accounts();
        let renamed = (0..accounts.row_count())
            .filter_map(|index| accounts.row_data(index))
            .find(|item| item.name == "LocalRenamed")
            .expect("renamed offline account appears in GUI");
        assert_eq!(renamed.account_type, "offline");
        assert_eq!(renamed.account_id.to_string(), local_id);
        click_accessible(&app.ui, "Remove offline account LocalRenamed");
        wait_for_idle(&app);
        let accounts = app.ui.get_accounts();
        assert!(!(0..accounts.row_count())
            .filter_map(|index| accounts.row_data(index))
            .any(|item| item.name == "LocalRenamed"));

        app.ui.set_current_view(0);
        wait_for_idle(&app);
        click_accessible(&app.ui, "Launch Options");
        assert!(app.ui.get_launch_options_open());
        capture_visual(
            &app.ui,
            "launch-options-dialog-dark-1000x900",
            1000.0,
            900.0,
        );
        capture_visual(&app.ui, "launch-options-dialog-dark-900x620", 900.0, 620.0);
        click_accessible(&app.ui, "Check Offline");
        wait_for_idle(&app);
        assert!(app.ui.get_offline_readiness_open());
        assert!(app
            .ui
            .get_offline_readiness_report()
            .to_string()
            .contains("["));
        capture_visual(&app.ui, "offline-readiness-dialog-900x620", 900.0, 620.0);
        click_accessible(&app.ui, "Close");
        wait_for_idle(&app);
        assert!(!app.ui.get_offline_readiness_open());

        app.ui.set_about_dialog_open(true);
        capture_visual(&app.ui, "about-dialog", 1000.0, 900.0);
        capture_visual(&app.ui, "about-dialog-900x620", 900.0, 620.0);
        app.ui.set_about_dialog_open(false);
        app.ui.set_shortcuts_dialog_open(true);
        capture_visual_macos_mode(&app.ui, "shortcuts-dialog-macos-1000x900", 1000.0, 900.0);
        capture_visual_macos_mode(&app.ui, "shortcuts-dialog-macos-900x620", 900.0, 620.0);
        app.ui.set_shortcuts_dialog_open(false);
        app.ui.set_current_view(0);
        app.ui.set_theme_mode("light".into());
        apply_appearance(&app.ui);
        capture_visual(&app.ui, "main-light-1000x900", 1000.0, 900.0);
        app.ui.set_theme_mode("dark".into());
        apply_appearance(&app.ui);
        app.ui.invoke_cancel_task();
        assert!(app.ui.get_status_text().contains("Cancelling"));
        assert!(native_ui::cancel_requested());
        native_ui::reset_cancel();
    }
}
