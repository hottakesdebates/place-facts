import Foundation
import UIKit
import MWDATCore
import MWDATCamera
import MWDATInputs

/// What one attempt to take a photo through the glasses produced.
struct CaptureOutcome {
    /// The still photo from the glasses (JPEG), when `capturePhoto` delivered one.
    var photo: Data?
    /// A video frame (JPEG), kept as a fallback when no still photo arrived.
    var frame: Data?
    var framesSeen = 0
    var secondsToSession: Double?
    var secondsToStreaming: Double?
    var secondsToPhoto: Double?
    /// Where it stopped, when it failed: registration, device, session, permission, camera, stream or photo.
    var failureStage: String?
    var detail: String?
}

/// The connection to the glasses through Meta's Device Access Toolkit:
/// registration, camera permission, and taking one photo with a time limit on every step.
@MainActor
final class GlassesLink: ObservableObject {
    @Published private(set) var registration = "unknown"
    @Published private(set) var isRegistered = false
    @Published private(set) var deviceName: String?
    @Published private(set) var cameraPermission = "not checked"
    @Published private(set) var cameraGranted = false
    @Published private(set) var sessionText = "none"
    @Published private(set) var streamText = "none"
    @Published private(set) var busy = false
    @Published var lastError: String?
    /// Whether the glasses are sending taps, in words for the Setup screen.
    @Published private(set) var tapState = "off"
    @Published private(set) var tapsHeard = 0

    /// A double tap on the side of the glasses, during an open session.
    var onDoubleTap: (() -> Void)?
    /// A single tap. The glasses pause the session, and this class resumes it.
    var onSingleTap: (() -> Void)?

    private let inputTokens = ListenerTokenBag()
    private var inputTask: Task<Void, Never>?
    private var attachTask: Task<Void, Never>?
    private var inputsAdded = false
    private var sessionPaused = false
    private var ending = false

    private var selector: AutoDeviceSelector?
    private var session: DeviceSession?
    private var camera: Camera?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private var monitorTasks: [Task<Void, Never>] = []

    /// Raised for each new session, so callbacks from an old session are ignored.
    private var sessionGeneration = 0
    private var sessionStarted = false
    private var sessionStopped = true
    private var streamStreaming = false
    private var photoData: Data?
    private var latestFrame: UIImage?
    private var frameCount = 0
    private var problems: [String] = []

    // MARK: - Setup

    /// Call once after `Wearables.configure()`.
    func startMonitoring() {
        guard monitorTasks.isEmpty else { return }
        let wearables = Wearables.shared
        applyRegistration(wearables.registrationState)

        monitorTasks.append(Task { @MainActor [weak self] in
            for await state in wearables.registrationStateStream() {
                self?.applyRegistration(state)
            }
        })

        let selector = AutoDeviceSelector(wearables: wearables)
        self.selector = selector
        monitorTasks.append(Task { @MainActor [weak self] in
            for await device in selector.activeDeviceStream() {
                guard let self else { return }
                if let id = device {
                    self.deviceName = Wearables.shared.deviceForIdentifier(id)?.nameOrId() ?? "glasses"
                } else {
                    self.deviceName = nil
                }
            }
        })
    }

    private func applyRegistration(_ state: RegistrationState) {
        switch state {
        case .registered:
            registration = "registered"
            isRegistered = true
        case .registering:
            registration = "registering"
            isRegistered = false
        case .available:
            registration = "not registered"
            isRegistered = false
        case .unavailable:
            registration = "unavailable"
            isRegistered = false
        @unknown default:
            registration = "unknown"
            isRegistered = false
        }
    }

    /// Opens the Meta AI app so you can approve this app.
    func register() async {
        do {
            try await Wearables.shared.startRegistration()
        } catch {
            lastError = "Registration: \(error.localizedDescription)"
        }
    }

    func handleCallback(_ url: URL) async {
        do {
            _ = try await Wearables.shared.handleUrl(url)
        } catch {
            lastError = "Meta AI callback: \(error)"
        }
    }

    func refreshCameraPermission() async {
        do {
            let status = try await Wearables.shared.checkPermissionStatus(.camera)
            cameraGranted = (status == .granted)
            cameraPermission = cameraGranted ? "granted" : String(describing: status)
        } catch {
            cameraGranted = false
            cameraPermission = "unknown (\(error.localizedDescription))"
        }
    }

    /// Opens the Meta AI app to ask for the camera. Choose "Allow always" so it works while the phone is locked.
    func requestCameraPermission() async {
        do {
            let status = try await Wearables.shared.requestPermission(.camera)
            cameraGranted = (status == .granted)
            cameraPermission = cameraGranted ? "granted" : String(describing: status)
        } catch {
            lastError = "Camera permission: \(error.localizedDescription)"
        }
    }

    // MARK: - Open session (needed for taps)

    var sessionOpen: Bool { session != nil && !sessionStopped }

    /// Opens a session and keeps it open, so the glasses can send taps.
    func openSession() async -> Bool {
        if sessionOpen { return sessionStarted }
        guard !busy, isRegistered, let selector else { return false }
        busy = true
        defer { busy = false }
        guard await waitUntil(10, { self.deviceName != nil }) else {
            lastError = "No glasses found (are they on, unfolded and connected?)"
            return false
        }
        problems.removeAll()
        do {
            try startSession(with: selector)
        } catch {
            lastError = "Glasses session: \(error.localizedDescription)"
            await endSession()
            return false
        }
        guard await waitUntil(25, { self.sessionStarted }) else {
            lastError = join("The glasses session did not start (state: \(sessionText))")
            await endSession()
            return false
        }
        lastError = nil
        return true
    }

    /// Asks the glasses for taps. They stop after a pause, a photo, or taking the glasses off, so this runs again then.
    private func attachInputs(after seconds: Double) {
        attachTask?.cancel()
        attachTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.ending, self.sessionStarted, let session = self.session else { return }
            self.dropInputs()
            do {
                guard let inputs = try session.addInputs() else {
                    self.tapState = "not offered by the glasses"
                    return
                }
                self.inputsAdded = true
                self.tapState = "starting"
                self.listen(to: inputs)
            } catch {
                self.tapState = "failed: \(error)"
            }
        }
    }

    private func listen(to inputs: Inputs) {
        inputs.statePublisher.listen { [weak self] (state: InputsState) in
            let text = String(describing: state)
            let stopped: Bool
            if case .inactive = state { stopped = true } else { stopped = false }
            Task { @MainActor [weak self] in
                guard let self, self.inputsAdded else { return }
                let wasOn = self.tapState == "active"
                self.tapState = text
                if stopped && wasOn { self.attachInputs(after: 2) }
            }
        }.store(in: inputTokens)

        inputs.errorPublisher.listen { [weak self] (error: InputsError) in
            let text = "\(error)"
            Task { @MainActor [weak self] in self?.tapState = "problem: \(text)" }
        }.store(in: inputTokens)

        let events = inputs.events
        inputTask = Task { @MainActor [weak self] in
            for await event in events {
                guard case .select = event else { continue }
                self?.tapsHeard += 1
                self?.onDoubleTap?()
            }
        }
    }

    private func dropInputs() {
        inputTask?.cancel()
        inputTask = nil
        inputTokens.clear()
        if inputsAdded { try? session?.removeInputs() }
        inputsAdded = false
        tapState = "off"
    }

    // MARK: - One photo

    /// Takes one photo: glasses session, camera stream, still capture, then everything off again.
    /// Every step has a time limit, so a hang is reported as a failure at that step.
    func captureOnce(keepSessionOpen: Bool) async -> CaptureOutcome {
        var out = CaptureOutcome()
        guard !busy else {
            out.failureStage = "busy"
            out.detail = "Another capture was still running"
            return out
        }
        busy = true
        defer { busy = false }

        let t0 = Date()
        problems.removeAll()
        photoData = nil
        latestFrame = nil
        frameCount = 0
        streamStreaming = false
        streamText = "none"

        guard isRegistered else {
            out.failureStage = "registration"
            out.detail = "This app is not registered with Meta AI"
            return out
        }
        guard let selector else {
            out.failureStage = "device"
            out.detail = "Glasses monitoring has not started"
            return out
        }

        // 1. Glasses reachable?
        let haveDevice = await waitUntil(15) { self.deviceName != nil }
        guard haveDevice else {
            out.failureStage = "device"
            out.detail = "No glasses found (are they on, unfolded and connected?)"
            return out
        }

        // 2. Session with the glasses
        if session == nil || sessionStopped {
            do {
                try startSession(with: selector)
            } catch {
                out.failureStage = "session"
                out.detail = "Could not start: \(error.localizedDescription)"
                await endSession()
                return out
            }
        }
        if sessionPaused { session?.resume() }
        let started = await waitUntil(25) { self.sessionStarted }
        guard started, let session else {
            out.failureStage = "session"
            out.detail = join("Session did not start within 25 s (state: \(sessionText))")
            await endSession()
            return out
        }
        out.secondsToSession = Date().timeIntervalSince(t0)

        // 3. Camera permission (it can only be asked for with the app on screen)
        await refreshCameraPermission()
        guard cameraGranted else {
            out.failureStage = "permission"
            out.detail = "Camera permission is \(cameraPermission)"
            await endSession()
            return out
        }

        // 4. Camera stream
        let stream: MWDATCamera.Stream
        do {
            let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
            guard let newCamera = try session.addCamera(config: config) else {
                out.failureStage = "camera"
                out.detail = join("The glasses did not provide a camera")
                await endSession()
                return out
            }
            camera = newCamera
            stream = newCamera.stream
        } catch {
            out.failureStage = "camera"
            out.detail = join("addCamera failed: \(error.localizedDescription)")
            await endSession()
            return out
        }
        listen(to: stream)
        stream.start()

        let streaming = await waitUntil(25) { self.streamStreaming }
        guard streaming else {
            out.failureStage = "stream"
            out.framesSeen = frameCount
            out.detail = join("Camera did not start streaming within 25 s (state: \(streamText))")
            stopCamera()
            await endSession()
            return out
        }
        out.secondsToStreaming = Date().timeIntervalSince(t0)

        // 5. The still photo. Let the first video frames arrive, then ask.
        _ = await waitUntil(3) { self.frameCount > 0 }
        let accepted = stream.capturePhoto(format: .jpeg)
        if accepted {
            _ = await waitUntil(15) { self.photoData != nil }
        }
        out.photo = photoData
        out.framesSeen = frameCount
        if out.photo != nil {
            out.secondsToPhoto = Date().timeIntervalSince(t0)
        } else {
            out.frame = latestFrame?.jpegData(compressionQuality: 0.8)
            let why = accepted ? "The photo did not arrive within 15 s" : "The glasses refused the photo request"
            if out.frame == nil {
                out.failureStage = "photo"
                out.detail = join("\(why), and no video frame arrived either")
            } else {
                out.detail = join("\(why); kept a video frame instead")
            }
        }

        // 6. Everything off again
        stopCamera()
        if keepSessionOpen {
            attachInputs(after: 0.5)
        } else {
            await endSession()
        }
        if out.detail == nil, !problems.isEmpty {
            out.detail = problems.joined(separator: "; ")
        }
        return out
    }

    /// Stops the camera and the session. Used when the test ends.
    func shutDown() async {
        stopCamera()
        await endSession()
    }

    // MARK: - Session and stream plumbing

    private func startSession(with selector: AutoDeviceSelector) throws {
        sessionTokens.clear()
        sessionGeneration += 1
        let generation = sessionGeneration
        sessionStarted = false
        sessionStopped = false
        sessionText = "creating"

        let newSession = try Wearables.shared.createSession(deviceSelector: selector)
        session = newSession

        newSession.statePublisher.listen { [weak self] (state: DeviceSessionState) in
            let text = String(describing: state)
            let isStarted: Bool
            if case .started = state { isStarted = true } else { isStarted = false }
            let isStopped: Bool
            if case .stopped = state { isStopped = true } else { isStopped = false }
            let isPaused: Bool
            if case .paused = state { isPaused = true } else { isPaused = false }
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.sessionText = text
                let justStarted = isStarted && !self.sessionStarted
                let justPaused = isPaused && !self.sessionPaused
                self.sessionStarted = isStarted
                self.sessionPaused = isPaused
                if justStarted { self.attachInputs(after: 0.5) }
                if justPaused {
                    self.onSingleTap?()
                    self.resumeSoon()
                }
                if isStopped {
                    self.dropInputs()
                    self.sessionStopped = true
                    self.session = nil
                    self.camera = nil
                    self.streamStreaming = false
                }
            }
        }.store(in: sessionTokens)

        newSession.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
            let text = error.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.problems.append("session error: \(text)")
            }
        }.store(in: sessionTokens)

        try newSession.start()
    }

    /// A single tap pauses the session. Bring it back, so double taps keep working.
    private func resumeSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, self.sessionPaused, !self.ending else { return }
            self.session?.resume()
        }
    }

    private func listen(to stream: MWDATCamera.Stream) {
        streamTokens.clear()

        stream.statePublisher.listen { [weak self] (state: StreamState) in
            let text = String(describing: state)
            let isStreaming: Bool
            if case .streaming = state { isStreaming = true } else { isStreaming = false }
            Task { @MainActor [weak self] in
                self?.streamText = text
                self?.streamStreaming = isStreaming
            }
        }.store(in: streamTokens)

        stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
            guard let image = frame.makeUIImage() else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestFrame = image
                self.frameCount += 1
            }
        }.store(in: streamTokens)

        stream.photoDataPublisher.listen { [weak self] photo in
            let data = photo.data
            Task { @MainActor [weak self] in
                self?.photoData = data
            }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] (error: StreamError) in
            let text = error.localizedDescription
            Task { @MainActor [weak self] in
                self?.problems.append("camera error: \(text)")
            }
        }.store(in: streamTokens)
    }

    private func stopCamera() {
        streamTokens.clear()
        camera?.stop()
        camera = nil
        streamStreaming = false
    }

    private func endSession() async {
        ending = true
        defer { ending = false }
        attachTask?.cancel()
        dropInputs()
        sessionPaused = false
        guard let current = session else {
            sessionTokens.clear()
            return
        }
        current.stop()
        _ = await waitUntil(5) { self.sessionStopped }
        sessionTokens.clear()
        session = nil
        sessionStarted = false
        sessionStopped = true
        sessionText = "none"
    }

    /// Adds whatever errors the glasses reported during this capture to a message.
    private func join(_ message: String) -> String {
        problems.isEmpty ? message : message + " [" + problems.joined(separator: "; ") + "]"
    }

    /// Checks a condition ten times a second until it holds or the time runs out.
    private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }
}
