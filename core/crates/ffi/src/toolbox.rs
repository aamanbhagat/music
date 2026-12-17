//! Installing the helper programs the Mac app downloads music with.

use crate::{CadenceCore, CoreError, ToolStatus};
use cadence_tools::{Progress, Step, Tool, Toolbox};
use std::sync::atomic::Ordering;

type Result<T> = std::result::Result<T, CoreError>;

fn tools_error(e: cadence_tools::ToolError) -> CoreError {
    CoreError::Tools {
        message: e.to_string(),
    }
}

impl CadenceCore {
    fn toolbox(&self) -> Toolbox {
        Toolbox::new(self.shared.paths.root.join("tools"))
    }

    fn report_tools(&self, p: &Progress) {
        if let Some(observer) = self.shared.observer() {
            let step = match p.step {
                Step::Checking => "checking",
                Step::Downloading => "downloading",
                Step::Verifying => "verifying",
                Step::Installing => "installing",
                Step::Done => "done",
            };
            observer.tools_progress(
                p.tool.name().to_string(),
                step.to_string(),
                p.bytes_done as i64,
            );
        }
    }

    /// Run `work` unless another install is already running.
    fn exclusive_tools<T>(&self, work: impl FnOnce(&Toolbox) -> Result<T>) -> Result<T> {
        if self.installing_tools.swap(true, Ordering::SeqCst) {
            return Err(CoreError::Tools {
                message: "The tools are already being installed.".into(),
            });
        }
        struct Reset<'a>(&'a std::sync::atomic::AtomicBool);
        impl Drop for Reset<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::SeqCst);
            }
        }
        let _reset = Reset(&self.installing_tools);
        work(&self.toolbox())
    }
}

#[uniffi::export]
impl CadenceCore {
    /// What is installed. Runs each program once to read its version, so
    /// call it off the main thread.
    pub fn tool_status(&self) -> ToolStatus {
        let tools = self.toolbox();
        let ytdlp = tools.installed(Tool::YtDlp);
        let deno = tools.installed(Tool::Deno);
        ToolStatus {
            supported: cadence_tools::Platform::current().is_some(),
            ytdlp_path: ytdlp
                .as_ref()
                .map(|t| t.path.to_string_lossy().into_owned()),
            ytdlp_version: ytdlp.and_then(|t| t.version),
            deno_path: deno.as_ref().map(|t| t.path.to_string_lossy().into_owned()),
            deno_version: deno.and_then(|t| t.version),
        }
    }

    /// Download and install whichever helper programs are missing. Takes a
    /// while on first use; progress is reported to the observer. Returns
    /// the names of what was installed.
    pub fn install_tools(&self) -> Result<Vec<String>> {
        self.exclusive_tools(|tools| {
            let done = tools
                .install_missing(&mut |p| self.report_tools(&p))
                .map_err(tools_error)?;
            Ok(done.iter().map(|t| t.name().to_string()).collect())
        })
    }

    /// Install newer releases of the helper programs, if there are any.
    /// YouTube changes often, so the downloader needs to keep up. Returns
    /// the names of what was updated.
    pub fn update_tools(&self) -> Result<Vec<String>> {
        self.exclusive_tools(|tools| {
            let done = tools
                .update(&mut |p| self.report_tools(&p))
                .map_err(tools_error)?;
            Ok(done.iter().map(|t| t.name().to_string()).collect())
        })
    }
}
