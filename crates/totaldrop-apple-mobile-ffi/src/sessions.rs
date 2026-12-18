// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

//! Static 2-thread Tokio runtime, monotonic `u64` transfer session registry,
//! and NDJSON event stream engine for `totaldrop-apple-mobile-ffi`.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::sync::oneshot;
use totaldrop_apple_mobile_bridge::{
    AppleMobileL10n, MobileStopToken, MobileTransferConfig, UNIVERSAL_LINK_PREFIX,
    connect_mobile_receive, format_voiceover_code, localize_mobile_error, prepare_mobile_send,
};
use totaldrop_core::{Error as CoreError, Event, PreparedSend, TEXT_FILE, check_destination};
use totaldrop_l10n::{Arg, Strings};

use crate::{
    FFI_ERR_INVALID_ARG, FFI_ERR_INVALID_HANDLE, FFI_ERR_INVALID_STATE, FFI_OK,
    compute_progress_parts,
};

/// Maximum queued events per session before oldest progress ticks are coalesced.
const MAX_QUEUED_EVENTS: usize = 256;

/// Maximum top-level names rendered inline on iOS/tvOS offer previews.
const MAX_OFFER_PREVIEW_NAMES: usize = 10;

/// Bounded grace period given to a session worker on `destroy` so pending
/// Decline or Stop control frames can flush before the task is aborted.
const DESTROY_GRACE_PERIOD: Duration = Duration::from_millis(300);

/// Static 2-thread Tokio runtime driving all async QUIC, crypto, and disk I/O
/// off SwiftUI `@MainActor` threads (ADR 0009).
static RUNTIME: LazyLock<Result<tokio::runtime::Runtime, String>> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .thread_name("totaldrop-ios")
        .build()
        .map_err(|err| err.to_string())
});

fn runtime() -> Option<&'static tokio::runtime::Runtime> {
    RUNTIME.as_ref().ok()
}

fn lock_unpoisoned<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

static SESSIONS: LazyLock<Mutex<HashMap<u64, Arc<SessionEntry>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// JSON-deserializable network and transfer config preserving explicit empty
/// relay/stun strings for loopback tests.
#[derive(Debug, Default, Deserialize)]
pub(crate) struct FfiMobileConfig {
    server: Option<String>,
    relay: Option<String>,
    stun: Option<String>,
    #[serde(default)]
    privacy_mode: bool,
    #[serde(default)]
    stronger_code: bool,
}

impl FfiMobileConfig {
    pub(crate) fn into_mobile_config(self) -> MobileTransferConfig {
        let defaults = MobileTransferConfig::default();
        MobileTransferConfig {
            server: self.server.unwrap_or(defaults.server),
            relay: self.relay.unwrap_or(defaults.relay),
            stun: self.stun.unwrap_or(defaults.stun),
            privacy_mode: self.privacy_mode,
            stronger_code: self.stronger_code,
        }
    }
}

#[derive(Debug)]
enum OfferDecision {
    Accept { dest_dir: Option<PathBuf> },
    Decline,
}

/// NDJSON event emitted by `totaldrop_mobile_session_poll_events_ndjson`.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub(crate) enum MobileSessionEvent {
    CodeReady {
        display_code: String,
        canonical_code: String,
        universal_link: String,
        voiceover_spoken_code: String,
        share_message: String,
        entries: usize,
        total_bytes: u64,
        formatted_total: String,
        skipped: usize,
        is_text: bool,
    },
    Waiting {
        headline: String,
    },
    Connected {
        verification_words: Vec<String>,
        joined_words_ltr: String,
    },
    OfferReady {
        files: usize,
        dirs: usize,
        total_bytes: u64,
        formatted_size: String,
        is_text: bool,
        headline: String,
        summary_line: String,
        top_level_names: Vec<String>,
        remaining_names: usize,
        more_names_line: Option<String>,
        has_hidden_controls: bool,
        verification_words: Vec<String>,
        joined_words_ltr: String,
    },
    Progress {
        done_bytes: u64,
        total_bytes: u64,
        percent_value: u8,
        percent_text: String,
        done_bytes_text: String,
        total_bytes_text: String,
        fraction_text: String,
    },
    Done {
        files_ok: usize,
        files_failed: usize,
        bytes: u64,
        formatted_bytes: String,
        is_text: bool,
        headline: String,
        summary_line: String,
        saved_to: Option<String>,
        placed: Vec<String>,
        placed_paths: Vec<String>,
        received_text: Option<String>,
        sanitized_text: Option<String>,
        text_shortened: bool,
        text_had_hidden_controls: bool,
    },
    Declined {
        is_text: bool,
        headline: String,
    },
    Failed {
        headline: String,
        cause: Option<String>,
        technical_detail: String,
    },
}

impl MobileSessionEvent {
    fn from_core_error(error: &CoreError, is_sender: bool, l10n: &AppleMobileL10n) -> Self {
        let (headline, cause, technical_detail) = localize_mobile_error(error, is_sender, l10n);
        Self::Failed {
            headline,
            cause,
            technical_detail,
        }
    }
    fn task_panicked_failed(headline: String) -> Self {
        Self::Failed {
            headline,
            cause: None,
            technical_detail: "internal transfer task panicked".to_owned(),
        }
    }
}

struct AbortOnDrop(tokio::task::AbortHandle);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

fn spawn_monitored_session<F>(
    rt: &tokio::runtime::Runtime,
    entry: &Arc<SessionEntry>,
    error_other_headline: String,
    fut: F,
) where
    F: std::future::Future<Output = ()> + Send + 'static,
{
    let inner = rt.spawn(fut);
    let inner_abort = inner.abort_handle();
    let abort_guard = AbortOnDrop(inner_abort.clone());
    let watch_entry = Arc::clone(entry);
    let monitor = rt.spawn(async move {
        let _abort_guard = abort_guard;
        if let Err(join_err) = inner.await
            && join_err.is_panic()
        {
            watch_entry.clear_pending_decision();
            watch_entry.push_event(MobileSessionEvent::task_panicked_failed(
                error_other_headline,
            ));
        }
    });
    *lock_unpoisoned(&entry.task) = Some((monitor, inner_abort));
}

struct SessionContext {
    l10n: AppleMobileL10n,
    strings: Strings,
}

struct PendingDecision {
    tx: oneshot::Sender<OfferDecision>,
    is_text: bool,
}

#[derive(Default)]
struct DecisionState {
    stopped: bool,
    declined: bool,
    pending: Option<PendingDecision>,
}

struct SessionEntry {
    stop: MobileStopToken,
    events: Mutex<VecDeque<MobileSessionEvent>>,
    decision_state: Mutex<DecisionState>,
    task: Mutex<Option<(tokio::task::JoinHandle<()>, tokio::task::AbortHandle)>>,
}

impl SessionEntry {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            stop: MobileStopToken::new(),
            events: Mutex::new(VecDeque::new()),
            decision_state: Mutex::new(DecisionState::default()),
            task: Mutex::new(None),
        })
    }

    fn push_event(&self, event: MobileSessionEvent) {
        let mut queue = lock_unpoisoned(&self.events);
        if matches!(event, MobileSessionEvent::Progress { .. })
            && matches!(queue.back(), Some(MobileSessionEvent::Progress { .. }))
        {
            let _ = queue.pop_back();
        } else if queue.len() >= MAX_QUEUED_EVENTS {
            let _ = queue.pop_front();
        }
        queue.push_back(event);
    }

    fn drain_ndjson(&self) -> String {
        let drained: Vec<MobileSessionEvent> = {
            let mut queue = lock_unpoisoned(&self.events);
            queue.drain(..).collect()
        };
        if drained.is_empty() {
            return String::new();
        }
        let mut out = String::new();
        for ev in drained {
            if let Ok(line) = serde_json::to_string(&ev) {
                out.push_str(&line);
                out.push('\n');
            }
        }
        out
    }

    /// Atomically installs a pending offer decision and publishes `OfferReady`
    /// only if the session has not already been stopped.
    fn publish_offer_decision(
        &self,
        tx: oneshot::Sender<OfferDecision>,
        is_text: bool,
        offer_event: MobileSessionEvent,
    ) -> bool {
        let mut state = lock_unpoisoned(&self.decision_state);
        if state.stopped || self.stop.is_cancelled() {
            return false;
        }
        state.pending = Some(PendingDecision { tx, is_text });
        self.push_event(offer_event);
        true
    }

    fn clear_pending_decision(&self) {
        let mut state = lock_unpoisoned(&self.decision_state);
        state.pending = None;
    }

    fn mark_stopped(&self) {
        let mut state = lock_unpoisoned(&self.decision_state);
        state.stopped = true;
        state.pending = None;
        self.stop.cancel();
    }
}

fn register_session(entry: Arc<SessionEntry>) -> u64 {
    let id = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
    let mut map = lock_unpoisoned(&SESSIONS);
    map.insert(id, entry);
    id
}

fn lookup_session(handle: u64) -> Option<Arc<SessionEntry>> {
    if handle == 0 {
        return None;
    }
    lock_unpoisoned(&SESSIONS).get(&handle).cloned()
}

fn join_words_ltr(words: &[String]) -> String {
    let joined = words.join(" \u{00B7} ");
    format!("\u{2066}{joined}\u{2069}")
}

fn make_event_callback(
    entry: Arc<SessionEntry>,
    ctx: Arc<SessionContext>,
) -> totaldrop_core::Events {
    Arc::new(move |ev| match ev {
        Event::Waiting => {
            entry.push_event(MobileSessionEvent::Waiting {
                headline: ctx.l10n.text("sendWaiting"),
            });
        }
        Event::Connected { words } => {
            let joined_words_ltr = join_words_ltr(&words);
            entry.push_event(MobileSessionEvent::Connected {
                verification_words: words,
                joined_words_ltr,
            });
        }
        Event::Progress { done, total } => {
            let parts = compute_progress_parts(done, total, &ctx.strings);
            let clamped = if total > 0 { done.min(total) } else { done };
            entry.push_event(MobileSessionEvent::Progress {
                done_bytes: clamped,
                total_bytes: total,
                percent_value: parts.percent_value,
                percent_text: parts.percent_text,
                done_bytes_text: parts.done_bytes_text,
                total_bytes_text: parts.total_bytes_text,
                fraction_text: parts.fraction_text,
            });
        }
    })
}

pub(crate) fn start_send_files(
    paths: Vec<PathBuf>,
    config: MobileTransferConfig,
    l10n: AppleMobileL10n,
    strings: Strings,
) -> u64 {
    let Some(rt) = runtime() else {
        return 0;
    };
    let entry = SessionEntry::new();
    let ctx = Arc::new(SessionContext { l10n, strings });
    let task_entry = Arc::clone(&entry);
    let task_ctx = Arc::clone(&ctx);

    let error_other_headline = ctx.l10n.text("errorOther");
    spawn_monitored_session(rt, &entry, error_other_headline, async move {
        let prepared = match prepare_mobile_send(&config, paths, &task_entry.stop).await {
            Ok(p) => p,
            Err(err) => {
                task_entry.push_event(MobileSessionEvent::from_core_error(
                    &err,
                    true,
                    &task_ctx.l10n,
                ));
                return;
            }
        };
        run_prepared_send(prepared, false, task_entry, task_ctx).await;
    });

    // Store the task before publishing the handle so a concurrent `destroy` on the
    // freshly returned handle always finds (and aborts) the JoinHandle.
    register_session(entry)
}

pub(crate) fn start_send_text(
    text: String,
    config: MobileTransferConfig,
    l10n: AppleMobileL10n,
    strings: Strings,
) -> u64 {
    let Some(rt) = runtime() else {
        return 0;
    };
    let entry = SessionEntry::new();
    let ctx = Arc::new(SessionContext { l10n, strings });
    let task_entry = Arc::clone(&entry);
    let task_ctx = Arc::clone(&ctx);

    let error_other_headline = ctx.l10n.text("errorOther");
    spawn_monitored_session(rt, &entry, error_other_headline, async move {
        if task_entry.stop.is_cancelled() {
            task_entry.push_event(MobileSessionEvent::from_core_error(
                &CoreError::Stopped,
                true,
                &task_ctx.l10n,
            ));
            return;
        }
        let opts = config.send_options();
        let prepared = tokio::select! {
            biased;
            res = PreparedSend::text(&opts, &text, TEXT_FILE) => res,
            () = task_entry.stop.as_core_stop().stopped() => Err(CoreError::Stopped),
        };
        let prepared = match prepared {
            Ok(p) => p,
            Err(err) => {
                task_entry.push_event(MobileSessionEvent::from_core_error(
                    &err,
                    true,
                    &task_ctx.l10n,
                ));
                return;
            }
        };
        run_prepared_send(prepared, true, task_entry, task_ctx).await;
    });

    // Store the task before publishing the handle so a concurrent `destroy` on the
    // freshly returned handle always finds (and aborts) the JoinHandle.
    register_session(entry)
}

async fn run_prepared_send(
    prepared: PreparedSend,
    is_text: bool,
    entry: Arc<SessionEntry>,
    ctx: Arc<SessionContext>,
) {
    let code = prepared.code().clone();
    let display_code = code.to_english();
    let universal_link = format!("{UNIVERSAL_LINK_PREFIX}{display_code}");
    let voiceover_spoken_code = format_voiceover_code(&display_code);
    let share_message = ctx
        .strings
        .get("sendShareText", &[("code", Arg::Text(&display_code))]);
    let (entries, total_bytes) = prepared.totals();
    let skipped = prepared.skipped();
    entry.push_event(MobileSessionEvent::CodeReady {
        display_code,
        canonical_code: code.canonical(),
        universal_link,
        voiceover_spoken_code,
        share_message,
        entries,
        total_bytes,
        formatted_total: ctx.l10n.format_bytes(total_bytes),
        skipped,
        is_text,
    });

    let cb = make_event_callback(Arc::clone(&entry), Arc::clone(&ctx));
    let stop_clone = entry.stop.as_core_stop().clone();
    match prepared.run_with(cb, stop_clone).await {
        Ok(report) => {
            let formatted_bytes = ctx.l10n.format_bytes(report.bytes);
            let headline = ctx.l10n.text("sendDone");
            let summary_line = if is_text {
                ctx.l10n.text("sendTextDone")
            } else if report.files_failed > 0 {
                let failed = u64::try_from(report.files_failed).unwrap_or(u64::MAX);
                ctx.strings
                    .get("sendSomeFailed", &[("count", Arg::Count(failed))])
            } else {
                let count = u64::try_from(report.files_ok.max(1)).unwrap_or(u64::MAX);
                ctx.strings
                    .get("sendDoneBody", &[("count", Arg::Count(count))])
            };
            entry.push_event(MobileSessionEvent::Done {
                files_ok: report.files_ok,
                files_failed: report.files_failed,
                bytes: report.bytes,
                formatted_bytes,
                is_text,
                headline,
                summary_line,
                saved_to: None,
                placed: Vec::new(),
                placed_paths: Vec::new(),
                received_text: None,
                sanitized_text: None,
                text_shortened: false,
                text_had_hidden_controls: false,
            });
        }
        Err(err) => {
            entry.push_event(MobileSessionEvent::from_core_error(&err, true, &ctx.l10n));
        }
    }
}

pub(crate) fn start_receive(
    code_or_link: String,
    config: MobileTransferConfig,
    l10n: AppleMobileL10n,
    strings: Strings,
) -> u64 {
    let Some(rt) = runtime() else {
        return 0;
    };
    let entry = SessionEntry::new();
    let ctx = Arc::new(SessionContext { l10n, strings });
    let task_entry = Arc::clone(&entry);
    let task_ctx = Arc::clone(&ctx);

    let error_other_headline = ctx.l10n.text("errorOther");
    spawn_monitored_session(rt, &entry, error_other_headline, async move {
        let offer = match connect_mobile_receive(&config, &code_or_link, &task_entry.stop).await {
            Ok(o) => o,
            Err(err) => {
                task_entry.push_event(MobileSessionEvent::from_core_error(
                    &err,
                    false,
                    &task_ctx.l10n,
                ));
                return;
            }
        };

        let summary = offer.summary();
        let is_text = summary.text;
        let formatted_size = task_ctx.l10n.format_bytes(summary.total_size);
        let headline = if is_text {
            task_ctx.l10n.text("receiveOfferText")
        } else {
            task_ctx.l10n.text("receiveOffer")
        };
        let summary_line = if is_text {
            task_ctx.l10n.text("receiveOfferTextNote")
        } else {
            let file_count = u64::try_from(summary.files).unwrap_or(u64::MAX);
            task_ctx.strings.get(
                "receiveOfferSummary",
                &[
                    ("files", Arg::Count(file_count)),
                    ("size", Arg::Text(&formatted_size)),
                ],
            )
        };

        let mut has_hidden_controls = false;
        let mut top_level_names =
            Vec::with_capacity(summary.top_level.len().min(MAX_OFFER_PREVIEW_NAMES));
        for (idx, raw) in summary.top_level.iter().enumerate() {
            let sanitized = task_ctx.l10n.sanitize_name(raw);
            if sanitized != *raw {
                has_hidden_controls = true;
            }
            if idx < MAX_OFFER_PREVIEW_NAMES {
                top_level_names.push(sanitized);
            }
        }
        let remaining_names = summary
            .top_level
            .len()
            .saturating_sub(top_level_names.len());
        let more_names_line = if remaining_names > 0 {
            let more_count = u64::try_from(remaining_names).unwrap_or(u64::MAX);
            Some(
                task_ctx
                    .strings
                    .get("receiveAndMore", &[("count", Arg::Count(more_count))]),
            )
        } else {
            None
        };

        let words = offer.words().to_vec();
        let joined_words_ltr = join_words_ltr(&words);
        let files_count = summary.files;
        let dirs_count = summary.dirs;
        let total_size = summary.total_size;

        let (tx, rx) = oneshot::channel::<OfferDecision>();
        let offer_event = MobileSessionEvent::OfferReady {
            files: files_count,
            dirs: dirs_count,
            total_bytes: total_size,
            formatted_size,
            is_text,
            headline,
            summary_line,
            top_level_names,
            remaining_names,
            more_names_line,
            has_hidden_controls,
            verification_words: words,
            joined_words_ltr,
        };
        if !task_entry.publish_offer_decision(tx, is_text, offer_event) {
            let err = offer.stop().await;
            task_entry.push_event(MobileSessionEvent::from_core_error(
                &err,
                false,
                &task_ctx.l10n,
            ));
            return;
        }

        let decision = tokio::select! {
            biased;
            res = rx => res.ok(),
            () = task_entry.stop.as_core_stop().stopped() => None,
        };
        task_entry.clear_pending_decision();

        match decision {
            None => {
                let err = offer.stop().await;
                task_entry.push_event(MobileSessionEvent::from_core_error(
                    &err,
                    false,
                    &task_ctx.l10n,
                ));
            }
            Some(OfferDecision::Decline) => match offer.decline().await {
                Ok(()) => {
                    let declined_key = if is_text {
                        "receiveTextDeclined"
                    } else {
                        "receiveDeclined"
                    };
                    task_entry.push_event(MobileSessionEvent::Declined {
                        is_text,
                        headline: task_ctx.l10n.text(declined_key),
                    });
                }
                Err(err) => {
                    task_entry.push_event(MobileSessionEvent::from_core_error(
                        &err,
                        false,
                        &task_ctx.l10n,
                    ));
                }
            },
            Some(OfferDecision::Accept { dest_dir }) => {
                if is_text {
                    match offer.accept_text_with(task_entry.stop.as_core_stop()).await {
                        Ok(report) => {
                            let formatted_bytes = task_ctx.l10n.format_bytes(report.bytes);
                            if report.files_failed > 0 && report.text.is_none() {
                                task_entry.push_event(MobileSessionEvent::Failed {
                                    headline: task_ctx.l10n.text("errorTextDamaged"),
                                    cause: None,
                                    technical_detail: "received text failed integrity verification"
                                        .to_owned(),
                                });
                                return;
                            }
                            let raw_text = report.text.clone();
                            let sanitized = raw_text
                                .as_deref()
                                .map(|txt| task_ctx.l10n.sanitize_received_text(txt));
                            let headline = task_ctx.l10n.text("receiveTextDone");
                            let summary_line = formatted_bytes.clone();
                            task_entry.push_event(MobileSessionEvent::Done {
                                files_ok: report.files_ok,
                                files_failed: report.files_failed,
                                bytes: report.bytes,
                                formatted_bytes,
                                is_text: true,
                                headline,
                                summary_line,
                                saved_to: None,
                                placed: Vec::new(),
                                placed_paths: Vec::new(),
                                received_text: raw_text,
                                sanitized_text: sanitized.as_ref().map(|s| s.0.clone()),
                                text_shortened: sanitized.as_ref().is_some_and(|s| s.1),
                                text_had_hidden_controls: sanitized.as_ref().is_some_and(|s| s.2),
                            });
                        }
                        Err(err) => {
                            task_entry.push_event(MobileSessionEvent::from_core_error(
                                &err,
                                false,
                                &task_ctx.l10n,
                            ));
                        }
                    }
                } else {
                    let Some(dest) = dest_dir else {
                        let err = offer.stop().await;
                        task_entry.push_event(MobileSessionEvent::from_core_error(
                            &err,
                            false,
                            &task_ctx.l10n,
                        ));
                        return;
                    };
                    if let Err(err) = check_destination(&dest) {
                        let _ = offer.stop().await;
                        task_entry.push_event(MobileSessionEvent::from_core_error(
                            &err,
                            false,
                            &task_ctx.l10n,
                        ));
                        return;
                    }
                    let cb = make_event_callback(Arc::clone(&task_entry), Arc::clone(&task_ctx));
                    match offer
                        .accept_with(&dest, cb, task_entry.stop.as_core_stop())
                        .await
                    {
                        Ok(report) => {
                            let formatted_bytes = task_ctx.l10n.format_bytes(report.bytes);
                            let placed: Vec<String> = report
                                .placed
                                .iter()
                                .map(|p| task_ctx.l10n.sanitize_name(&p.to_string_lossy()))
                                .collect();
                            let placed_paths: Vec<String> = report
                                .placed
                                .iter()
                                .map(|p| dest.join(p).to_string_lossy().into_owned())
                                .collect();
                            let folder_label = dest
                                .file_name()
                                .map(|n| task_ctx.l10n.sanitize_name(&n.to_string_lossy()))
                                .filter(|n| !n.is_empty())
                                .unwrap_or_else(|| {
                                    task_ctx.l10n.sanitize_name(&dest.to_string_lossy())
                                });
                            let headline = task_ctx.l10n.text("receiveDone");
                            let summary_line = if report.files_failed > 0 {
                                let failed = u64::try_from(report.files_failed).unwrap_or(u64::MAX);
                                task_ctx
                                    .strings
                                    .get("sendSomeFailed", &[("count", Arg::Count(failed))])
                            } else {
                                task_ctx
                                    .strings
                                    .get("receiveSaveTo", &[("folder", Arg::Text(&folder_label))])
                            };
                            task_entry.push_event(MobileSessionEvent::Done {
                                files_ok: report.files_ok,
                                files_failed: report.files_failed,
                                bytes: report.bytes,
                                formatted_bytes,
                                is_text: false,
                                headline,
                                summary_line,
                                saved_to: Some(dest.to_string_lossy().into_owned()),
                                placed,
                                placed_paths,
                                received_text: None,
                                sanitized_text: None,
                                text_shortened: false,
                                text_had_hidden_controls: false,
                            });
                        }
                        Err(err) => {
                            task_entry.push_event(MobileSessionEvent::from_core_error(
                                &err,
                                false,
                                &task_ctx.l10n,
                            ));
                        }
                    }
                }
            }
        }
    });

    // Store the task before publishing the handle so a concurrent `destroy` on the
    // freshly returned handle always finds (and aborts) the JoinHandle.
    register_session(entry)
}

pub(crate) fn accept_offer(handle: u64, dest_dir: Option<PathBuf>) -> i32 {
    let Some(entry) = lookup_session(handle) else {
        return FFI_ERR_INVALID_HANDLE;
    };
    let is_text = {
        let state = lock_unpoisoned(&entry.decision_state);
        if state.stopped || entry.stop.is_cancelled() {
            return FFI_ERR_INVALID_STATE;
        }
        match state.pending.as_ref() {
            Some(pending) => pending.is_text,
            None => return FFI_ERR_INVALID_STATE,
        }
    };
    // Validate file destination outside the lock and BEFORE consuming the
    // pending offer decision so the caller can retry with a valid directory.
    if !is_text {
        let Some(ref dir) = dest_dir else {
            return FFI_ERR_INVALID_ARG;
        };
        if dir.as_os_str().is_empty() || check_destination(dir).is_err() {
            return FFI_ERR_INVALID_ARG;
        }
    }
    let tx = {
        let mut state = lock_unpoisoned(&entry.decision_state);
        if state.stopped || entry.stop.is_cancelled() {
            return FFI_ERR_INVALID_STATE;
        }
        match state.pending.take() {
            Some(pending) => pending.tx,
            None => return FFI_ERR_INVALID_STATE,
        }
    };
    match tx.send(OfferDecision::Accept { dest_dir }) {
        Ok(()) => FFI_OK,
        Err(_) => FFI_ERR_INVALID_STATE,
    }
}

pub(crate) fn decline_offer(handle: u64) -> i32 {
    let Some(entry) = lookup_session(handle) else {
        return FFI_ERR_INVALID_HANDLE;
    };
    let tx = {
        let mut state = lock_unpoisoned(&entry.decision_state);
        if state.stopped || entry.stop.is_cancelled() {
            return FFI_ERR_INVALID_STATE;
        }
        let Some(pending) = state.pending.take() else {
            return FFI_ERR_INVALID_STATE;
        };
        state.declined = true;
        pending.tx
    };
    match tx.send(OfferDecision::Decline) {
        Ok(()) => FFI_OK,
        Err(_) => FFI_ERR_INVALID_STATE,
    }
}

pub(crate) fn stop_session(handle: u64) -> i32 {
    let Some(entry) = lookup_session(handle) else {
        return FFI_ERR_INVALID_HANDLE;
    };
    entry.mark_stopped();
    FFI_OK
}

pub(crate) fn poll_events_ndjson(handle: u64) -> Option<String> {
    let entry = lookup_session(handle)?;
    Some(entry.drain_ndjson())
}

pub(crate) fn destroy_session(handle: u64) -> i32 {
    if handle == 0 {
        return FFI_ERR_INVALID_HANDLE;
    }
    let removed = lock_unpoisoned(&SESSIONS).remove(&handle);
    let Some(entry) = removed else {
        return FFI_ERR_INVALID_HANDLE;
    };
    let already_declined = {
        let mut state = lock_unpoisoned(&entry.decision_state);
        state.stopped = true;
        state.pending = None;
        state.declined
    };
    if !already_declined {
        entry.stop.cancel();
    }
    let task = lock_unpoisoned(&entry.task).take();
    if let Some((mut monitor, inner_abort)) = task {
        if let Some(rt) = runtime() {
            let grace_entry = Arc::clone(&entry);
            rt.spawn(async move {
                if tokio::time::timeout(DESTROY_GRACE_PERIOD, &mut monitor)
                    .await
                    .is_err()
                {
                    grace_entry.stop.cancel();
                    inner_abort.abort();
                    monitor.abort();
                }
            });
        } else {
            entry.stop.cancel();
            inner_abort.abort();
            monitor.abort();
        }
    }
    FFI_OK
}

#[cfg(test)]
#[allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::*;

    #[test]
    fn monitored_session_panic_emits_failed_event_and_clears_pending_offer() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let entry = SessionEntry::new();
        let (tx, _rx) = oneshot::channel();
        lock_unpoisoned(&entry.decision_state).pending =
            Some(PendingDecision { tx, is_text: false });

        spawn_monitored_session(&rt, &entry, "Something went wrong".to_owned(), async {
            panic!("simulated worker panic");
        });

        let (monitor, _) = lock_unpoisoned(&entry.task).take().unwrap();
        rt.block_on(monitor).unwrap();

        assert!(lock_unpoisoned(&entry.decision_state).pending.is_none());
        let ndjson = entry.drain_ndjson();
        assert!(ndjson.contains("\"event\":\"failed\""), "got: {ndjson}");
        assert!(ndjson.contains("Something went wrong"), "got: {ndjson}");
    }
}
