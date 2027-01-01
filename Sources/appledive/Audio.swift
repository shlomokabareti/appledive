import AVFAudio
import Foundation
import Speech

/// On-device voice I/O via Apple frameworks only — no custom pipelines.
///
/// STT: SFSpeechRecognizer + AVAudioEngine mic tap, on-device recognition.
/// TTS: `/usr/bin/say`, the system TTS CLI — runs in its own process with
/// its own runloop, so it works from any thread. (AVSpeechSynthesizer was
/// tried first: its delegate callbacks are delivered on the main runloop,
/// which a stdio MCP server never drains, so `speak` hung forever.)
///
/// Both are exposed as ordinary MCP tools (`listen`, `speak`): the driving
/// agent decides when to listen and what to say, so its own turn loop is
/// the conversation — no separate voice daemon.

/// libSystem SPI (declared in `<spawn.h>`): the pid of the process TCC
/// attributes privacy requests to. Read-only; used to preflight whether
/// the responsible app's Info.plist declares a usage-description key
/// before requesting a permission that would otherwise kill this process.
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsibility_get_pid_responsible_for_pid(_ pid: Int32) -> UInt32

enum Voice {

    // MARK: - Errors

    enum VoiceError: Error, LocalizedError {
        case denied(String)
        case unavailable(String)
        case timeout

        var errorDescription: String? {
            switch self {
            case .denied(let m): return "voice permission denied: \(m)"
            case .unavailable(let m): return "voice unavailable: \(m)"
            case .timeout: return "listen timed out"
            }
        }
    }

    // MARK: - Permissions

    /// The process TCC holds responsible for privacy prompts triggered
    /// here — e.g. Rex Server for anything run in a Rex terminal,
    /// Terminal.app for a plain shell, this binary itself when launched
    /// standalone. Resolved with `responsibility_get_pid_responsible_for_pid`,
    /// the same SPI TCC attributes by, so the answer matches exactly what
    /// the daemon will enforce. Returns nil when the responsible process
    /// isn't inside a `.app` bundle, in which case this binary's own
    /// embedded Info.plist is what TCC reads.
    private static func responsibleApp() -> (name: String, info: [String: Any])? {
        let rpid = Int32(bitPattern: responsibility_get_pid_responsible_for_pid(getpid()))
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(rpid, &buf, UInt32(MAXPATHLEN)) > 0 else { return nil }
        let exePath = String(cString: buf)
        guard let appRange = exePath.range(of: ".app/") else { return nil }
        let plistPath = String(exePath[exePath.startIndex..<appRange.upperBound])
            + "/Contents/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath) as? [String: Any]
        else { return nil }
        let name = dict["CFBundleName"] as? String
            ?? dict["CFBundleExecutable"] as? String
            ?? (plistPath as NSString).deletingLastPathComponent
        return (name, dict)
    }

    /// TCC kills the process outright when a permission request reaches it
    /// and the responsible app's Info.plist lacks the usage-description key
    /// (verified empirically: appledive under Rex Server died on
    /// NSSpeechRecognitionUsageDescription despite carrying its own embedded
    /// plist). Check first so every host — Rex, Terminal, Claude.app,
    /// ChatGPT, a launchd agent — gets a clean actionable error instead of
    /// a kernel kill. Only checks services that are still undetermined;
    /// already-granted or denied states never reach the prompting path.
    private static func preflightVoicePermissions() throws {
        guard let host = responsibleApp() else { return }
        var missing: [String] = []
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined,
           host.info["NSSpeechRecognitionUsageDescription"] == nil {
            missing.append("NSSpeechRecognitionUsageDescription")
        }
        if AVAudioApplication.shared.recordPermission == .undetermined,
           host.info["NSMicrophoneUsageDescription"] == nil {
            missing.append("NSMicrophoneUsageDescription")
        }
        guard !missing.isEmpty else { return }
        throw VoiceError.denied(
            "\(host.name) is missing \(missing.joined(separator: " and ")) "
            + "in its Info.plist — macOS kills processes that request it "
            + "without the key. Add the usage description to \(host.name) "
            + "or run appledive under a host that declares it.")
    }

    static func requestSpeechAuth() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    static func requestMicAuth() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    // MARK: - TTS

    /// Speak `text` via `/usr/bin/say` and block until the utterance
    /// finishes. `rate` is 0.0–1.0 (0.5 ≈ normal), mapped to `say -r`
    /// words-per-minute. `voice` is a `say -v` voice name (see `say -v ?`).
    /// Text goes over stdin so arbitrarily long strings are safe.
    static func speak(_ text: String, voice: String? = nil,
                      rate: Double? = nil) async throws {
        guard !text.isEmpty else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        var arguments: [String] = []
        if let voice, !voice.isEmpty { arguments += ["-v", voice] }
        let wpm = 100 + Int(min(max(rate ?? 0.5, 0), 1) * 200)
        arguments += ["-r", "\(wpm)"]
        process.arguments = arguments

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { p in
                if p.terminationStatus == 0 {
                    cont.resume()
                } else {
                    let err = String(
                        data: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
                        encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    cont.resume(throwing: VoiceError.unavailable(
                        "say exited \(p.terminationStatus)\(err.isEmpty ? "" : ": \(err)")"))
                }
            }
            do {
                try process.run()
            } catch {
                cont.resume(throwing: error)
                return
            }
            stdinPipe.fileHandleForWriting.write(Data(text.utf8))
            try? stdinPipe.fileHandleForWriting.close()
        }
    }

    // MARK: - STT

    /// Listen on the mic until `silence` seconds pass with no new
    /// transcription (endpointing) or `timeout` seconds elapse.
    /// Returns the best transcript; empty string if nothing was heard.
    static func listen(timeout: TimeInterval = 15,
                       silence: TimeInterval = 1.2,
                       locale: Locale? = nil) async throws -> String {
        try preflightVoicePermissions()
        let speechAuth = await requestSpeechAuth()
        guard speechAuth == .authorized else {
            throw VoiceError.denied("speech recognition is \(speechAuth == .denied ? "denied" : "restricted") — grant in System Settings > Privacy & Security")
        }
        guard await requestMicAuth() else {
            throw VoiceError.denied("microphone — grant in System Settings > Privacy & Security")
        }
        let recognizer: SFSpeechRecognizer?
        if let locale {
            recognizer = SFSpeechRecognizer(locale: locale)
        } else {
            recognizer = SFSpeechRecognizer()
        }
        guard let recognizer, recognizer.isAvailable else {
            throw VoiceError.unavailable("no speech recognizer for locale \(locale?.identifier ?? "system")")
        }

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var _text = ""
            private var _lastChange = Date()
            private var _done = false
            var finished: Bool {
                lock.lock(); defer { lock.unlock() }
                return _done
            }
            var text: String {
                lock.lock(); defer { lock.unlock() }
                return _text
            }
            var lastChange: Date {
                lock.lock(); defer { lock.unlock() }
                return _lastChange
            }
            func update(_ t: String) {
                lock.lock()
                _text = t
                _lastChange = Date()
                lock.unlock()
            }
            func markDone() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if _done { return false }
                _done = true
                return true
            }
        }
        let box = Box()

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }

        // Cleanup + one-shot resume state, shared between the recognition
        // callback, the watchdog, and the continuation.
        final class Teardown: @unchecked Sendable {
            var engine: AVAudioEngine?
            var request: SFSpeechAudioBufferRecognitionRequest?
            var task: SFSpeechRecognitionTask?
            func run() {
                engine?.inputNode.removeTap(onBus: 0)
                engine?.stop()
                request?.endAudio()
                task?.cancel()
            }
        }
        final class Finisher: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private let cont: CheckedContinuation<String, any Error>
            private let teardown: Teardown
            private let box: Box
            init(cont: CheckedContinuation<String, any Error>,
                 teardown: Teardown, box: Box) {
                self.cont = cont
                self.teardown = teardown
                self.box = box
            }
            func finish(_ text: String?, _ error: (any Error)?) {
                lock.lock()
                guard !resumed, box.markDone() else { lock.unlock(); return }
                resumed = true
                lock.unlock()
                teardown.run()
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: text ?? "")
                }
            }
        }
        let teardown = Teardown()
        teardown.engine = engine
        teardown.request = request

        return try await withCheckedThrowingContinuation { cont in
            let finisher = Finisher(cont: cont, teardown: teardown, box: box)

            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    box.update(result.bestTranscription.formattedString)
                    if result.isFinal {
                        finisher.finish(result.bestTranscription.formattedString, nil)
                    }
                }
                if let error {
                    // Cancellation at teardown surfaces here too — the
                    // markDone guard makes the first finish win.
                    finisher.finish(nil, error)
                }
            }
            teardown.task = task

            let format = engine.inputNode.outputFormat(forBus: 0)
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024,
                                        format: format) { buffer, _ in
                request.append(buffer)
            }
            do {
                try engine.start()
            } catch {
                finisher.finish(nil, error)
                return
            }

            // Endpointing watchdog: silence after speech, or hard timeout.
            Task {
                let start = Date()
                while !box.finished {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if box.finished { break }
                    let idle = Date().timeIntervalSince(box.lastChange)
                    if !box.text.isEmpty && idle >= silence {
                        finisher.finish(box.text, nil)
                        break
                    }
                    if Date().timeIntervalSince(start) >= timeout {
                        finisher.finish(box.text.isEmpty ? nil : box.text,
                                        box.text.isEmpty ? VoiceError.timeout : nil)
                        break
                    }
                }
            }
        }
    }
}
