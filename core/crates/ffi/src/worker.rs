//! Background thread that works through the download queue.

use crate::Shared;
use cadence_db::Library;
use cadence_ingest::{Engine, Event, Step};
use cadence_model::now_ms;
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

#[derive(Default)]
struct State {
    running: bool,
    stop: bool,
    /// Set when new work arrived while the thread was busy or asleep.
    wake: bool,
}

struct Signal {
    state: Mutex<State>,
    cond: Condvar,
}

pub(crate) struct Worker {
    shared: Arc<Shared>,
    signal: Arc<Signal>,
    handle: Mutex<Option<JoinHandle<()>>>,
}

/// Longest the worker sleeps without re-checking the queue.
const MAX_NAP: Duration = Duration::from_secs(300);
/// Pause after an unexpected error, so a broken state cannot spin.
const ERROR_PAUSE: Duration = Duration::from_secs(10);
/// Minimum gap between progress callbacks.
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);

impl Worker {
    pub fn new(shared: Arc<Shared>) -> Self {
        Worker {
            shared,
            signal: Arc::new(Signal {
                state: Mutex::new(State::default()),
                cond: Condvar::new(),
            }),
            handle: Mutex::new(None),
        }
    }

    pub fn is_running(&self) -> bool {
        self.signal.state.lock().map(|s| s.running).unwrap_or(false)
    }

    pub fn start(&self) {
        let mut handle = self.handle.lock().unwrap_or_else(|p| p.into_inner());
        {
            let mut state = self.signal.state.lock().unwrap_or_else(|p| p.into_inner());
            if state.running {
                state.stop = false; // cancel a pending stop
                return;
            }
            state.running = true;
            state.stop = false;
        }
        // A previous thread has finished by now; reap it.
        if let Some(old) = handle.take() {
            let _ = old.join();
        }
        let shared = self.shared.clone();
        let signal = self.signal.clone();
        *handle = Some(std::thread::spawn(move || {
            run(&shared, &signal);
            let mut state = signal.state.lock().unwrap_or_else(|p| p.into_inner());
            state.running = false;
            state.stop = false;
        }));
    }

    pub fn stop(&self) {
        let mut state = self.signal.state.lock().unwrap_or_else(|p| p.into_inner());
        if state.running {
            state.stop = true;
            self.signal.cond.notify_all();
        }
    }

    /// Tell the worker there is new work.
    pub fn wake(&self) {
        let mut state = self.signal.state.lock().unwrap_or_else(|p| p.into_inner());
        state.wake = true;
        self.signal.cond.notify_all();
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.stop();
        if let Ok(mut handle) = self.handle.lock() {
            if let Some(h) = handle.take() {
                let _ = h.join();
            }
        }
    }
}

/// Sleep until woken, stopped, or `nap` has passed. Returns `false` when
/// the worker should exit.
fn rest(signal: &Signal, nap: Duration) -> bool {
    let deadline = Instant::now() + nap;
    let mut state = signal.state.lock().unwrap_or_else(|p| p.into_inner());
    loop {
        if state.stop {
            return false;
        }
        if state.wake {
            state.wake = false;
            return true;
        }
        let now = Instant::now();
        if now >= deadline {
            return true;
        }
        state = signal
            .cond
            .wait_timeout(state, deadline - now)
            .map(|(s, _)| s)
            .unwrap_or_else(|p| p.into_inner().0);
    }
}

fn should_stop(signal: &Signal) -> bool {
    signal.state.lock().map(|s| s.stop).unwrap_or(true)
}

fn run(shared: &Shared, signal: &Signal) {
    let mut library = loop {
        match Library::open(shared.paths.database()) {
            Ok(lib) => break lib,
            Err(_) => {
                if !rest(signal, ERROR_PAUSE) {
                    return;
                }
            }
        }
    };

    while !should_stop(signal) {
        // Clear the wake flag before looking at the queue, so work added
        // while we look is not missed.
        if let Ok(mut state) = signal.state.lock() {
            state.wake = false;
        }
        let fetcher = shared.fetcher();
        let observer = shared.observer();
        let mut last_progress: Option<Instant> = None;
        let step =
            Engine::new(&mut library, &shared.paths, &fetcher).run_next(&mut |event| match event {
                Event::Started(_) => shared.notify_jobs(),
                Event::Progress { job_id, progress } => {
                    let due = last_progress.is_none_or(|t| t.elapsed() >= PROGRESS_INTERVAL);
                    let finished = progress.bytes_total == Some(progress.bytes_done);
                    if due || finished {
                        last_progress = Some(Instant::now());
                        if let Some(o) = &observer {
                            o.job_progress(job_id, progress.bytes_done, progress.bytes_total);
                        }
                    }
                }
            });

        match step {
            Ok(Step::Idle { next_at }) => {
                let nap = match next_at {
                    Some(at) => Duration::from_millis((at - now_ms()).max(0) as u64).min(MAX_NAP),
                    None => MAX_NAP,
                };
                // Re-check for a wake-up that raced with the queue check.
                let woken = signal.state.lock().map(|s| s.wake).unwrap_or(false);
                if !woken && !rest(signal, nap.max(Duration::from_millis(50))) {
                    return;
                }
            }
            Ok(Step::TrackAdded { .. }) | Ok(Step::PlaylistSynced { .. }) => {
                shared.notify_library();
                shared.notify_jobs();
            }
            Ok(Step::TrackSkipped { .. }) | Ok(Step::Failed { .. }) => shared.notify_jobs(),
            Err(_) => {
                shared.notify_jobs();
                if !rest(signal, ERROR_PAUSE) {
                    return;
                }
            }
        }
    }
}
