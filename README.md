# TranslationLanguage (SyncTranslator)

A native, 100% local macOS menu-bar translator for live calls (Slack, Microsoft Teams, or any browser/app) and workplace chat — powered by Apple Silicon (**MLX**, **CoreML / ANE**, and **Core Audio Process Tap**). No cloud APIs, no audio leaving your Mac.

---

## Features

### 1. Live Call Subtitles (Teleprompter Overlay)
- **Two-phase "Draft + Commit" streaming (~1–1.5 s latency):** while someone speaks, **Parakeet TDT v3** (CoreML on Apple Neural Engine) updates a grey italic draft every ~0.9 s. Once a completed clause is detected using word-level timestamps, the audio buffer is trimmed cleanly at the acoustic midpoint and sent to **TranslateGemma 4B** (MLX on Metal GPU) with live token streaming.
- **25-language auto-detection & selectable target language:** detects the spoken language on-device via Apple `NaturalLanguage` (constrained to Parakeet's 25 European languages), passes the real ISO 639-1 source code to TranslateGemma, and translates into any of 29 selectable target languages (switchable live right from the menu bar or floating subtitle header). Displays a flag + language badge (`🇬🇧 EN`, `🇩🇪 DE`, `🇫🇷 FR`, `🇪🇸 ES`, `🇺🇦 UK`, `🇷🇺 RU`, etc.) beside the speaker tag, and skips redundant translation when speech is already in the target language.
- **Speaker diarization:** identifies and tracks speakers (`Speaker 1`, `Speaker 2`, …) using unified loop-padded **WeSpeaker** embeddings with active-speaker hysteresis and phantom-speaker suppression.
- **Teleprompter UX:** coalesced smooth scrolling, top-edge gradient fade, active reading-zone contrast, grouped consecutive clauses per speaker, screen-share privacy (`sharingType = .none` — hidden during Slack/Teams screen sharing), and an optional experimental **Draft** translation toggle.

### 2. Synchronous Voiceover (TTS + Adaptive Speedup + Audio Ducking)
- **Pluggable lazy-loaded TTS:** built behind a `SpeechSynthesizer` protocol (`load` / `unload` on toggle) with a zero-dependency macOS `AVSpeechSynthesizer` PCM backend that automatically picks the highest-quality installed voice (`Premium → Enhanced → Default`) for the selected target language. Ready to swap in Piper ONNX or Qwen3-TTS.
- **Adaptive time-stretching (`AVAudioUnitTimePitch`):** since translated speech can be 15–20% longer than the original, playback smoothly accelerates up to `1.30x` without pitch distortion whenever the queue exceeds ~1.4 s, and drops stale unsynthesized items if backlog exceeds 6.5 s.
- **Core Audio Process Tap ducking:** when voiceover is enabled, switches the tap to `.mutedWhenTapped` with stereo pass-through and a lock-free exponential gain envelope (35 ms attack to `-12 / -15 / -18 dB`, 350 ms release) while keeping the STT stream at full 100% volume. Automatically reconnects when switching headphones / AirPods.

### 3. Optional Real-Time Noise Suppression
- Bundled **DeepFilterNet3** (48 kHz CPU via `libdf.dylib` + ONNX weights in `ThirdParty/DeepFilterNet/`) with selectable strength (`18 dB` gentle / `100 dB` max), async background warm-up, and zero UI blocking.

### 4. Workplace Chat Hotkeys (Slack / Teams / Any App)
- **`⌥⌘T`** — translate selected text into a non-activating floating HUD near the cursor (with one-click Copy / Replace).
- **`⌥⌘R`** — translate selected text (or the entire input field if nothing is selected) and replace it in-place while preserving your clipboard.

### 5. Virtual Microphone Routing (Foundation for Outgoing Voice)
- Built-in **BlackHole 2ch** router (`VirtualMicRouter`) with a 440 Hz test chime and live physical-mic **Bypass** toggle for testing outgoing Slack/Teams mic routing.

---

## Requirements

- **Mac with Apple Silicon** (M1 / M2 / M3 / M4; 16 GB RAM minimum, **24 GB recommended** for running Slack/Teams alongside local models).
- **macOS 15+** (built with Core Audio Process Tap, `Synchronization.Atomic`, and SwiftUI `onScrollGeometryChange`).
- **Xcode** (with Swift 6 / macOS SDK matching the project's `MACOSX_DEPLOYMENT_TARGET` in `TranslationLanguage.xcodeproj/project.xcproj`).
- **Headphones** (strongly recommended for calls to avoid acoustic echo).
- *(Optional)* **[BlackHole 2ch](https://existential.audio/blackhole/)** if you want to test the virtual microphone test-tone / Bypass controls:
  ```bash
  brew install blackhole-2ch
  sudo killall coreaudiod
  ```

---

## Quick Start (Build & Run)

### 1. Clone the repository
```bash
git clone https://github.com/zhyvago/TranslationLanguage.git
cd TranslationLanguage
```

All Swift Package dependencies (`FluidAudio`, `mlx-swift`, `mlx-swift-lm`, `swift-transformers`, `swift-huggingface`) are pinned in `Package.resolved`, and `DeepFilterNet3` (`libdf.dylib` + `DeepFilterNet3_onnx.tar.gz`) is already bundled in `ThirdParty/DeepFilterNet/`.

### 2. Configure Code Signing (Important!)
The Xcode project currently uses a local signing identity (`LocalTranslatorSign`) so macOS keeps Accessibility and System Audio permissions stable across rebuilds.

Before your first build, open the project in Xcode:
```bash
open TranslationLanguage.xcodeproj
```
1. Select the **`TranslationLanguage`** target → **Signing & Capabilities**.
2. Either:
   - **Fastest (one-time testing):** switch **Signing Certificate** to **Sign to Run Locally**, or select your own **Apple Development** team/certificate.
   - **Recommended (persistent macOS permissions across rebuilds):** create a self-signed code signing certificate named `LocalTranslatorSign` in **Keychain Access → Certificate Assistant → Create a Certificate…** (Identity Type: Self Signed Root, Certificate Type: Code Signing) and keep the existing setting.
3. If your Xcode uses an older macOS SDK than `27.2`, lower `MACOSX_DEPLOYMENT_TARGET` in Build Settings (e.g., to `15.0` or your current macOS version).

### 3. Build and Run
- **In Xcode:** select scheme **`MyApp`** (Release configuration is recommended — MLX and audio DSP run dramatically faster in Release) and press **`⌘R`**.
- **Or from Terminal:**
  ```bash
  xcodebuild -project TranslationLanguage.xcodeproj \
    -scheme MyApp \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    build
  ```

After launching, look for the **`character.bubble`** icon in the macOS menu bar (top-right).

---

## First-Launch Setup & Permissions

1. **Accessibility permission (for `⌥⌘T` / `⌥⌘R` chat hotkeys):**
   - Click **"Grant Accessibility Permission (for Slack/Teams)"** in the menu bar popover, or enable `TranslationLanguage` in **System Settings → Privacy & Security → Accessibility**.
2. **System Audio Recording permission (for call capture):**
   - Granted automatically on the first tap start, or manage it in **System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only**.
   - If the status shows *"All zeros"*, confirm this permission is enabled and restart the app.
3. **Automatic model downloads (first run only, ~3.2 GB total):**
   - **TranslateGemma 4B (4-bit MLX):** ~2.6 GB (cached in HuggingFace cache).
   - **Parakeet TDT v3 (CoreML):** ~500 MB.
   - **Silero VAD + Pyannote/WeSpeaker Diarizer (CoreML):** ~100 MB.
4. *(Optional, for better built-in voiceover quality)*:
   - Install **Enhanced** or **Premium** voices for your target language in **System Settings → Accessibility → Spoken Content → System Voice → Manage Voices…**. The app automatically picks the highest-quality installed voice for whichever target language is selected.

---

## Architecture Overview

| File | Responsibility |
| --- | --- |
| `MyApp.swift` | Menu bar UI (`SyncTranslatorApp`) and `TranslatorAppViewModel` coordinating all stages. |
| `IncomingCallTap.swift` | Core Audio Process Tap (`Slack/Teams` or `System excluding self`), lock-free SPSC `FloatRingBuffer`, 16 kHz / 48 kHz resampling, and `.mutedWhenTapped` stereo ducking pass-through. |
| `DeepFilterNetDenoiser.swift` | Optional 48 kHz CPU noise suppressor (`libdf.dylib`) with async 8 MB stack warm-up. |
| `LiveSubtitlePipeline.swift` | Decoupled two-worker pipeline: ANE worker (Silero VAD + rolling Parakeet ASR) and GPU worker (`TranslateGemma 4B` streaming + WeSpeaker diarizer + `LanguageMemory`). |
| `ClauseCommitAnalyzer.swift` | `WordTiming`-based clause boundary detector and acoustic-midpoint audio buffer trimmer. |
| `LanguageDetector.swift` | On-device language detector (`NaturalLanguage.NLLanguageRecognizer` + Cyrillic/Greek/CJK script fast paths) for 25 speech languages and 29 target/text languages. |
| `TranslationEngine.swift` | MLX Swift actor wrapping `TranslateGemma 4B` (4-bit / 8-bit) with cooperative cancellation and streaming `onChunk`. |
| `SpeechSynthesizer.swift` | Lazy-loaded `SpeechSynthesizer` protocol + `SystemSpeechSynthesizer` (`AVSpeechSynthesizer` PCM output). |
| `AdaptiveTTSPlayer.swift` | FIFO TTS playback queue with `AVAudioUnitTimePitch` adaptive acceleration (`1.0x–1.30x`) and ducking trigger. |
| `LiveSubtitlesPanel.swift` | Floating teleprompter `NSPanel` (`sharingType = .none`) with smooth scrolling, speaker/language badges, and live draft dock. |
| `TranslationHUDPanel.swift` | Cursor-anchored floating HUD for chat hotkey translations. |
| `SelectionBridge.swift` / `GlobalHotKeyManager.swift` | Global Carbon hotkeys (`⌥⌘T` / `⌥⌘R`) and AX/clipboard selection bridge with pasteboard restoration. |
| `VirtualMicRouter.swift` / `AudioDeviceCatalog.swift` | Core Audio device/process discovery and BlackHole 2ch virtual microphone router. |

---

## Troubleshooting

- **Only silence / zeros in audio capture:** open *System Settings → Privacy & Security → Screen & System Audio Recording* and verify the app is enabled under *System Audio Recording Only*. If you rebuilt with a new ad-hoc signature, toggle the permission off and back on.
- **Slack/Teams not detected:** start an active call first, or enable **"Fallback capture (all system audio)"** to capture browser calls (Google Meet, Zoom web, YouTube, etc.).
- **Bluetooth headphones audio quality:** if Bluetooth switches to low-bandwidth HFP (16 kHz) when using the mic, prefer wired headphones or a separate USB/built-in mic with headphones set to output-only.

---

## License & Third-Party Notices

This project is licensed under the **MIT License** — see [LICENSE](LICENSE) for details.

Third-party components and models used by this project remain under their respective licenses:
- **[DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet)** (`ThirdParty/DeepFilterNet/`): dual-licensed under MIT / Apache-2.0.
- **[FluidAudio](https://github.com/FluidInference/FluidAudio)** (Silero VAD, Parakeet TDT v3, Pyannote / WeSpeaker diarization).
- **[MLX Swift](https://github.com/ml-explore/mlx-swift)** & **[mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm)** (MIT License).
- **[TranslateGemma](https://huggingface.co/mlx-community)** weights are downloaded on demand at runtime and subject to Google's Gemma Terms of Use.
