//! Small, scoped Windows OS/security primitives.
//!
//! Launcher policy (paths, validation, shortcut decisions, argument construction)
//! remains in Rune. This module only wraps Win32/COM calls that cannot be done
//! portably: shell links, AppUserModelID, error dialogs, and Job Objects for
//! bounded process-tree cleanup.

use std::io;

#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
#[derive(Clone, Debug)]
pub(crate) struct ShellLinkSpec<'a> {
    pub(crate) destination: &'a str,
    pub(crate) target: &'a str,
    pub(crate) arguments: &'a str,
    pub(crate) working_dir: &'a str,
    pub(crate) icon_path: &'a str,
    pub(crate) description: &'a str,
    pub(crate) app_id: &'a str,
}

#[cfg(not(target_os = "windows"))]
pub(crate) struct ProcessJob;

#[cfg(not(target_os = "windows"))]
impl ProcessJob {
    pub(crate) fn attach(_child: &tokio::process::Child) -> Self {
        Self
    }
}

#[cfg(not(target_os = "windows"))]
pub(crate) fn set_app_user_model_id(_id: &str) -> io::Result<()> {
    Ok(())
}

#[cfg(not(target_os = "windows"))]
pub(crate) fn create_shell_link(_spec: &ShellLinkSpec<'_>) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Windows shortcuts are only supported on Windows",
    ))
}

#[cfg(target_os = "windows")]
mod imp {
    use super::*;
    use std::ffi::c_void;
    use std::fs;
    use std::mem::size_of;
    use std::path::Path;

    use windows::core::{Interface, GUID, HSTRING, PCWSTR};
    use windows::Win32::Foundation::{CloseHandle, HANDLE, PROPERTYKEY, RPC_E_CHANGED_MODE};
    use windows::Win32::System::Com::StructuredStorage::PROPVARIANT;
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, IPersistFile, CLSCTX_INPROC_SERVER,
        COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
    };
    use windows::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
        SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    use windows::Win32::UI::Shell::PropertiesSystem::IPropertyStore;
    use windows::Win32::UI::Shell::{
        IShellLinkW, SetCurrentProcessExplicitAppUserModelID, ShellLink,
    };
    use windows::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, MB_OK};

    pub(crate) struct ProcessJob {
        handle: Option<HANDLE>,
    }

    impl ProcessJob {
        pub(crate) fn attach(child: &tokio::process::Child) -> Self {
            let Some(raw) = child.raw_handle() else {
                return Self { handle: None };
            };
            let handle = unsafe {
                let job = match CreateJobObjectW(None, PCWSTR::null()) {
                    Ok(job) => job,
                    Err(error) => {
                        tracing::warn!("could not create Windows Job Object: {error}");
                        return Self { handle: None };
                    }
                };
                let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
                info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                if let Err(error) = SetInformationJobObject(
                    job,
                    JobObjectExtendedLimitInformation,
                    &info as *const _ as *const c_void,
                    size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                ) {
                    tracing::warn!("could not configure Windows Job Object: {error}");
                    let _ = CloseHandle(job);
                    return Self { handle: None };
                }
                let process = HANDLE(raw as *mut c_void);
                if let Err(error) = AssignProcessToJobObject(job, process) {
                    tracing::warn!("could not assign child process to Windows Job Object: {error}");
                    let _ = CloseHandle(job);
                    return Self { handle: None };
                }
                Some(job)
            };
            Self { handle }
        }
    }

    impl Drop for ProcessJob {
        fn drop(&mut self) {
            if let Some(handle) = self.handle.take() {
                unsafe {
                    let _ = CloseHandle(handle);
                }
            }
        }
    }

    pub(crate) fn set_app_user_model_id(id: &str) -> io::Result<()> {
        let id = HSTRING::from(id);
        unsafe { SetCurrentProcessExplicitAppUserModelID(&id) }
            .map_err(|error| io::Error::other(format!("could not set AppUserModelID: {error}")))
    }

    pub(crate) fn show_message_box(title: &str, text: &str) {
        let title = HSTRING::from(title);
        let text = HSTRING::from(text);
        unsafe {
            let _ = MessageBoxW(None, &text, &title, MB_OK | MB_ICONERROR);
        }
    }

    pub(crate) fn prepare_shell_link_target(destination: &Path, target: &Path) -> io::Result<()> {
        if !target.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                format!("shortcut target is not a file: {}", target.display()),
            ));
        }
        if let Some(parent) = destination.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        Ok(())
    }

    pub(crate) fn create_shell_link(spec: &ShellLinkSpec<'_>) -> io::Result<()> {
        let destination = Path::new(spec.destination);
        let target = Path::new(spec.target);
        prepare_shell_link_target(destination, target)?;
        let destination_wide = HSTRING::from(spec.destination);
        let target_wide = HSTRING::from(spec.target);
        let arguments_wide = HSTRING::from(spec.arguments);
        let working_dir_wide = HSTRING::from(spec.working_dir);
        let icon_wide = HSTRING::from(spec.icon_path);
        let description_wide = HSTRING::from(spec.description);

        unsafe {
            let initialize_result =
                CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
            let should_uninitialize = if initialize_result.is_ok() {
                true
            } else if initialize_result == RPC_E_CHANGED_MODE {
                false
            } else {
                return Err(io::Error::other(format!(
                    "could not initialize COM for shortcut creation: {initialize_result:?}"
                )));
            };

            let operation = (|| -> windows::core::Result<()> {
                let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
                link.SetPath(&target_wide)?;
                if !spec.arguments.is_empty() {
                    link.SetArguments(&arguments_wide)?;
                }
                if !spec.working_dir.is_empty() {
                    link.SetWorkingDirectory(&working_dir_wide)?;
                }
                if !spec.description.is_empty() {
                    link.SetDescription(&description_wide)?;
                }
                if !spec.icon_path.is_empty() {
                    link.SetIconLocation(&icon_wide, 0)?;
                }
                link.SetShowCmd(windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL)?;

                if !spec.app_id.is_empty() {
                    if let Ok(store) = link.cast::<IPropertyStore>() {
                        let key = PROPERTYKEY {
                            fmtid: GUID::from_u128(0x9f4c2855_9f79_4b39_a8d0_e1d42de1d5f3),
                            pid: 5,
                        };
                        let value = PROPVARIANT::from(spec.app_id);
                        let _ = store.SetValue(&key, &value);
                        let _ = store.Commit();
                    }
                }

                let persist: IPersistFile = link.cast()?;
                persist.Save(&destination_wide, true)?;
                Ok(())
            })();

            if should_uninitialize {
                CoUninitialize();
            }
            operation.map_err(|error| {
                io::Error::other(format!("could not create Windows shortcut: {error}"))
            })
        }
    }
}

#[cfg(target_os = "windows")]
pub(crate) use imp::{create_shell_link, set_app_user_model_id, show_message_box, ProcessJob};
