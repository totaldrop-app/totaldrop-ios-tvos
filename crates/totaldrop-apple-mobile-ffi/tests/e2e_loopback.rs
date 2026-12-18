// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

//! Opaque-box E2E loopback, fault-injection, 35-language parity, and security
//! boundary integration suite exercising the exported C ABI symbols of
//! `totaldrop-apple-mobile-ffi` strictly over `127.0.0.1` loopback (zero live
//! production endpoint probes).

#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects
)]

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::net::SocketAddr;
use std::ptr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio::sync::{Mutex, mpsc};
use tokio_tungstenite::accept_async;
use tokio_tungstenite::tungstenite::Message;
use totaldrop_apple_mobile_ffi::{
    FFI_ERR_INVALID_HANDLE, FFI_OK, totaldrop_mobile_build_checkpoint_json,
    totaldrop_mobile_extract_clipboard_code_json, totaldrop_mobile_format_message_json,
    totaldrop_mobile_handle_url_json, totaldrop_mobile_parse_checkpoint_json,
    totaldrop_mobile_parse_share_manifest_json, totaldrop_mobile_session_accept_offer,
    totaldrop_mobile_session_decline_offer, totaldrop_mobile_session_destroy,
    totaldrop_mobile_session_poll_events_ndjson, totaldrop_mobile_session_start_receive,
    totaldrop_mobile_session_start_send_files, totaldrop_mobile_session_stop,
    totaldrop_mobile_string_free, totaldrop_mobile_ui_bundle_json,
};
use totaldrop_proto::wire::{ClientMessage, ServerMessage};

struct MockMailbox {
    id: [u8; 16],
    messages: Vec<(usize, String, Vec<u8>)>,
    peers: Vec<(usize, mpsc::UnboundedSender<Message>)>,
}

struct MockRendezvousState {
    next_nameplate: u32,
    mailboxes: HashMap<u32, MockMailbox>,
}

fn cstr(s: &str) -> CString {
    CString::new(s).expect("test C string must not contain interior NUL")
}

fn take_string(ptr: *mut c_char) -> String {
    assert!(!ptr.is_null(), "FFI returned unexpected NULL string");
    // SAFETY: `ptr` is a non-null NUL-terminated UTF-8 string allocated by
    // `totaldrop-apple-mobile-ffi` and released immediately afterwards.
    let owned = unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned();
    // SAFETY: `ptr` came from `totaldrop_mobile_*` and is freed exactly once.
    unsafe { totaldrop_mobile_string_free(ptr) };
    owned
}

fn take_json(ptr: *mut c_char) -> Value {
    let raw = take_string(ptr);
    serde_json::from_str(&raw).unwrap_or_else(|e| panic!("invalid FFI JSON ({e}): {raw}"))
}

async fn spawn_loopback_rendezvous() -> (SocketAddr, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let state = Arc::new(Mutex::new(MockRendezvousState {
        next_nameplate: 7,
        mailboxes: HashMap::new(),
    }));
    let handle = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let state = Arc::clone(&state);
            tokio::spawn(async move {
                let Ok(ws) = accept_async(stream).await else {
                    return;
                };
                let (mut sink, mut stream) = ws.split();
                let (tx, mut rx) = mpsc::unbounded_channel::<Message>();
                let writer = tokio::spawn(async move {
                    while let Some(msg) = rx.recv().await {
                        let is_close = matches!(msg, Message::Close(_));
                        if sink.send(msg).await.is_err() || is_close {
                            break;
                        }
                    }
                });

                let mut my_peer_id: usize = 0;
                let mut my_nameplate: Option<u32> = None;

                while let Some(Ok(Message::Binary(raw))) = stream.next().await {
                    let Ok(client_msg) = ClientMessage::decode(&raw) else {
                        continue;
                    };
                    match client_msg {
                        ClientMessage::Allocate => {
                            let mut guard = state.lock().await;
                            let np = guard.next_nameplate;
                            guard.next_nameplate = guard.next_nameplate.saturating_add(1);
                            let mut mailbox_id = [0u8; 16];
                            mailbox_id[0..4].copy_from_slice(&np.to_be_bytes());
                            let mut token = [0xA5u8; 16];
                            token[0..4].copy_from_slice(&np.to_be_bytes());
                            guard.mailboxes.insert(
                                np,
                                MockMailbox {
                                    id: mailbox_id,
                                    messages: Vec::new(),
                                    peers: Vec::new(),
                                },
                            );
                            let reply = ServerMessage::Allocated {
                                nameplate: np,
                                token,
                            };
                            let _ = tx.send(Message::Binary(reply.encode().into()));
                        }
                        ClientMessage::Claim { nameplate, .. } => {
                            let mut guard = state.lock().await;
                            if let Some(mb) = guard.mailboxes.get_mut(&nameplate) {
                                let reply = ServerMessage::Claimed { mailbox: mb.id };
                                let _ = tx.send(Message::Binary(reply.encode().into()));
                                my_peer_id = mb.peers.len();
                                for (from, phase, body) in &mb.messages {
                                    if *from != my_peer_id {
                                        let fwd = ServerMessage::Message {
                                            phase: phase.clone(),
                                            body: body.clone(),
                                        };
                                        let _ = tx.send(Message::Binary(fwd.encode().into()));
                                    }
                                }
                                mb.peers.push((my_peer_id, tx.clone()));
                                my_nameplate = Some(nameplate);
                            } else {
                                let reply = ServerMessage::Error {
                                    reason: "unknown nameplate".to_owned(),
                                };
                                let _ = tx.send(Message::Binary(reply.encode().into()));
                            }
                        }
                        ClientMessage::Add { phase, body } => {
                            if let Some(np) = my_nameplate {
                                let mut guard = state.lock().await;
                                if let Some(mb) = guard.mailboxes.get_mut(&np) {
                                    mb.messages.push((my_peer_id, phase.clone(), body.clone()));
                                    let fwd = ServerMessage::Message { phase, body }.encode();
                                    for (peer_id, peer_tx) in &mb.peers {
                                        if *peer_id != my_peer_id {
                                            let _ =
                                                peer_tx.send(Message::Binary(fwd.clone().into()));
                                        }
                                    }
                                }
                            }
                        }
                        ClientMessage::Close { .. } => {
                            let _ = tx.send(Message::Close(None));
                            break;
                        }
                    }
                }
                drop(tx);
                let _ = writer.await;
            });
        }
    });
    (addr, handle)
}

fn poll_events_until<F>(handle: u64, timeout: Duration, mut pred: F) -> Vec<Value>
where
    F: FnMut(&Value) -> bool,
{
    let deadline = Instant::now() + timeout;
    let mut all = Vec::new();
    while Instant::now() < deadline {
        let chunk = take_string(totaldrop_mobile_session_poll_events_ndjson(handle));
        for line in chunk.lines().filter(|l| !l.trim().is_empty()) {
            let ev: Value = serde_json::from_str(line).unwrap();
            let done = pred(&ev);
            all.push(ev);
            if done {
                return all;
            }
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    panic!("timed out polling handle {handle}; events seen: {all:#?}");
}

struct LoopbackTestGuard {
    rv_task: tokio::task::JoinHandle<()>,
    temp_root: std::path::PathBuf,
}

impl LoopbackTestGuard {
    fn new(rv_task: tokio::task::JoinHandle<()>, temp_root: std::path::PathBuf) -> Self {
        let _ = std::fs::remove_dir_all(&temp_root);
        Self { rv_task, temp_root }
    }
}

impl Drop for LoopbackTestGuard {
    fn drop(&mut self) {
        self.rv_task.abort();
        let _ = std::fs::remove_dir_all(&self.temp_root);
    }
}

#[test]
fn opaque_box_stronger_code_bidi_filename_and_universal_link_roundtrip() {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    let (rv_addr, rv_task) = rt.block_on(spawn_loopback_rendezvous());

    let cfg = json!({
        "server": format!("ws://{rv_addr}"),
        "relay": "",
        "stun": "",
        "privacy_mode": false,
        "stronger_code": true
    })
    .to_string();

    let temp_root =
        std::env::temp_dir().join(format!("totaldrop-ios-m5-bidi-{}", std::process::id()));
    let _guard = LoopbackTestGuard::new(rv_task, temp_root.clone());
    let src_dir = temp_root.join("src");
    let dst_dir = temp_root.join("dst");
    std::fs::create_dir_all(&src_dir).unwrap();
    std::fs::create_dir_all(&dst_dir).unwrap();

    let src_file = src_dir.join("ios-m5-stronger.bin");
    let payload: Vec<u8> = (0..65_536u32).map(|i| ((i * 31) % 251) as u8).collect();
    std::fs::write(&src_file, &payload).unwrap();

    let paths_json = serde_json::to_string(&vec![src_file.to_string_lossy()]).unwrap();
    // SAFETY: All CString pointers remain valid for the duration of the FFI call.
    let send_handle = unsafe {
        totaldrop_mobile_session_start_send_files(
            cstr(&paths_json).as_ptr(),
            cstr(&cfg).as_ptr(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    };
    assert_ne!(send_handle, 0);

    let send_ready = poll_events_until(send_handle, Duration::from_secs(10), |ev| {
        ev["event"] == "code_ready"
    });
    let ready_ev = send_ready
        .iter()
        .find(|ev| ev["event"] == "code_ready")
        .unwrap();
    let display_code = ready_ev["display_code"].as_str().unwrap().to_owned();
    let universal_link = ready_ev["universal_link"].as_str().unwrap().to_owned();

    // Stronger code must produce nameplate + 3 words (4 hyphenated parts).
    assert_eq!(display_code.split('-').count(), 4);

    // Route Universal Link through the C ABI link handler & clipboard extractor.
    // SAFETY: Valid C strings for the call duration.
    let routed = take_json(unsafe {
        totaldrop_mobile_handle_url_json(
            cstr(&universal_link).as_ptr(),
            cstr("idle").as_ptr(),
            cstr(r#"["tr-TR"]"#).as_ptr(),
            cstr("tr_TR").as_ptr(),
        )
    });
    assert_eq!(routed["ok"], true);
    assert_eq!(routed["outcome"], "connect_receive");
    assert_eq!(routed["display_code"], display_code);

    // SAFETY: Valid C string for the call duration.
    let clipped = take_json(unsafe {
        totaldrop_mobile_extract_clipboard_code_json(
            cstr(&format!("Share link: ({universal_link})")).as_ptr(),
        )
    });
    assert_eq!(clipped["ok"], true);
    assert_eq!(clipped["display_code"], display_code);

    // Receiver connects using the extracted Universal Link.
    // SAFETY: Valid C strings for the call duration.
    let recv_handle = unsafe {
        totaldrop_mobile_session_start_receive(
            cstr(&universal_link).as_ptr(),
            cstr(&cfg).as_ptr(),
            cstr(r#"["tr-TR"]"#).as_ptr(),
            cstr("tr_TR").as_ptr(),
        )
    };
    assert_ne!(recv_handle, 0);

    let recv_offer_events = poll_events_until(recv_handle, Duration::from_secs(15), |ev| {
        ev["event"] == "offer_ready" || ev["event"] == "failed"
    });
    let offer = recv_offer_events
        .iter()
        .find(|ev| ev["event"] == "offer_ready")
        .unwrap_or_else(|| panic!("expected offer_ready, got {recv_offer_events:#?}"));

    assert_eq!(offer["files"], 1);
    assert_eq!(offer["total_bytes"], 65_536);
    assert_eq!(offer["has_hidden_controls"], false);
    let recv_words = offer["verification_words"].as_array().unwrap().clone();
    assert_eq!(recv_words.len(), 4);

    // Sender must compute the exact same 4 verification words on `connected`.
    let send_ver_events = poll_events_until(send_handle, Duration::from_secs(15), |ev| {
        ev["event"] == "connected" || ev["event"] == "failed"
    });
    let send_words = send_ver_events
        .iter()
        .find(|ev| ev["event"] == "connected")
        .unwrap()["verification_words"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(send_words, recv_words);

    // Accept offer and verify intact bytes arrive.
    assert_eq!(
        // SAFETY: Valid C string destination directory for the duration of the FFI call.
        unsafe {
            totaldrop_mobile_session_accept_offer(
                recv_handle,
                cstr(&dst_dir.to_string_lossy()).as_ptr(),
            )
        },
        FFI_OK
    );

    let recv_done = poll_events_until(recv_handle, Duration::from_secs(15), |ev| {
        ev["event"] == "done" || ev["event"] == "failed"
    });
    assert_eq!(recv_done.last().unwrap()["event"], "done");

    let send_done = poll_events_until(send_handle, Duration::from_secs(15), |ev| {
        ev["event"] == "done" || ev["event"] == "failed"
    });
    assert_eq!(send_done.last().unwrap()["event"], "done");

    let placed_paths = recv_done.last().unwrap()["placed_paths"]
        .as_array()
        .unwrap();
    assert_eq!(placed_paths.len(), 1);
    let saved_file = placed_paths[0].as_str().unwrap();
    assert_eq!(std::fs::read(saved_file).unwrap(), payload);

    assert_eq!(totaldrop_mobile_session_destroy(send_handle), FFI_OK);
    assert_eq!(totaldrop_mobile_session_destroy(recv_handle), FFI_OK);
    assert_eq!(
        totaldrop_mobile_session_destroy(send_handle),
        FFI_ERR_INVALID_HANDLE
    );

    // Hostile filename containing Unicode Right-to-Left Override (U+202E) MUST be
    // refused at the protocol safety boundary before any transfer begins.
    let bidi_file = src_dir.join("invoice\u{202E}gpj.pdf");
    std::fs::write(&bidi_file, b"spoofed").unwrap();
    let bidi_paths = serde_json::to_string(&vec![bidi_file.to_string_lossy()]).unwrap();
    // SAFETY: Valid C strings for the call duration.
    let bidi_send = unsafe {
        totaldrop_mobile_session_start_send_files(
            cstr(&bidi_paths).as_ptr(),
            cstr(&cfg).as_ptr(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    };
    let bidi_events = poll_events_until(bidi_send, Duration::from_secs(10), |ev| {
        ev["event"] == "failed"
    });
    assert!(
        bidi_events
            .last()
            .unwrap()
            .get("technical_detail")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .contains("BidiControl"),
        "expected BidiControl refusal, got {bidi_events:#?}"
    );
    assert_eq!(totaldrop_mobile_session_destroy(bidi_send), FFI_OK);
}

#[test]
fn opaque_box_receiver_decline_and_sender_stop_fault_injection() {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    let (rv_addr, rv_task) = rt.block_on(spawn_loopback_rendezvous());

    let cfg = json!({
        "server": format!("ws://{rv_addr}"),
        "relay": "",
        "stun": "",
        "privacy_mode": false,
        "stronger_code": false
    })
    .to_string();

    let temp_root =
        std::env::temp_dir().join(format!("totaldrop-ios-m5-fault-{}", std::process::id()));
    let _guard = LoopbackTestGuard::new(rv_task, temp_root.clone());
    std::fs::create_dir_all(&temp_root).unwrap();
    let sample = temp_root.join("decline-me.txt");
    std::fs::write(&sample, b"decline test bytes").unwrap();

    // 1. Receiver declines incoming offer -> receiver emits `declined` and sender receives localized decline error.
    let paths_json = serde_json::to_string(&vec![sample.to_string_lossy()]).unwrap();
    // SAFETY: Valid C strings for FFI call duration.
    let send_h = unsafe {
        totaldrop_mobile_session_start_send_files(
            cstr(&paths_json).as_ptr(),
            cstr(&cfg).as_ptr(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    };
    let send_ready = poll_events_until(send_h, Duration::from_secs(10), |ev| {
        ev["event"] == "code_ready"
    });
    let code = send_ready
        .iter()
        .find(|ev| ev["event"] == "code_ready")
        .unwrap()["display_code"]
        .as_str()
        .unwrap()
        .to_owned();

    // SAFETY: Valid C strings for FFI call duration.
    let recv_h = unsafe {
        totaldrop_mobile_session_start_receive(
            cstr(&code).as_ptr(),
            cstr(&cfg).as_ptr(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    };
    let offer_ev = poll_events_until(recv_h, Duration::from_secs(15), |ev| {
        ev["event"] == "offer_ready" || ev["event"] == "failed"
    });
    assert_eq!(offer_ev.last().unwrap()["event"], "offer_ready");

    assert_eq!(totaldrop_mobile_session_decline_offer(recv_h), FFI_OK);
    let recv_end = poll_events_until(recv_h, Duration::from_secs(10), |ev| {
        ev["event"] == "declined" || ev["event"] == "failed"
    });
    assert_eq!(recv_end.last().unwrap()["event"], "declined");
    assert!(
        !recv_end
            .last()
            .unwrap()
            .get("headline")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .is_empty()
    );

    let send_end = poll_events_until(send_h, Duration::from_secs(10), |ev| {
        ev["event"] == "failed"
    });
    // SAFETY: Valid C strings for FFI call duration.
    let expected_declined = take_json(unsafe {
        totaldrop_mobile_format_message_json(
            cstr("errorDeclined").as_ptr(),
            ptr::null(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    });
    assert_eq!(
        send_end.last().unwrap()["headline"],
        expected_declined["text"],
        "sender failure after receiver decline must report localized errorDeclined: {send_end:#?}"
    );

    assert_eq!(totaldrop_mobile_session_destroy(send_h), FFI_OK);
    assert_eq!(totaldrop_mobile_session_destroy(recv_h), FFI_OK);

    // 2. Active sender cancelled mid-wait via `totaldrop_mobile_session_stop`.
    // SAFETY: Valid C strings for FFI call duration.
    let cancel_h = unsafe {
        totaldrop_mobile_session_start_send_files(
            cstr(&paths_json).as_ptr(),
            cstr(&cfg).as_ptr(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    };
    let _ = poll_events_until(cancel_h, Duration::from_secs(10), |ev| {
        ev["event"] == "code_ready"
    });
    assert_eq!(totaldrop_mobile_session_stop(cancel_h), FFI_OK);
    let cancel_end = poll_events_until(cancel_h, Duration::from_secs(10), |ev| {
        ev["event"] == "failed"
    });
    let cancel_last = cancel_end.last().unwrap();
    assert_eq!(cancel_last["event"], "failed");
    // SAFETY: Valid C strings for FFI call duration.
    let expected_stopped = take_json(unsafe {
        totaldrop_mobile_format_message_json(
            cstr("errorStopped").as_ptr(),
            ptr::null(),
            cstr(r#"["en-US"]"#).as_ptr(),
            cstr("en_US").as_ptr(),
        )
    });
    assert_eq!(
        cancel_last["headline"], expected_stopped["text"],
        "sender stop must emit localized errorStopped headline, got {cancel_last:#?}"
    );
    assert!(
        cancel_last
            .get("technical_detail")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_ascii_lowercase()
            .contains("stop"),
        "sender stop must report stopped technical_detail, got {cancel_last:#?}"
    );
    assert_eq!(totaldrop_mobile_session_destroy(cancel_h), FFI_OK);
}

#[test]
fn opaque_box_35_language_rtl_and_critical_security_gates() {
    const ALL_35_LOCALES: [&str; 35] = [
        "ar", "bn", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fr", "he", "hi", "hu", "id",
        "it", "ja", "ko", "ms", "nb", "nl", "pl", "pt-BR", "pt-PT", "ro", "ru", "sv", "sw", "th",
        "tr", "uk", "ur", "vi", "zh-Hans", "zh-Hant",
    ];
    const RTL: [&str; 4] = ["ar", "fa", "he", "ur"];

    for locale in ALL_35_LOCALES {
        let langs_json = serde_json::to_string(&[locale]).unwrap();
        // SAFETY: Valid C strings for FFI call duration.
        let bundle = take_json(unsafe {
            totaldrop_mobile_ui_bundle_json(cstr(&langs_json).as_ptr(), cstr(locale).as_ptr())
        });
        let expected_tag = match locale {
            "zh-Hans" => "zh",
            other => other,
        };
        assert_eq!(bundle["locale"], expected_tag);
        assert_eq!(
            bundle["isRtl"],
            RTL.contains(&locale),
            "RTL mismatch for locale {locale}"
        );
        let strings = bundle["strings"].as_object().unwrap();
        for required_key in [
            "homeSendTitle",
            "homeReceiveTitle",
            "settings",
            "verificationTitle",
            "receiveAccept",
            "receiveDecline",
        ] {
            let val = strings
                .get(required_key)
                .and_then(Value::as_str)
                .unwrap_or_default();
            assert!(
                !val.is_empty(),
                "empty string for key {required_key} in locale {locale}"
            );
        }

        // Critical security string gate: reviewed languages (`en`, `tr`) serve native
        // text; unreviewed draft languages enforce English fallback.
        // SAFETY: Valid C strings for FFI call duration.
        let crit = take_json(unsafe {
            totaldrop_mobile_format_message_json(
                cstr("receiveAccept").as_ptr(),
                ptr::null(),
                cstr(&langs_json).as_ptr(),
                cstr(locale).as_ptr(),
            )
        });
        assert_eq!(crit["ok"], true);
        if locale == "en" || locale == "tr" {
            assert_eq!(crit["needs_english_fallback"], false);
        } else {
            assert_eq!(crit["needs_english_fallback"], true);
            assert_eq!(crit["text"], "Accept");
        }
    }
}

#[test]
fn opaque_box_share_manifest_confinement_and_checkpoint_roundtrip() {
    let root = "/var/mobile/Containers/Shared/AppGroup/test-m5";
    let traversal_manifest = json!({
        "appGroup": "group.app.totaldrop.ios",
        "rejectedBusy": false,
        "totalBytes": 16,
        "skippedCount": 0,
        "entries": [{
            "stagedPath": format!("{root}/SharedInbox/../../etc/passwd"),
            "safeName": "passwd",
            "collisionKey": "passwd",
            "byteSize": 16,
            "chunks": 1
        }],
        "skipped": []
    })
    .to_string();

    // SAFETY: Valid C strings for FFI call duration.
    let bad = take_json(unsafe {
        totaldrop_mobile_parse_share_manifest_json(
            cstr(&traversal_manifest).as_ptr(),
            cstr(root).as_ptr(),
        )
    });
    assert_eq!(bad["ok"], false);

    let wrong_group_manifest = json!({
        "appGroup": "group.evil.spoof",
        "rejectedBusy": false,
        "totalBytes": 0,
        "skippedCount": 0,
        "entries": [],
        "skipped": []
    })
    .to_string();
    // SAFETY: Valid C strings for FFI call duration.
    let wrong_group = take_json(unsafe {
        totaldrop_mobile_parse_share_manifest_json(
            cstr(&wrong_group_manifest).as_ptr(),
            cstr(root).as_ptr(),
        )
    });
    assert_eq!(wrong_group["ok"], false);

    // Checkpoint round-trip with system expiration enabled.
    // SAFETY: Valid C strings for FFI call duration.
    let built = take_json(unsafe {
        totaldrop_mobile_build_checkpoint_json(
            cstr("receiving").as_ptr(),
            3 * 1024 * 1024,
            10 * 1024 * 1024,
            true,
            cstr(r#"["ar-SA"]"#).as_ptr(),
            cstr("ar_SA").as_ptr(),
        )
    });
    assert_eq!(built["taskIdentifier"], "app.totaldrop.ios.transfer");
    assert_eq!(built["direction"], "receiving");
    assert_eq!(built["percent"], 30);
    assert_eq!(built["expiredBySystem"], true);

    let built_str = serde_json::to_string(&built).unwrap();
    // SAFETY: Valid C string for FFI call duration.
    let parsed =
        take_json(unsafe { totaldrop_mobile_parse_checkpoint_json(cstr(&built_str).as_ptr()) });
    assert_eq!(parsed["ok"], true);
    assert_eq!(parsed["task_identifier"], "app.totaldrop.ios.transfer");
    assert_eq!(parsed["expired_by_system"], true);
    assert_eq!(parsed["percent"], 30);
}
