# TotalDrop — Native iOS, iPadOS & Apple tvOS Module (`08-ios-and-tvos`)

Native **Swift 6 strict-concurrency** SwiftUI applications for **Universal iOS / iPadOS** (`UIDeviceFamily = [1, 2]`) and **Apple tvOS** over the shared Rust protocol engine (`totaldrop-core`, `totaldrop-proto`, `totaldrop-crypto`, and `totaldrop-l10n`), linked through an audited C11 FFI static library & `TotalDropAppleMobileFFI.xcframework` for account-free CI compilation and live **iPhone + iPad Simulator** testing on pinned `macos-15` GitHub runners (**ADR 0009**, **ADR 0019**, **ADR 0020**).

## Architecture

| Component | Path | Responsibility |
| --- | --- | --- |
| Protocol, Crypto & Core | `crates/totaldrop-{proto,crypto,core,l10n}` | `#![forbid(unsafe_code)]` CPace PAKE, QUIC + Noise `XXpsk3` + ML-KEM-768 hybrid handshake, STREAM AEAD chunk framing, BLAKE3 verification, and 35-language ICU localization |
| Safe Apple Mobile Bridge | `crates/totaldrop-apple-mobile-bridge` | `#![forbid(unsafe_code)]` Rust bridge implementing Universal Links `/r#<code>` routing, iOS/iPadOS Share Extension security-scoped App Group manifests (`group.app.totaldrop.ios`), `BGContinuedProcessingTask` checkpoint metadata, tvOS 10-foot Siri Remote focus state, and Dynamic Type `accessibility5` strings |
| Audited C11 FFI Staticlib | `crates/totaldrop-apple-mobile-ffi` | Thin panic-guarded `extern "C"` boundary (`libtotaldrop_apple_mobile_ffi.a`, `totaldrop_apple_mobile_ffi.h`) running a 2-thread background Tokio runtime and monotonic `u64` NDJSON session streams (`unsafe_op_in_unsafe_fn = "deny"`, `undocumented_unsafe_blocks = "deny"`) |
| Universal iOS & iPadOS SwiftUI | `ui-swiftui-ios/` | Swift 6 `TotalDropIOS` (`CTotalDropAppleMobileFFI`, live `RustMobileBridge`, `.sidebarAdaptable` TabView, `IOSAdaptiveLayout` two-pane iPadOS Split View / Stage Manager / Slide Over workspace, `ActiveTransferCoordinator` multi-window guard, cross-app Drag & Drop, Magic Keyboard shortcuts, Trackpad `.hoverEffect`, inline Text Send, canonical `KoseMarkView` transfer motion, 35-language `totaldrop-l10n` + RTL isolation, `BGTaskScheduler` background lifecycle, opaque RGB `AppIcon-1024.png`), `ShareExtension`, and live iPhone + iPad Simulator `TotalDropIOSTests` |
| Apple tvOS SwiftUI | `ui-swiftui-tvos/` | Swift 6 `TotalDropTV` (`CTotalDropAppleMobileFFI`, live `RustMobileBridge`, `TvReceiveView`, `TvSendView`, SwiftUI Focus Engine `@FocusState`, Siri Remote `.buttonStyle(.card)` directional cards, 10-foot QR pairing, `NSCachesDirectory` staging, and opaque RGB `AppIcon-tvOS-1280x768.png`) |
| Physical iOS & iPadOS Target | `target-ios-arm64/` | `aarch64-apple-ios` build script, Universal `Info.plist` (`0.3.0-beta.6`, numeric `CFBundleVersion = 6`, `UIDeviceFamily = [1, 2]`, `UILaunchScreen`, `UIRequiresFullScreen = false`, 4-orientation iPad multitasking, `UIApplicationSupportsMultipleScenes = true`), and Associated Domains / App Group `entitlements.plist` |
| ARM64 iOS & iPadOS Simulator | `target-ios-sim-arm64/` | `aarch64-apple-ios-sim` build unit for pinned GitHub `macos-15` Apple Silicon runners |
| x86_64 iOS & iPadOS Simulator | `target-ios-sim-x86_64/` | `x86_64-apple-ios` simulator slice for Intel Macs and universal simulator XCFrameworks |
| Apple tvOS & XCFramework | `target-tvos-arm64/` | `Info.plist` (`0.3.0-beta.6`, numeric `CFBundleVersion = 6`), `aarch64-apple-tvos` + `aarch64-apple-tvos-sim` build unit, and `build-xcframework.sh` (`TotalDropAppleMobileFFI.xcframework` + `SHA256SUMS`) |

## iPadOS Multitasking, Accessibility & Background Lifecycle

- **Native iPadOS Adaptive Workspace:** Declares `UIDeviceFamily = [1, 2]`, `UILaunchScreen`, `UIRequiresFullScreen = false`, all four `UISupportedInterfaceOrientations~ipad` orientations, and `UIApplicationSupportsMultipleScenes = true`. Uses iPadOS 18 `.tabViewStyle(.sidebarAdaptable)`, switches to a readable two-pane layout on wide Stage Manager / 2/3 Split View / full-screen windows (`>= 760 pt` regular width), and collapses cleanly to single-column in Slide Over, 1/3 Split View, or accessibility Dynamic Type scales without interrupting active transfers.
- **Cross-App Drag & Drop, Keyboard & Pointer:** Accepts dropped files, folders, and plain text via `Transferable` (`DroppedTransferItem`) with sandboxed staging and Rust Bidi filename/text sanitization; exposes Magic Keyboard shortcuts (`Cmd+1/2/3`, `Cmd+O`, `Shift+Cmd+T`, `Shift+Cmd+V`, `Cmd+Return`, `Cmd+.`) and `.hoverEffect(.automatic)` for Trackpad/mouse.
- **35-Language Parity, RTL Isolation & Kose Mark:** Pulls UI strings from `totaldrop-l10n` across all 35 languages, isolates English transfer codes and 4-word verification phrases strictly LTR in RTL locales (`ar`, `fa`, `he`, `ur`), and renders the unmirrored Kose vector mark (`M55 15H97V57A42 42 0 1 1 55 15Z`) with `reduceMotion`-aware 3.2 s quarter-turn transfer motion.
- **VoiceOver & Dynamic Type (`accessibility5`):** `AdaptiveAccessibilityStack` switches horizontal controls to full-width vertical stacks at `>= .accessibility1`, enforces `44pt`–`68pt` minimum tap targets, disables line truncation (`fixedSize(horizontal: false, vertical: true)`), and formats transfer codes (`7, harbor, rocket`) and 4-word verification phrases for clear VoiceOver speech via Rust.
- **Background Transfers:** Registers `app.totaldrop.ios.transfer` under `BGTaskSchedulerPermittedIdentifiers` and wires system expiration callbacks directly to `totaldrop_mobile_session_stop` (`totaldrop_core::Stop`).
- **tvOS 10-Foot Experience:** Uses native tvOS card focus, `onExitCommand` Menu button handling, `isIdleTimerDisabled` while pairing or transferring, and stages received files under `NSCachesDirectory/TotalDrop`.
- **App Store Kose Brand Assets:** `tools/render-apple-mobile-assets.py` deterministically generates strictly opaque RGB (PNG color type `2`, zero alpha channel) `AppIcon-1024.png` (1024×1024) and `AppIcon-tvOS-1280x768.png` (1280×768).

## Verification

Run the full Rust workspace lint, loopback C ABI E2E tests, and static asset/parity checks:

```bash
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
python3 tools/check-versions.py
python3 tools/render-apple-mobile-assets.py --check
python3 tools/verify-xcframework.py --self-test
python3 tools/verify-subplatforms.py
./tools/check-spdx.sh
```

Assemble and natively verify `TotalDropAppleMobileFFI.xcframework` on macOS 15+:

```bash
./target-tvos-arm64/build-xcframework.sh --ios-only
python3 tools/verify-xcframework.py --xcframework dist/TotalDropAppleMobileFFI.xcframework --check-native
```

## License

- Application, SwiftUI packages, mobile bridge, and C ABI FFI crate (`crates/totaldrop-apple-mobile-{bridge,ffi}`, `ui-swiftui-*`, `target-*`): `GPL-3.0-or-later`
- Core protocol and localization libraries (`crates/totaldrop-{core,crypto,proto,l10n}`): `MIT OR Apache-2.0`
