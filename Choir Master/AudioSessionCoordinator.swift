import AVFoundation

@MainActor protocol AudioSessionDriving {
    var category: AVAudioSession.Category { get }
    var categoryOptions: AVAudioSession.CategoryOptions { get }
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
    func setPreferredIOBufferDuration(_ duration: TimeInterval) throws
}

@MainActor private struct SystemAudioSession: AudioSessionDriving {
    private var session: AVAudioSession { .sharedInstance() }
    var category: AVAudioSession.Category { session.category }
    var categoryOptions: AVAudioSession.CategoryOptions { session.categoryOptions }
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        try session.setCategory(category, mode: mode, options: options)
    }
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws { try session.setActive(active, options: options) }
    func setPreferredIOBufferDuration(_ duration: TimeInterval) throws { try session.setPreferredIOBufferDuration(duration) }
}

/// The only owner of AVAudioSession. Clients describe their actual audio needs.
@MainActor final class AudioSessionCoordinator {
    enum Client: Hashable { case sound, recording, playback, tuner }
    private let driver: any AudioSessionDriving
    init(driver: (any AudioSessionDriving)? = nil) { self.driver = driver ?? SystemAudioSession() }
    // Session claims are released explicitly. Avoid the isolated-deinit back-deployment
    // runtime path, which crashes on the iOS 18.5 simulator with this toolchain.
    nonisolated deinit {}
    private(set) var clients: Set<Client> = []
    private var active = false
    private var interrupted = false
    var preferredInputID: String {
        get { UserDefaults.standard.string(forKey: "recordingInputID") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "recordingInputID") }
    }

    var practiceSpeaker = false
    var playbackSpeaker = false
    private var speakerOverridden = false

    private var usesSystemSession: Bool { driver is SystemAudioSession }

    func applyInputPreference() throws {
        guard usesSystemSession else { return }
        let audio = AVAudioSession.sharedInstance()
        let id = preferredInputID
        let input = audio.availableInputs?.first { $0.uid == id }
        if !id.isEmpty && input == nil {
            throw NSError(domain: "ChoirInput", code: 1, userInfo: [
                NSLocalizedDescriptionKey: analysisText("Valittu mikrofoni ei ole käytettävissä.")
            ])
        }
        try audio.setPreferredInput(input)
    }

    func verifyInputPreference() throws {
        guard usesSystemSession, !preferredInputID.isEmpty else { return }
        guard AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.uid == preferredInputID }) else {
            throw NSError(domain: "ChoirInput", code: 2, userInfo: [
                NSLocalizedDescriptionKey: analysisText("Valittua mikrofonia ei saatu käyttöön.")
            ])
        }
    }

    var onChange: (() -> Void)?
    var onError: ((Error) -> Void)?

    func begin(_ client: Client, userInitiated: Bool = false) throws {
        // A document provider/audio preview can interrupt us without a matching
        // ended notification. An explicit new Play action may try activation again;
        // the system still rejects activation if another activity needs exclusivity.
        if interrupted && userInitiated {
            interrupted = false
            active = false
        }
        guard !interrupted else { throw AudioSessionError.interrupted }
        guard !clients.contains(client) else { return }
        // The tuner owns microphone capture, but an explicitly enabled reference may play.
        guard client == .tuner ? clients.subtracting([.sound]).isEmpty :
                (!clients.contains(.tuner) || client == .sound) else {
            throw AudioSessionError.tunerBusy
        }
        let previous = clients
        clients.insert(client)
        do { try reconcile(); onChange?() }
        catch { clients = previous; try? reconcile(); onChange?(); throw error }
    }
    func end(_ client: Client) {
        guard clients.remove(client) != nil else { return }
        do { try reconcile() } catch { onError?(error) }
        onChange?()
    }
    func interruptionBegan() {
        interrupted = true; active = false; speakerOverridden = false
        clients.removeAll(); onChange?()
    }
    func interruptionEnded() {
        // Ignore a late end notification after the user has already reactivated.
        guard interrupted else { return }
        interrupted = false
        active = false
    }

    private func reconcile() throws {
        guard !interrupted else { return }
        let session = driver
        if clients.isEmpty {
            if speakerOverridden {
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                speakerOverridden = false
            }
            if active {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
                active = false
            }
            // Do not retain microphone routing after the recorder has stopped.
            if session.category != .playback || session.categoryOptions != [.mixWithOthers] {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            return
        }
        let needsInput = clients.contains(.recording) || clients.contains(.tuner)
        let forceSpeaker = usesSystemSession && !needsInput &&
            (clients.contains(.playback) ? playbackSpeaker : clients.contains(.sound) && practiceSpeaker)
        if speakerOverridden && !forceSpeaker {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
            speakerOverridden = false
        }
        let category: AVAudioSession.Category = needsInput || forceSpeaker ? .playAndRecord : .playback
        let options: AVAudioSession.CategoryOptions = category == .playAndRecord ? [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers] : [.mixWithOthers]
        if session.category != category || session.categoryOptions != options {
            try session.setCategory(category, mode: .default, options: options)
        }
        if !active {
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true, options: [])
            active = true
        }
        if forceSpeaker && !speakerOverridden {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
            speakerOverridden = true
        }
    }
}

private nonisolated enum AudioSessionError: LocalizedError {
    case interrupted, tunerBusy
    var errorDescription: String? {
        switch self {
        case .interrupted:
            return analysisText("Äänentoisto keskeytyi. Käynnistä kuuntelu uudelleen, kun muu ääntä käyttävä toiminto on päättynyt.")
        case .tunerBusy:
            return analysisText("Lopeta viritysmittarin kuuntelu ennen tallenteen toistoa tai äänitystä.")
        }
    }
}
