import AVFoundation
import Combine
import os

/// Microphone recordings stay in the app's Documents directory; no network is used.
@MainActor final class RecordingManager: NSObject, ObservableObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    @Published private(set) var recordings: [RehearsalRecording] = []
    @Published private(set) var loading = true
    @Published private(set) var importing = false
    @Published private(set) var importProgress: Double = 0
    @Published private(set) var nearClipping = false
    @Published private(set) var lowSignal = false
    @Published private(set) var channelPeaks: [Float] = []
    @Published private(set) var inputName: String?
    @Published private(set) var preferredInputID = ""
    @Published private(set) var inputs: [AVAudioSessionPortDescription] = []
    @Published var recordPCM = UserDefaults.standard.bool(forKey: "recordPCM") {
        didSet { UserDefaults.standard.set(recordPCM, forKey: "recordPCM") }
    }
    @Published var practiceSpeaker = UserDefaults.standard.bool(forKey: "practiceSpeaker") {
        didSet {
            UserDefaults.standard.set(practiceSpeaker, forKey: "practiceSpeaker")
            session.practiceSpeaker = practiceSpeaker
        }
    }
    @Published var playbackSpeaker = UserDefaults.standard.bool(forKey: "playbackSpeaker") {
        didSet {
            UserDefaults.standard.set(playbackSpeaker, forKey: "playbackSpeaker")
            session.playbackSpeaker = playbackSpeaker
        }
    }
    @Published private(set) var exportProgress: Double?
    private var exportTask: Task<Void, Never>?

    private var activeImport: ImportRequest?
    private var importWorkers = 0
    private let beforeImport: (@Sendable (URL) async -> Void)?

    private struct ImportRequest {
        let id: UUID
        let completion: CheckedContinuation<RehearsalRecording?, Never>
        let worker: Task<Void, Never>
        let watchdog: Task<Void, Never>
        let lastActivity: OSAllocatedUnfairLock<ContinuousClock.Instant>
    }
    @Published private(set) var recording = false
    @Published private(set) var requestingPermission = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var playing: UUID?
    @Published var error: String?
    private let session: AudioSessionCoordinator
    var practiceSoundActive: (() -> Bool)?
    private var practiceStart: Double?
    private var practiceEnd: Double?
    private var practiceSpans: [RecordingPracticeSpan] = []

    func updatePracticeSound(active: Bool) {
        guard let recorder else { return }
        let time = max(0, recorder.currentTime)
        if active {
            // Merge short gaps so repeated attacks cannot grow metadata without bound.
            if let end = practiceEnd, time > end {
                finishPracticeSpan(at: end)
            }
            if practiceStart == nil { practiceStart = time }
            practiceEnd = nil
        } else if practiceStart != nil {
            practiceEnd = time + 0.3
        }
    }

    private func finishPracticeSpan(at time: Double) {
        guard let start = practiceStart else { return }
        practiceStart = nil
        practiceEnd = nil
        let span = RecordingPracticeSpan(start: start, end: max(start, time))
        if practiceSpans.count < 10000 {
            practiceSpans.append(span)
        } else if let last = practiceSpans.last {
            practiceSpans[practiceSpans.count - 1] = RecordingPracticeSpan(start: last.start, end: span.end)
        }
    }

    var prepareSession: (() -> Void)?
    nonisolated static let maximumDuration: TimeInterval = 2 * 60 * 60
    private var recorder: AVAudioRecorder?
    private let lowSignalTracker = LowSignalTracker()
    private var player: AVAudioPlayer?
    private var current: RehearsalRecording?
    private var timer: AnyCancellable?
    private var requestGeneration = 0
    private let directory: URL
    private var store: RecordingStore { RecordingStore(directory: directory) }

    init(session: AudioSessionCoordinator, directory directoryURL: URL? = nil,
         beforeImport: (@Sendable (URL) async -> Void)? = nil) {
        self.beforeImport = beforeImport
        self.session = session
        self.directory = directoryURL ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Recordings", isDirectory: true)
        super.init()
        preferredInputID = session.preferredInputID
        session.practiceSpeaker = practiceSpeaker
        session.playbackSpeaker = playbackSpeaker
        let directory = self.directory
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                Self.loadLibrary(directory: directory)
            }.value
            guard let self else { return }
            self.recordings = loaded.items
            self.error = loaded.error
            self.loading = false
        }
    }

    private nonisolated static func loadLibrary(directory: URL) -> (items: [RehearsalRecording], error: String?) {
        let store = RecordingStore(directory: directory)
        var recordings: [RehearsalRecording] = []
        var failure: String?
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do { recordings = try store.load() }
            catch {
                let backup = directory.appendingPathComponent("index-unreadable-" + UUID().uuidString + ".json")
                try FileManager.default.copyItem(at: store.index, to: backup)
                failure = error.localizedDescription
            }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])
            var known = Set(recordings.map(\.id))
            for file in files where file.lastPathComponent.hasPrefix(".import-") {
                let name = String(file.deletingPathExtension().lastPathComponent.dropFirst(".import-".count))
                if UUID(uuidString: name) != nil && RehearsalRecording.supportedExtensions.contains(file.pathExtension) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            for file in files where RehearsalRecording.supportedExtensions.contains(file.pathExtension) {
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                      !known.contains(id), let audio = try? AVAudioPlayer(contentsOf: file), audio.duration > 0 else { continue }
                known.insert(id)
                recordings.append(RehearsalRecording(id: id, name: T("Tallenne"),
                    date: (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date(), duration: audio.duration, fileExtension: file.pathExtension))
            }
            recordings = recordings.filter { FileManager.default.fileExists(atPath: store.url($0).path) }.sorted { $0.date > $1.date }
            try store.save(recordings)
        } catch { failure = error.localizedDescription }
        return (recordings, failure)
    }
    func selectInput(_ id: String) {
        preferredInputID = id
        session.preferredInputID = id
    }

    func discoverInputs() async {
        guard !recording, !requestingPermission else { return }
        requestingPermission = true
        requestGeneration += 1
        let request = requestGeneration
        let granted = await AVAudioApplication.requestRecordPermission()
        guard request == requestGeneration else { return }
        requestingPermission = false
        guard granted else { error = T("Salli mikrofonin käyttö iPhonen asetuksissa."); return }
        guard session.clients.isEmpty else {
            error = analysisText("Pysäytä ääni ennen mikrofoniluettelon päivittämistä.")
            return
        }
        do {
            try session.begin(.recording)
            defer { session.end(.recording) }
            inputs = AVAudioSession.sharedInstance().availableInputs ?? []
        } catch { self.error = error.localizedDescription }
    }

    func cancelImport() {
        guard let id = activeImport?.id else { return }
        cancelImport(id: id)
    }

    private func cancelImport(id: UUID, error: String? = nil) {
        guard let request = activeImport, request.id == id else { return }
        request.worker.cancel()
        releaseImport(request, item: nil, error: error)
    }

    private func releaseImport(_ request: ImportRequest, item: RehearsalRecording?, error: String? = nil) {
        request.watchdog.cancel()
        activeImport = nil
        importing = false
        self.error = error
        request.completion.resume(returning: item)
    }

    private func startElapsedUpdates() {
        timer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.recording, let recorder = self.recorder else { return }
            self.elapsed = recorder.currentTime
            recorder.updateMeters()
            self.channelPeaks = (0..<(self.current?.channelCount ?? 1)).map { recorder.peakPower(forChannel: $0) }
            if self.channelPeaks.contains(where: { $0 >= -0.5 }) { self.nearClipping = true }
            if !self.channelPeaks.isEmpty {
                self.lowSignalTracker.accept(peaks: self.channelPeaks, interval: 0.2)
                self.lowSignal = self.lowSignalTracker.quiet
            }
            if (try? self.session.verifyInputPreference()) == nil {
                self.stop()
                self.error = analysisText("Valittua mikrofonia ei saatu käyttöön.")
            }
        }
    }
    func url(_ item: RehearsalRecording) -> URL { store.url(item) }
    /// Copy the original bytes without transcoding; analysis decodes the private copy.
    func importRecording(from source: URL) async -> RehearsalRecording? {
        guard !Task.isCancelled, !loading, !importing, !recording, !requestingPermission else { return nil }
        guard importWorkers < 2 else {
            error = analysisText("Tiedostopalvelu vastaa vielä aiempiin tuonteihin. Yritä hetken kuluttua uudelleen.")
            return nil
        }
        let stem = source.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = RehearsalRecording(id: UUID(), name: stem.isEmpty ? T("Tallenne") : String(stem.prefix(100)),
                                     date: Date(), duration: 0, fileExtension: source.pathExtension.lowercased())
        let destination = url(item)
        let temporary = directory.appendingPathComponent(".import-" + item.filename)
        let beforeImport = self.beforeImport
        return await withTaskCancellationHandler {
            await withCheckedContinuation { completion in
                guard !Task.isCancelled else { completion.resume(returning: nil); return }
                importing = true
                importProgress = 0
                error = nil
                stopPlayback()
                importWorkers += 1
                let lastActivity = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
                let worker = Task.detached(priority: .utility) { [weak self] in
                    var reported = -1
                    let result: Result<RehearsalRecording, Error>
                    do {
                        await beforeImport?(source)
                        try Task.checkCancellation()
                        let imported = try Self.copyImport(source: source, temporary: temporary, item: item) { progress in
                            lastActivity.withLock { $0 = .now }
                            let percent = Int(progress * 100)
                            guard percent != reported else { return }
                            reported = percent
                            Task { @MainActor [weak self] in
                                guard let self, self.activeImport?.id == item.id else { return }
                                self.importProgress = progress
                            }
                        }
                        result = .success(imported)
                    } catch { result = .failure(error) }
                    await self?.finishImport(id: item.id, temporary: temporary, destination: destination, result: result)
                    try? FileManager.default.removeItem(at: temporary)
                }
                let watchdog = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self, let request = self.activeImport, request.id == item.id else { return }
                        if request.lastActivity.withLock({ $0.duration(to: .now) }) >= .seconds(30) {
                            self.cancelImport(id: item.id, error: analysisText("Tuonti aikakatkaistiin. Tarkista tiedostopalvelu ja yritä uudelleen."))
                            return
                        }
                    }
                }
                activeImport = ImportRequest(id: item.id, completion: completion, worker: worker, watchdog: watchdog,
                                             lastActivity: lastActivity)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelImport(id: item.id) }
        }
    }

    private func finishImport(id: UUID, temporary: URL, destination: URL,
                              result: Result<RehearsalRecording, Error>) {
        importWorkers -= 1
        guard let request = activeImport, request.id == id else { return }
        do {
            let item = try result.get()
            try FileManager.default.moveItem(at: temporary, to: destination)
            do {
                let updated = [item] + recordings
                try store.save(updated)
                recordings = updated
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            releaseImport(request, item: item)
        } catch {
            // Complete cleanup before returning control to a caller whose import failed.
            try? FileManager.default.removeItem(at: temporary)
            releaseImport(request, item: nil, error: error is CancellationError ? nil : error.localizedDescription)
        }
    }

    private nonisolated static func copyImport(source: URL, temporary: URL,
                                               item: RehearsalRecording, progress: (Double) -> Void) throws -> RehearsalRecording {
        guard item.isValid else { throw RecordingImportError.unsupported }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            do {
                let reader = try FileHandle(forReadingFrom: readable)
                defer { try? reader.close() }
                let length = try reader.seekToEnd()
                let maximumBytes = UInt64(8) * 1024 * 1024 * 1024
                guard length <= maximumBytes else { throw RecordingImportError.tooLarge }
                try reader.seek(toOffset: 0)
                guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let writer = try FileHandle(forWritingTo: temporary)
                defer { try? writer.close() }
                var copied: UInt64 = 0
                while true {
                    try Task.checkCancellation()
                    guard let data = try reader.read(upToCount: 1_048_576), !data.isEmpty else { break }
                    copied += UInt64(data.count)
                    guard copied <= maximumBytes else { throw RecordingImportError.tooLarge }
                    try writer.write(contentsOf: data)
                    progress(0.5 * min(1, Double(copied) / Double(max(1, length))))
                }
                try writer.close()
            }
            catch { copyError = error }
        }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
        try Task.checkCancellation()
        let audio = try AVAudioFile(forReading: temporary, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = audio.processingFormat
        guard format.sampleRate.isFinite, (8000...192000).contains(format.sampleRate),
              (1...2).contains(format.channelCount), audio.length > 0 else {
            throw RecordingImportError.unsupported
        }
        let duration = Double(audio.length) / format.sampleRate
        guard duration.isFinite, duration <= maximumDuration else { throw RecordingImportError.tooLong }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else {
            throw CocoaError(.fileReadTooLarge)
        }
        let frames = audio.length
        while audio.framePosition < frames {
            try Task.checkCancellation()
            try audio.read(into: buffer)
            guard buffer.frameLength > 0, audio.framePosition <= frames else {
                throw CocoaError(.fileReadCorruptFile)
            }
            progress(0.5 + 0.5 * Double(audio.framePosition) / Double(frames))
        }
        try Task.checkCancellation()
        var imported = item
        imported.duration = duration
        imported.channelCount = Int(format.channelCount)
        return imported
    }

    func start() async {
        guard !loading, !importing, !recording, !requestingPermission else { return }
        requestingPermission = true
        requestGeneration += 1
        let generation = requestGeneration
        let granted = await AVAudioApplication.requestRecordPermission()
        guard generation == requestGeneration else { return }
        requestingPermission = false
        guard granted else { error = T("Salli mikrofonin käyttö iPhonen asetuksissa."); return }
        stopPlayback()
        var item = RehearsalRecording(id: UUID(), name: T("Tallenne"), date: Date(), duration: 0,
                                      fileExtension: recordPCM ? "wav" : "m4a")
        do {
            try session.begin(.recording)
            try session.applyInputPreference()
            let audio = AVAudioSession.sharedInstance()
            let settings: [String: Any]
            var durationLimit = Self.maximumDuration
            if recordPCM {
                let rate = audio.sampleRate
                let channels = max(1, min(2, audio.inputNumberOfChannels))
                guard rate.isFinite, (8000...192000).contains(rate) else {
                    throw RecordingImportError.unsupported
                }
                // Leave room for WAV headers even at unusually high USB sample rates.
                durationLimit = min(durationLimit, floor(Double(UInt32.max - 65536) / (rate * Double(channels * 2))))
                settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                            AVNumberOfChannelsKey: channels,
                            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: false]
            } else {
                settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                            AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                            AVEncoderBitRateKey: 128000]
            }
            let newRecorder = try AVAudioRecorder(url: url(item), settings: settings)
            newRecorder.isMeteringEnabled = true
            newRecorder.delegate = self
            guard newRecorder.prepareToRecord(), newRecorder.record(forDuration: durationLimit) else { throw CocoaError(.fileWriteUnknown) }
            do { try session.verifyInputPreference() }
            catch { newRecorder.stop(); throw error }
            channelPeaks = []
            nearClipping = false
            lowSignalTracker.reset()
            lowSignal = false
            item.channelCount = settings[AVNumberOfChannelsKey] as? Int
            inputName = audio.currentRoute.inputs.first?.portName
            current = item; recorder = newRecorder; elapsed = 0; recording = true
            practiceSpans = []; practiceStart = nil; practiceEnd = nil
            updatePracticeSound(active: practiceSoundActive?() == true)
            startElapsedUpdates()
        } catch {
            session.end(.recording)
            try? FileManager.default.removeItem(at: url(item))
            self.error = error.localizedDescription
        }
    }
    func stop() {
        requestGeneration += 1; requestingPermission = false
        timer?.cancel(); timer = nil
        guard let recorder, var item = current else { return }
        let capturedDuration = max(recorder.currentTime, elapsed)
        self.recorder = nil; current = nil; recording = false
        channelPeaks = []; inputName = nil; lowSignal = false
        recorder.stop()
        session.end(.recording)
        // currentTime can reset when a system interruption finishes the recorder.
        // Read the finalized file so a completed recording is never mistaken for an empty one.
        item.duration = (try? AVAudioPlayer(contentsOf: url(item)).duration) ?? capturedDuration
        finishPracticeSpan(at: min(item.duration, practiceEnd ?? item.duration))
        item.practiceSpans = practiceSpans
        elapsed = item.duration
        if item.duration > 0 { recordings.insert(item, at: 0); save() }
        else { try? FileManager.default.removeItem(at: url(item)) }
    }
    func togglePlayback(_ item: RehearsalRecording) {
        if playing == item.id { stopPlayback(); return }
        playRecording(item)
    }
    var playbackPosition: Double { player?.currentTime ?? 0 }
    func seekPlayback(_ item: RehearsalRecording, to seconds: Double) {
        guard playing == item.id, seconds.isFinite, let player else { return }
        player.currentTime = min(player.duration, max(0, seconds))
    }
    func playRecording(_ item: RehearsalRecording, at seconds: Double = 0) {
        guard !recording, !requestingPermission, recordings.contains(where: { $0.id == item.id }),
              seconds.isFinite else { return }
        error = nil
        stopPlayback(); prepareSession?()
        do {
            try session.begin(.playback, userInitiated: true)
            let newPlayer = try AVAudioPlayer(contentsOf: url(item)); newPlayer.delegate = self
            newPlayer.currentTime = min(newPlayer.duration, max(0, seconds))
            guard newPlayer.play() else { throw CocoaError(.fileReadUnknown) }
            player = newPlayer; playing = item.id
        } catch { session.end(.playback); self.error = error.localizedDescription }
    }
    func stopPlayback() { player?.stop(); player = nil; playing = nil; session.end(.playback) }
    func stopAll() { cancelImport(); exportTask?.cancel(); stop(); stopPlayback() }
    func cancelStereoExport() { exportTask?.cancel() }

    func exportStereo(_ item: RehearsalRecording, completion: @escaping (URL) -> Void) {
        guard exportTask == nil else { return }
        let source = url(item)
        exportProgress = 0
        exportTask = Task { [weak self] in
            defer { self?.exportProgress = nil; self?.exportTask = nil }
            let worker = Task.detached(priority: .utility) { [weak self] in
                try Self.writeStereoCopy(source: source) { progress in
                    Task { @MainActor [weak self] in
                        guard self?.exportProgress != nil else { return }
                        self?.exportProgress = progress
                    }
                }
            }
            do {
                let output = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                if Task.isCancelled { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
                else { completion(output) }
            } catch is CancellationError {
            } catch { self?.error = error.localizedDescription }
        }
    }

    nonisolated static func writeStereoCopy(source: URL, progress: (Double) -> Void) throws -> URL {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatInt16, interleaved: false)
        guard input.processingFormat.channelCount == 1, input.length > 0 else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                NSLocalizedDescriptionKey: analysisText("Stereokopio voidaan tehdä vain monoäänitteestä.")
            ])
        }
        guard input.length <= Int64(Int32.max) / 4 else {
            throw CocoaError(.fileWriteOutOfSpace, userInfo: [
                NSLocalizedDescriptionKey: analysisText("Äänite on liian suuri stereovientiin.")
            ])
        }
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("ChoirStereo", isDirectory: true)
        let staleBefore = Date().addingTimeInterval(-86_400)
        for previous in (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            if let date = try? previous.resourceValues(forKeys: [.creationDateKey]).creationDate, date < staleBefore {
                try? FileManager.default.removeItem(at: previous)
            }
        }
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent("Stereo.wav")
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: directory) } }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: input.processingFormat.sampleRate,
                                   channels: 2, interleaved: false)
        guard let format,
              let mono = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 16384),
              let stereo = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384),
              let destination = stereo.int16ChannelData, let samples = mono.int16ChannelData else {
            throw CocoaError(.fileWriteUnknown)
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        var file: AVAudioFile? = try AVAudioFile(forWriting: output, settings: settings,
                                                  commonFormat: .pcmFormatInt16, interleaved: false)
        var lastPercent = -1
        while input.framePosition < input.length {
            try Task.checkCancellation()
            try input.read(into: mono)
            guard mono.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
            stereo.frameLength = mono.frameLength
            for channel in 0..<2 {
                destination[channel].update(from: samples[0], count: Int(mono.frameLength))
            }
            try file?.write(from: stereo)
            let percent = Int(100 * Double(input.framePosition) / Double(input.length))
            if percent != lastPercent { lastPercent = percent; progress(Double(percent) / 100) }
        }
        file = nil
        try Task.checkCancellation()
        complete = true
        return output
    }

    func rename(_ item: RehearsalRecording, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 100, let i = recordings.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = recordings
        updated[i].name = clean
        do { try store.save(updated); recordings = updated }
        catch { self.error = error.localizedDescription }
    }
    func delete(_ item: RehearsalRecording) {
        if playing == item.id { stopPlayback() }
        do { try FileManager.default.removeItem(at: url(item))
            let cache = RecordingAnalysisStore(source: url(item)).cache
            try? FileManager.default.removeItem(at: cache)
            recordings.removeAll { $0.id == item.id }; try persist() }
        catch { self.error = error.localizedDescription }
    }
    private func persist() throws { try store.save(recordings) }
    private func save() { do { try persist() } catch { self.error = error.localizedDescription } }
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            self.stop(); if !flag { self.error = T("Äänitys keskeytyi.") }
        }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            self.stop(); self.error = error?.localizedDescription ?? T("Äänitys keskeytyi.")
        }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stopPlayback(); self.error = error?.localizedDescription ?? T("Äänitys keskeytyi.")
        }
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in guard self?.player === player else { return }; self?.stopPlayback() }
    }
}

private nonisolated enum RecordingImportError: LocalizedError {
    case unsupported, tooLong, tooLarge
    var errorDescription: String? {
        switch self {
        case .unsupported:
            return analysisText("Äänitiedostoa ei tueta. Valitse mono- tai stereoäänite, jonka näytetaajuus on 8–192 kHz.")
        case .tooLarge:
            return analysisText("Tuotavan tiedoston enimmäiskoko on 8 GiB.")
        case .tooLong:
            return analysisText("Tuotava äänite saa kestää enintään 2 tuntia.")
        }
    }
}
