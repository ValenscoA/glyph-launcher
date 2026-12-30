use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::Mutex;

use rune::{ContextError, Module};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiEvent {
    Log {
        stream: String,
        line: String,
    },
    Progress {
        current: i64,
        total: i64,
        message: String,
    },
    Status {
        message: String,
    },
    DeviceCode {
        verification_uri: String,
        user_code: String,
        expires_in: i64,
    },
}

static SINK: Mutex<Option<Sender<UiEvent>>> = Mutex::new(None);
static CANCEL: AtomicBool = AtomicBool::new(false);
#[cfg(test)]
pub(crate) static UI_TEST_LOCK: Mutex<()> = Mutex::new(());

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["ui"])?;
    m.function("log", emit_log).build()?;
    m.function("progress", emit_progress).build()?;
    m.function("status", emit_status).build()?;
    m.function("device_code", emit_device_code).build()?;
    m.function("cancel_requested", cancel_requested).build()?;
    m.function("active", active).build()?;
    Ok(m)
}

/// Install the GUI event sink for the current task and reset cancellation.
pub fn set_sink(sender: Sender<UiEvent>) {
    if let Ok(mut guard) = SINK.lock() {
        *guard = Some(sender);
    }
    CANCEL.store(false, Ordering::SeqCst);
}

/// Remove the GUI event sink after a task completes.
pub fn clear_sink() {
    if let Ok(mut guard) = SINK.lock() {
        *guard = None;
    }
}

pub fn request_cancel() {
    CANCEL.store(true, Ordering::SeqCst);
}

pub fn reset_cancel() {
    CANCEL.store(false, Ordering::SeqCst);
}

pub fn cancel_requested() -> bool {
    CANCEL.load(Ordering::SeqCst)
}

pub fn should_cancel() -> bool {
    cancel_requested() && active()
}

fn active() -> bool {
    SINK.lock().map(|guard| guard.is_some()).unwrap_or(false)
}

fn emit(event: UiEvent) {
    if let Ok(guard) = SINK.lock() {
        if let Some(sender) = guard.as_ref() {
            let _ = sender.send(event);
        }
    }
}

pub(crate) fn emit_log(stream: &str, line: &str) {
    emit(UiEvent::Log {
        stream: stream.to_string(),
        line: line.to_string(),
    });
}

pub(crate) fn emit_progress(current: i64, total: i64, message: &str) {
    emit(UiEvent::Progress {
        current,
        total,
        message: message.to_string(),
    });
}

pub(crate) fn emit_status(message: &str) {
    emit(UiEvent::Status {
        message: message.to_string(),
    });
}

pub(crate) fn emit_device_code(verification_uri: &str, user_code: &str, expires_in: i64) {
    emit(UiEvent::DeviceCode {
        verification_uri: verification_uri.to_string(),
        user_code: user_code.to_string(),
        expires_in,
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn reports_sink_activity() {
        let _guard = UI_TEST_LOCK
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (tx, rx) = mpsc::channel();
        set_sink(tx);
        assert!(active());
        assert!(!cancel_requested());
        emit_progress(2, 4, "working");
        emit_status("ready");
        emit_log("stdout", "hello");
        emit_device_code("https://example.invalid/device", "ABCD-EFGH", 600);
        let events: Vec<UiEvent> = rx.try_iter().collect();
        assert_eq!(events.len(), 4);
        assert_eq!(
            events[0],
            UiEvent::Progress {
                current: 2,
                total: 4,
                message: "working".to_string()
            }
        );
        assert_eq!(
            events[1],
            UiEvent::Status {
                message: "ready".to_string()
            }
        );
        assert_eq!(
            events[2],
            UiEvent::Log {
                stream: "stdout".to_string(),
                line: "hello".to_string()
            }
        );
        assert_eq!(
            events[3],
            UiEvent::DeviceCode {
                verification_uri: "https://example.invalid/device".to_string(),
                user_code: "ABCD-EFGH".to_string(),
                expires_in: 600,
            }
        );
        clear_sink();
        assert!(!active());
        emit_status("ignored");
        assert!(rx.try_recv().is_err());
    }
}
