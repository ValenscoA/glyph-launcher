use std::cell::RefCell;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use anyhow::{anyhow, Context as _, Result};
use rune::runtime::RuntimeContext;
use rune::Unit;
use serde_json::{json, Value};
use slint::{ComponentHandle, ModelRc, Timer, TimerMode, VecModel};

use crate::host::{self, HostInfo};
use crate::native::ui::{self as native_ui, UiEvent};

slint::include_modules!();

const MAX_LOG_CHARS: usize = 200_000;

#[derive(Clone, Debug)]
struct InstanceRecord {
    name: String,
    version_id: String,
    version_type: String,
    main_class: String,
    java_required: i32,
    java_path: String,
    java_major: i32,
    jvm_args: Vec<String>,
    window_width: i32,
    window_height: i32,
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
}

struct AppState {
    instances: Vec<InstanceRecord>,
    versions: Vec<VersionRecord>,
    java: Vec<JavaRecord>,
    selected_instance: Option<String>,
    log_buffer: String,
}

impl AppState {
    fn new() -> Self {
        Self {
            instances: Vec::new(),
            versions: Vec::new(),
            java: Vec::new(),
            selected_instance: None,
            log_buffer: String::new(),
        }
    }

    fn append_log(&mut self, text: &str) {
        self.log_buffer.push_str(text);
        if self.log_buffer.len() > MAX_LOG_CHARS {
            let mut cut = self.log_buffer.len() - MAX_LOG_CHARS;
            while cut < self.log_buffer.len() && !self.log_buffer.is_char_boundary(cut) {
                cut += 1;
            }
            self.log_buffer.drain(..cut);
        }
    }
}

struct WorkerConfig {
    rune_dir: PathBuf,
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
}

pub(crate) struct GuiApp {
    ui: MainWindow,
    state: Rc<RefCell<AppState>>,
    shared: Arc<Shared>,
    ui_rx: Rc<Receiver<UiEvent>>,
    result_rx: Rc<Receiver<WorkerResponse>>,
}

impl GuiApp {
    pub(crate) fn new(rune_dir: PathBuf, host: HostInfo) -> Result<Self> {
        let (ui_tx, ui_rx) = mpsc::channel();
        let (result_tx, result_rx) = mpsc::channel();
        let (command_tx, command_rx) = mpsc::channel();
        let config = WorkerConfig {
            rune_dir,
            data_dir: host.data_dir.clone(),
            launcher_version: host.launcher_version.clone(),
            launcher_name: host.launcher_name.clone(),
            mc_os: host.mc_os.clone(),
            mc_arch: host.mc_arch.clone(),
            os_version: host.os_version.clone(),
        };
        thread::Builder::new()
            .name("glyph-rune-worker".to_string())
            .spawn(move || worker_main(config, command_rx, ui_tx, result_tx))
            .context("spawning Rune GUI worker thread")?;

        let ui = MainWindow::new().map_err(|error| anyhow!("creating Slint window: {error}"))?;
        let state = Rc::new(RefCell::new(AppState::new()));
        let shared = Arc::new(Shared {
            worker_tx: command_tx,
            next_id: AtomicU64::new(1),
            pending_id: AtomicU64::new(0),
            pending_action: Mutex::new(String::new()),
            busy: AtomicBool::new(false),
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
        app.ui.set_status_text("Loading launcher state...".into());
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

    #[cfg(test)]
    fn select_instance_for_test(&self, index: usize) {
        select_instance_by_index(&self.ui, &self.state, index);
    }
}

pub(crate) fn run_gui(rune_dir: PathBuf, host: HostInfo) -> Result<()> {
    let app = GuiApp::new(rune_dir, host)?;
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
    let compiled = host::compile_launcher(&config.rune_dir);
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
    ui.set_status_text(format!("Working: {action}...").into());
    if let Err(error) = shared.worker_tx.send(WorkerCommand {
        id,
        request_json: request.to_string(),
    }) {
        shared.busy.store(false, Ordering::SeqCst);
        shared.pending_id.store(0, Ordering::SeqCst);
        ui.set_busy(false);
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
    loop {
        match ui_rx.try_recv() {
            Ok(UiEvent::Log { stream, line }) => {
                let prefix = if stream == "stderr" { "[stderr] " } else { "" };
                state.borrow_mut().append_log(&format!("{prefix}{line}\n"));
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
            Err(TryRecvError::Empty) | Err(TryRecvError::Disconnected) => break,
        }
    }
    if log_changed {
        let text = state.borrow().log_buffer.clone();
        ui.set_log_text(text.into());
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
    match response.result {
        Err(error) => {
            let message = format!("{action} failed: {error}");
            ui.set_status_text(message.clone().into());
            state.borrow_mut().append_log(&format!("error: {error}\n"));
            let text = state.borrow().log_buffer.clone();
            ui.set_log_text(text.into());
        }
        Ok(text) => match serde_json::from_str::<Value>(&text) {
            Err(error) => {
                let message = format!("invalid GUI response for {action}: {error}");
                ui.set_status_text(message.into());
            }
            Ok(value) => {
                if value.get("ok").and_then(Value::as_bool) == Some(true) {
                    if let Some(state_value) = value.get("state") {
                        apply_state(ui, state, state_value);
                    }
                    if action == "java_probe" {
                        if let Some(result) = value.get("result") {
                            if let Some(path) = result.get("path").and_then(Value::as_str) {
                                ui.set_custom_java_path(path.into());
                            }
                            let major = result.get("major").and_then(Value::as_i64).unwrap_or(0);
                            let version =
                                result.get("version").and_then(Value::as_str).unwrap_or("");
                            let arch = result.get("arch").and_then(Value::as_str).unwrap_or("");
                            let vendor = result.get("vendor").and_then(Value::as_str).unwrap_or("");
                            ui.set_probed_java(
                                format!("Java {major} · {version} · {arch} · {vendor}").into(),
                            );
                        }
                    }
                    if action == "logs" {
                        if let Some(logs) = value.get("logs").and_then(Value::as_str) {
                            state.borrow_mut().log_buffer = logs.to_string();
                            ui.set_log_text(logs.into());
                        }
                    }
                    if let Some(message) = value.get("message").and_then(Value::as_str) {
                        ui.set_status_text(message.into());
                    } else if action == "state" {
                        ui.set_status_text("Ready".into());
                    }
                } else {
                    let error = value
                        .get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("unknown error");
                    ui.set_status_text(format!("{action} failed: {error}").into());
                    state.borrow_mut().append_log(&format!("error: {error}\n"));
                    let text = state.borrow().log_buffer.clone();
                    ui.set_log_text(text.into());
                }
            }
        },
    }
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

fn apply_state(ui: &MainWindow, state: &Rc<RefCell<AppState>>, value: &Value) {
    let mut st = state.borrow_mut();
    let previous_selection = st.selected_instance.clone();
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
            st.instances.push(InstanceRecord {
                name: value_string(item, "name"),
                version_id: value_string(item, "version_id"),
                version_type: value_string(item, "version_type"),
                main_class: value_string(item, "main_class"),
                java_required: value_i32(item, "java_required"),
                java_path: value_string(item, "java_path"),
                java_major: value_i32(item, "java_major"),
                jvm_args,
                window_width: value_i32(item, "window_width"),
                window_height: value_i32(item, "window_height"),
            });
        }
    }
    let instance_items: Vec<InstanceItem> = st
        .instances
        .iter()
        .map(|record| InstanceItem {
            name: record.name.clone().into(),
            version_id: record.version_id.clone().into(),
            version_type: record.version_type.clone().into(),
            main_class: record.main_class.clone().into(),
            java_required: record.java_required,
            java_path: record.java_path.clone().into(),
            java_major: record.java_major,
            jvm_args: record.jvm_args.join("\n").into(),
            window_width: record.window_width,
            window_height: record.window_height,
        })
        .collect();
    ui.set_instances(ModelRc::new(VecModel::from(instance_items)));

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
    apply_versions(ui, &st);

    st.java.clear();
    if let Some(items) = value.get("java").and_then(Value::as_array) {
        for item in items {
            st.java.push(JavaRecord {
                path: value_string(item, "path"),
                major: value_i32(item, "major"),
                version: value_string(item, "version"),
                vendor: value_string(item, "vendor"),
                arch: value_string(item, "arch"),
            });
        }
    }
    let java_items: Vec<JavaItem> = st
        .java
        .iter()
        .map(|record| JavaItem {
            path: record.path.clone().into(),
            major: record.major,
            version: record.version.clone().into(),
            vendor: record.vendor.clone().into(),
            arch: record.arch.clone().into(),
        })
        .collect();
    ui.set_java_list(ModelRc::new(VecModel::from(java_items)));

    if let Some(account) = value.get("account") {
        let signed_in = account
            .get("signed_in")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        if signed_in {
            let name = value_string(account, "name");
            let status = value_string(account, "status");
            let owned = account
                .get("owned_minecraft")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let suffix = if owned {
                ""
            } else {
                " · no Java entitlement recorded"
            };
            ui.set_account_text(format!("Signed in as {name} · {status}{suffix}").into());
        } else {
            ui.set_account_text("Not signed in — run `glyph login` in a terminal".into());
        }
    }

    if let Some(config) = value.get("config") {
        ui.set_config_manifest_url(value_string(config, "manifest_url").into());
        ui.set_config_resource_url(value_string(config, "resource_base_url").into());
        ui.set_config_client_id(value_string(config, "microsoft_client_id").into());
        ui.set_config_java_path(value_string(config, "java_path").into());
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
    }
    if let Some(data_dir) = value.get("data_dir").and_then(Value::as_str) {
        ui.set_data_dir_text(data_dir.into());
    }

    let selected_index = previous_selection
        .and_then(|name| st.instances.iter().position(|record| record.name == name));
    drop(st);
    match selected_index {
        Some(index) => apply_selected_instance(ui, state, Some(index), false),
        None => apply_selected_instance(ui, state, None, true),
    }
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

fn select_instance_by_index(ui: &MainWindow, state: &Rc<RefCell<AppState>>, index: usize) {
    if index < state.borrow().instances.len() {
        apply_selected_instance(ui, state, Some(index), true);
    }
}

fn apply_selected_instance(
    ui: &MainWindow,
    state: &Rc<RefCell<AppState>>,
    index: Option<usize>,
    clear_quick_play: bool,
) {
    let mut st = state.borrow_mut();
    ui.set_delete_armed(false);
    match index.and_then(|idx| st.instances.get(idx).cloned()) {
        Some(record) => {
            st.selected_instance = Some(record.name.clone());
            let index = st
                .instances
                .iter()
                .position(|item| item.name == record.name)
                .unwrap_or(0) as i32;
            ui.set_selected_instance(index);
            ui.set_selected_instance_name(record.name.clone().into());
            ui.set_selected_instance_version(record.version_id.clone().into());
            ui.set_selected_instance_main(record.main_class.clone().into());
            ui.set_selected_instance_java(record.java_path.clone().into());
            ui.set_selected_instance_required_java(record.java_required);
            ui.set_instance_java_path(record.java_path.clone().into());
            ui.set_instance_jvm_args(record.jvm_args.join("\n").into());
            ui.set_instance_width(record.window_width.to_string().into());
            ui.set_instance_height(record.window_height.to_string().into());
            if clear_quick_play {
                ui.set_quick_server("".into());
                ui.set_quick_world("".into());
            }
        }
        None => {
            st.selected_instance = None;
            ui.set_selected_instance(-1);
            ui.set_selected_instance_name("".into());
            ui.set_selected_instance_version("".into());
            ui.set_selected_instance_main("".into());
            ui.set_selected_instance_java("".into());
            ui.set_selected_instance_required_java(0);
            ui.set_instance_java_path("".into());
            ui.set_instance_jvm_args("".into());
            ui.set_instance_width("0".into());
            ui.set_instance_height("0".into());
            ui.set_quick_server("".into());
            ui.set_quick_world("".into());
        }
    }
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
                let path = ui.get_custom_java_path().to_string();
                if path.trim().is_empty() {
                    ui.set_status_text("Enter or select a Java path first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "java_probe", "path": path.trim()}),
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
                let path = ui.get_custom_java_path().trim().to_string();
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
        let state = state.clone();
        ui.on_use_java_for_instance(move || {
            if let Some(ui) = weak.upgrade() {
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
                let path = ui.get_custom_java_path().trim().to_string();
                if path.is_empty() {
                    ui.set_status_text("Enter or select a Java path first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "instance_java", "name": name, "java_path": path}),
                    "instance_java",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_select_instance(move |index| {
            if let Some(ui) = weak.upgrade() {
                if index >= 0 {
                    select_instance_by_index(&ui, &state, index as usize);
                }
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_select_version(move |id| {
            if let Some(ui) = weak.upgrade() {
                ui.set_create_version(id);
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
        ui.on_version_type_changed(move |release_only| {
            if let Some(ui) = weak.upgrade() {
                ui.set_release_only(release_only);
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
                if name.is_empty() || version.is_empty() {
                    ui.set_status_text("Enter an instance name and select a version.".into());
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
                let source = state.borrow().selected_instance.clone().unwrap_or_default();
                let target = ui.get_copy_target().trim().to_string();
                if source.is_empty() || target.is_empty() {
                    ui.set_status_text("Select an instance and enter a copy target name.".into());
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
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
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
        ui.on_save_instance_settings(move || {
            if let Some(ui) = weak.upgrade() {
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
                let width_text = ui.get_instance_width().to_string();
                let height_text = ui.get_instance_height().to_string();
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
                    "microsoft_client_id": ui.get_config_client_id().trim(),
                    "jvm_args": parse_lines(&ui.get_config_jvm_args()),
                    "verify_on_launch": ui.get_config_verify_on_launch(),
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
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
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
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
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
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({
                        "action": "launch",
                        "name": name,
                        "server": ui.get_quick_server().trim(),
                        "world": ui.get_quick_world().trim(),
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
        ui.on_load_logs(move || {
            if let Some(ui) = weak.upgrade() {
                let name = state.borrow().selected_instance.clone().unwrap_or_default();
                if name.is_empty() {
                    ui.set_status_text("Select an instance first.".into());
                    return;
                }
                send_action(
                    &ui,
                    &shared,
                    json!({"action": "logs", "name": name}),
                    "logs",
                );
            }
        });
    }
    {
        let weak = ui.as_weak();
        let state = state.clone();
        ui.on_clear_log(move || {
            if let Some(ui) = weak.upgrade() {
                state.borrow_mut().log_buffer.clear();
                ui.set_log_text("".into());
            }
        });
    }
    {
        let weak = ui.as_weak();
        ui.on_cancel_task(move || {
            if let Some(ui) = weak.upgrade() {
                native_ui::request_cancel();
                ui.set_status_text("Cancelling current task...".into());
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use slint::Model;
    use std::fs;
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    fn sha1_hex(bytes: &[u8]) -> String {
        use sha1::{Digest, Sha1};
        let digest = Sha1::digest(bytes);
        digest.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(tag: &str) -> Self {
            let nonce = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir()
                .join(format!("glyph-gui-{tag}-{}-{nonce}", std::process::id()));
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

    #[test]
    fn headless_gui_smoke_test() {
        let _ui_guard = crate::native::ui::UI_TEST_LOCK.lock().unwrap();
        i_slint_backend_testing::init_no_event_loop();
        let temp = TestDir::new("smoke");
        let data_dir = temp.0.join("data");
        fs::create_dir_all(data_dir.join("meta/versions")).unwrap();
        fs::create_dir_all(data_dir.join("assets/indexes")).unwrap();
        fs::write(data_dir.join("config.toml"), "verify_on_launch = false\n").unwrap();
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
        let fake_java = fake_jdk.join("bin/java");
        fs::write(&fake_java, b"").unwrap();
        fs::write(
            fake_jdk.join("release"),
            "IMPLEMENTOR=\"Glyph Tests\"\nJAVA_VERSION=\"17.0.2\"\nOS_ARCH=\"x86_64\"\n",
        )
        .unwrap();
        let fake_java_canonical = fs::canonicalize(&fake_java).unwrap();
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

        let rune_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("rune");
        let host = HostInfo::detect(Some(data_dir.clone()));
        let app = GuiApp::new(rune_dir, host).expect("create GUI app");
        wait_for_idle(&app);

        assert_eq!(app.ui.get_instances().row_count(), 1);
        assert_eq!(app.ui.get_instances().row_data(0).unwrap().name, "Demo");
        assert!(
            app.ui.get_versions().row_count() >= 2,
            "version picker should list cached manifest versions"
        );
        assert_eq!(app.ui.get_status_text(), "Ready");
        assert!(app.ui.get_account_text().contains("Not signed in"));
        assert_eq!(
            app.ui.get_config_manifest_url(),
            "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"
        );

        app.select_instance_for_test(0);
        assert_eq!(app.ui.get_selected_instance(), 0);
        assert_eq!(app.ui.get_selected_instance_name(), "Demo");

        app.ui.invoke_preview_launch();
        wait_for_idle(&app);
        let plan_log = app.ui.get_log_text().to_string();
        assert!(
            plan_log.contains("Command (access token redacted)"),
            "plan log: {plan_log}"
        );
        assert!(plan_log.contains("test-release"), "plan log: {plan_log}");

        // Exercise the real Slint button -> Rust callback -> Rune dispatch path.
        app.ui.set_copy_target("DemoCopy".into());
        let copy_buttons: Vec<_> =
            i_slint_backend_testing::ElementHandle::find_by_accessible_label(
                &app.ui,
                "Copy Instance",
            )
            .collect();
        assert_eq!(copy_buttons.len(), 1, "Copy Instance button should exist");
        copy_buttons[0].invoke_accessible_default_action();
        wait_for_idle(&app);
        let names: Vec<String> = (0..app.ui.get_instances().row_count())
            .map(|index| {
                app.ui
                    .get_instances()
                    .row_data(index)
                    .unwrap()
                    .name
                    .to_string()
            })
            .collect();
        assert!(names.contains(&"Demo".to_string()));
        assert!(names.contains(&"DemoCopy".to_string()));
        assert!(data_dir.join("instances/DemoCopy/instance.json").is_file());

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

        app.select_instance_for_test(0);
        app.ui.set_current_tab(3);
        app.ui.set_instance_jvm_args("-Xmx2G".into());
        app.ui.set_instance_width("1024".into());
        app.ui.set_instance_height("768".into());
        app.ui.invoke_save_instance_settings();
        wait_for_idle(&app);
        let metadata: Value =
            serde_json::from_str(&fs::read_to_string(instance_dir.join("instance.json")).unwrap())
                .unwrap();
        assert_eq!(metadata["jvm_args"], json!(["-Xmx2G"]));
        assert_eq!(metadata["window_width"], json!(1024));
        assert_eq!(metadata["window_height"], json!(768));

        fs::create_dir_all(instance_dir.join("logs")).unwrap();
        fs::write(instance_dir.join("logs/latest.log"), "log line one\n").unwrap();
        app.ui.invoke_load_logs();
        wait_for_idle(&app);
        assert!(app.ui.get_log_text().contains("log line one"));

        app.select_instance_for_test(1);
        assert_eq!(app.ui.get_selected_instance_name(), "DemoCopy");
        app.ui.invoke_confirm_delete();
        wait_for_idle(&app);
        assert_eq!(app.ui.get_instances().row_count(), 1);
        assert!(!data_dir.join("instances/DemoCopy").exists());

        app.ui.set_config_concurrency("8".into());
        app.ui.invoke_save_global_settings();
        wait_for_idle(&app);
        let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
        assert!(
            config_text.contains("download_concurrency = 8"),
            "config: {config_text}"
        );

        app.ui.invoke_cancel_task();
        assert!(app.ui.get_status_text().contains("Cancelling"));
        assert!(native_ui::cancel_requested());
        native_ui::reset_cancel();
    }
}
