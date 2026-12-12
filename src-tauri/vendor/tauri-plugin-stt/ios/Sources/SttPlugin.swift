import AVFoundation
import Speech
import Tauri
import UIKit
import WebKit

// Patched for Raahe Hidayat (from tauri-plugin-stt 0.2.2). Upstream froze / crashed the app on
// the first mic tap. The fixes:
// - Tauri runs plugin commands on a background "ipc" queue, but recognizer callbacks arrive on
//   main. Both touched AVAudioEngine/AVAudioSession at the same time, which can deadlock main.
//   All work now happens on the main thread.
// - A fresh AVAudioEngine is made for every session. The one created at launch had a stale input
//   format once the session switched to playAndRecord, and installTap aborted the app.
// - Callbacks from an old, cancelled task are ignored, so they can't kill the new session.
// - No native auto-restart: the JS side restarts on "idle", and two restarters raced.

struct ListenConfig: Decodable {
    let language: String?
    let interimResults: Bool?
    let continuous: Bool?
    let maxDuration: Int?
    let onDevice: Bool?

    static let `default` = ListenConfig(language: nil, interimResults: true, continuous: false, maxDuration: nil, onDevice: nil)
}

class SttPlugin: Plugin, SFSpeechRecognitionTaskDelegate {
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var isListening = false
    private var maxDurationTimer: DispatchWorkItem?

    override init() {
        super.init()
        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.addObserver(self, selector: #selector(handleInterruption), name: AVAudioSession.interruptionNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(handleRouteChange), name: AVAudioSession.routeChangeNotification, object: session)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func onMain(_ work: @escaping () -> Void) {
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    // MARK: - Audio session notifications (posted on arbitrary threads)

    @objc private func handleRouteChange(notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        onMain { [weak self] in self?.endSession() }
    }

    @objc private func handleInterruption(notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        onMain { [weak self] in
            guard let self = self, self.isListening else { return }
            self.trigger("error", data: ["code": "CANCELLED", "message": "Recognition interrupted by system"] as JSObject)
            self.endSession()
        }
    }

    // MARK: - SFSpeechRecognitionTaskDelegate (main queue)

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didHypothesizeTranscription transcription: SFTranscription) {
        guard task === recognitionTask else { return }
        sendResult(transcription, isFinal: false)
    }

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishRecognition recognitionResult: SFSpeechRecognitionResult) {
        guard task === recognitionTask else { return }
        sendResult(recognitionResult.bestTranscription, isFinal: true)
    }

    func speechRecognitionTaskWasCancelled(_ task: SFSpeechRecognitionTask) {
        guard task === recognitionTask else { return }
        endSession()
    }

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishSuccessfully successfully: Bool) {
        guard task === recognitionTask else { return }
        if !successfully {
            trigger("error", data: ["code": "UNKNOWN", "message": task.error?.localizedDescription ?? "Recognition finished unsuccessfully"] as JSObject)
        }
        endSession()
    }

    private func sendResult(_ transcription: SFTranscription, isFinal: Bool) {
        var data: JSObject = ["transcript": transcription.formattedString, "isFinal": isFinal]
        if let confidence = transcription.segments.last?.confidence {
            data["confidence"] = confidence
        }
        trigger("result", data: data)
    }

    // MARK: - Commands (called on Tauri's background ipc queue → hop to main)

    @objc public func startListening(_ invoke: Invoke) throws {
        let args = (try? invoke.parseArgs(ListenConfig.self)) ?? .default
        requestAccess { [weak self] error in
            guard let self = self else { return }
            if let error = error { return invoke.reject(error) }
            if self.isListening { return invoke.resolve() }
            do {
                try self.startRecognition(config: args)
                invoke.resolve()
            } catch {
                self.stopRecognition()
                invoke.reject("Failed to start recognition: \(error.localizedDescription)")
            }
        }
    }

    @objc public func stopListening(_ invoke: Invoke) throws {
        onMain { [weak self] in
            self?.stopRecognition()
            invoke.resolve()
        }
    }

    @objc public func isAvailable(_ invoke: Invoke) throws {
        onMain {
            let available = SFSpeechRecognizer()?.isAvailable ?? false
            var result: JSObject = ["available": available]
            if !available { result["reason"] = "Speech recognition not available on this device" }
            invoke.resolve(result)
        }
    }

    @objc public func getSupportedLanguages(_ invoke: Invoke) throws {
        let languages = SFSpeechRecognizer.supportedLocales().map {
            ["code": $0.identifier, "name": $0.localizedString(forIdentifier: $0.identifier) ?? $0.identifier]
        }
        invoke.resolve(["languages": languages])
    }

    @objc public func checkPermission(_ invoke: Invoke) throws {
        invoke.resolve(["microphone": micStatus(), "speechRecognition": speechStatus()])
    }

    @objc public func requestPermission(_ invoke: Invoke) throws {
        // One prompt after the other, then answer on main.
        AVAudioSession.sharedInstance().requestRecordPermission { _ in
            SFSpeechRecognizer.requestAuthorization { _ in
                DispatchQueue.main.async {
                    invoke.resolve(["microphone": self.micStatus(), "speechRecognition": self.speechStatus()])
                }
            }
        }
    }

    // MARK: - Private (main thread only)

    private func micStatus() -> String {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return "granted"
        case .denied: return "denied"
        default: return "unknown"
        }
    }

    private func speechStatus() -> String {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return "granted"
        case .denied, .restricted: return "denied"
        default: return "unknown"
        }
    }

    /// Asks for whatever isn't decided yet, then calls back on main with nil or an error message.
    private func requestAccess(_ done: @escaping (String?) -> Void) {
        let finish = { DispatchQueue.main.async {
            if SFSpeechRecognizer.authorizationStatus() != .authorized {
                done("Speech recognition permission denied. Please enable it in Settings.")
            } else if AVAudioSession.sharedInstance().recordPermission != .granted {
                done("Microphone permission denied. Please enable it in Settings.")
            } else {
                done(nil)
            }
        } }
        AVAudioSession.sharedInstance().requestRecordPermission { _ in
            SFSpeechRecognizer.requestAuthorization { _ in finish() }
        }
    }

    private func startRecognition(config: ListenConfig) throws {
        let locale = config.language.map { Locale(identifier: $0) } ?? Locale.current
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw NSError(domain: "SttPlugin", code: -1, userInfo: [NSLocalizedDescriptionKey: "Speech recognition not available for language: \(locale.identifier)"])
        }
        recognizer.queue = OperationQueue.main
        speechRecognizer = recognizer

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth])
        if #available(iOS 13, *) {
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true) // the game buzzes per zikr
        }
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        // Fresh engine every time: its input format must match the route that's active now.
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "SttPlugin", code: -1, userInfo: [NSLocalizedDescriptionKey: "Microphone is not available"])
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = config.interimResults ?? true
        if #available(iOS 13, *) {
            request.requiresOnDeviceRecognition = (config.onDevice ?? false) && recognizer.supportsOnDeviceRecognition
        }
        // The tap runs on the audio thread: it captures this request, never reads self.
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        try engine.start()

        audioEngine = engine
        recognitionRequest = request
        recognitionTask = recognizer.recognitionTask(with: request, delegate: self)
        isListening = true
        trigger("stateChange", data: ["state": "listening"] as JSObject)

        if let ms = config.maxDuration, ms > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.isListening else { return }
                self.trigger("error", data: ["code": "TIMEOUT", "message": "Maximum duration reached"] as JSObject)
                self.endSession()
            }
            maxDurationTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
        }
    }

    /// Session ended on its own (or was interrupted): tear down and tell JS, which may restart.
    private func endSession() {
        let wasListening = isListening || recognitionTask != nil
        stopRecognition()
        if wasListening {
            trigger("stateChange", data: ["state": "idle"] as JSObject)
        }
    }

    private func stopRecognition() {
        maxDurationTimer?.cancel()
        maxDurationTimer = nil
        // Clear the task first so its cancel/finish callbacks are recognised as stale.
        let task = recognitionTask
        recognitionTask = nil
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        task?.cancel()
        let wasActive = isListening
        isListening = false
        if wasActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

@_cdecl("init_plugin_stt")
func initPlugin() -> Plugin {
    return SttPlugin()
}
