import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var stream: MWDATCamera.Stream?
    private var sessionStateToken: AnyListenerToken?
    private var sessionErrorToken: AnyListenerToken?
    private var deviceSelector: AutoDeviceSelector?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var permissionTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var restartTimes: [Date] = []
    private var userStopped = false
    private let decoder = VideoFrameDecoder()

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            let ns = error as NSError
            let detail = "\(String(describing: error)) | \(error.localizedDescription) | domain=\(ns.domain) code=\(ns.code) | type=\(type(of: error))"
            print("[RayBan] Registration error: \(detail)")
            connectionStatus = .error("Registration failed: \(detail)")
        }
    }

    // MARK: - FrameSource Implementation
    //
    // Flow follows Meta's CameraAccess sample (DAT SDK 1.2):
    //   1. wait for AutoDeviceSelector to report an active device
    //   2. createSession + start, wait for DeviceSessionState.started
    //   3. check/request camera permission
    //   4. session.addCamera(config:) and camera.stream.start()

    func start() throws {
        userStopped = false
        guard !isRunning, deviceSession == nil, startTask == nil else {
            print("[RayBan] start() ignored (already running/starting)")
            return
        }

        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }
        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting stream session...")

        let wearables = Wearables.shared
        let selector = deviceSelector ?? AutoDeviceSelector(wearables: wearables)
        deviceSelector = selector

        if deviceMonitorTask == nil {
            deviceMonitorTask = Task { @MainActor [weak self] in
                for await device in selector.activeDeviceStream() {
                    guard let self else { return }
                    self.hasActiveDevice = device != nil
                    self.glassesName = device != nil ? "Ray-Ban Meta" : "No Device"
                    print("[RayBan] Active device: \(device.map { String(describing: $0) } ?? "none")")
                }
            }
        }

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.startTask = nil }

            if selector.activeDevice == nil {
                print("[RayBan] Waiting up to 30s for glasses to become active...")
                let found = await Self.waitForDevice(selector, timeoutSeconds: 30)
                guard !Task.isCancelled else { return }
                if !found {
                    print("[RayBan] No eligible device after 30s")
                    self.connectionStatus = .error("Glasses not detected. Wear them, open hinges, check Meta AI.")
                    return
                }
            }
            print("[RayBan] Device ready: \(String(describing: selector.activeDevice))")

            let session: DeviceSession
            do {
                session = try wearables.createSession(deviceSelector: selector)
            } catch {
                print("[RayBan] createSession error: \(error)")
                self.connectionStatus = .error("Session error: \(error)")
                return
            }
            self.deviceSession = session

            self.sessionStateToken = session.statePublisher.listen { [weak self] (st: DeviceSessionState) in
                print("[RayBan] DeviceSession state: \(st)")
                Task { @MainActor [weak self] in self?.handleSessionState(st, session: session) }
            }
            self.sessionErrorToken = session.errorPublisher.listen { [weak self] (err: DeviceSessionError) in
                print("[RayBan] DeviceSession error: \(err) | \(err.localizedDescription)")
                Task { @MainActor [weak self] in self?.connectionStatus = .error("Session: \(err.localizedDescription)") }
            }

            do {
                try session.start()
                print("[RayBan] DeviceSession.start() called, state: \(session.state)")
                if session.state == .started { self.handleSessionState(.started, session: session) }
            } catch {
                print("[RayBan] DeviceSession.start error: \(error)")
                self.connectionStatus = .error("Session start failed: \(error)")
                self.teardown()
            }
        }
    }

    private static func waitForDevice(_ selector: AutoDeviceSelector, timeoutSeconds: Double) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await device in selector.activeDeviceStream() where device != nil { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func handleSessionState(_ state: DeviceSessionState, session: DeviceSession) {
        guard let current = deviceSession, current === session else { return }
        switch state {
        case .started:
            beginStreaming(on: session)
        case .stopped:
            print("[RayBan] Session stopped — tearing down")
            teardown()
            connectionStatus = .disconnected
        default:
            break
        }
    }

    private func beginStreaming(on session: DeviceSession) {
        guard camera == nil, permissionTask == nil else { return }
        permissionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.permissionTask = nil }
            let wearables = Wearables.shared
            do {
                var status = try await wearables.checkPermissionStatus(.camera)
                print("[RayBan] Camera permission status: \(status)")
                if status != .granted {
                    print("[RayBan] Requesting camera permission (opens Meta AI)...")
                    status = try await wearables.requestPermission(.camera)
                    print("[RayBan] Permission result: \(status)")
                }
                guard status == .granted else {
                    self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                    return
                }
            } catch {
                print("[RayBan] Permission error: \(error) | \(error.localizedDescription)")
                self.connectionStatus = .error("Camera permission error: \(error.localizedDescription)")
                return
            }

            guard session.state == .started, self.camera == nil else {
                print("[RayBan] Session no longer started (\(session.state)) — skip addCamera")
                return
            }
            // hvc1 (compressed HEVC): far less bandwidth than raw and keeps streaming in background
            let config = StreamConfiguration(videoCodec: .hvc1, resolution: .medium, frameRate: 24)
            do {
                guard let cam = try session.addCamera(config: config) else {
                    print("[RayBan] addCamera returned nil (session state \(session.state))")
                    self.connectionStatus = .error("Could not create camera capability")
                    return
                }
                self.camera = cam
                self.attachStreamListeners(cam.stream)
                self.stream = cam.stream
                cam.stream.start()
                print("[RayBan] Stream.start() called, state: \(cam.stream.state)")
            } catch {
                print("[RayBan] addCamera error: \(error) | \(error.localizedDescription)")
                self.connectionStatus = .error("Camera error: \(error.localizedDescription)")
            }
        }
    }

    private func attachStreamListeners(_ stream: MWDATCamera.Stream) {
        stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Stream state: \(state)")
                switch state {
                case .streaming:
                    self.isRunning = true
                    self.connectionStatus = .connected
                case .stopped:
                    self.isRunning = false
                    self.latestFrame = nil   // never send a stale image to Claude
                    self.scheduleStreamRestart()
                case .waitingForDevice, .starting, .stopping, .paused:
                    self.connectionStatus = .connecting
                @unknown default:
                    break
                }
            }
        }

        frameToken = stream.videoFramePublisher.listen { [weak self, decoder] (videoFrame: VideoFrame) in
            // Decode HEVC off the main thread, then publish on main
            guard let uiImage = decoder.decode(videoFrame.sampleBuffer) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestImage = uiImage
                self.frameCount += 1
                let now = Date()
                if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                    self.lastCaptureTime = now
                    if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                        self.latestFrame = jpegData
                        if self.frameCount < 30 || self.frameCount % 300 == 0 {
                            print("[RayBan] Captured JPEG frame (\(jpegData.count) bytes), frames=\(self.frameCount)")
                        }
                    }
                }
            }
        }

        errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = self.formatError(error)
                print("[RayBan] Stream error: \(error) -> \(msg)")
                self.connectionStatus = .error(msg)
            }
        }
    }

    /// The SDK stops the stream on video errors (1.2+). Re-create the camera on the
    /// still-started session, at most 5 times per minute.
    private func scheduleStreamRestart() {
        guard !userStopped, restartTask == nil, let session = deviceSession, session.state == .started else { return }
        let now = Date()
        restartTimes = restartTimes.filter { now.timeIntervalSince($0) < 60 }
        guard restartTimes.count < 5 else {
            print("[RayBan] Stream stopped too often — not restarting")
            connectionStatus = .error("Glasses video keeps failing. Reconnect from Settings.")
            return
        }
        restartTimes.append(now)
        connectionStatus = .connecting
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            self.restartTask = nil
            guard !self.userStopped, let s = self.deviceSession, s.state == .started else { return }
            print("[RayBan] Restarting stream (attempt \(self.restartTimes.count) in last minute)")
            self.camera?.stop()
            self.camera = nil
            self.stream = nil
            self.stateToken = nil; self.frameToken = nil; self.errorToken = nil
            self.beginStreaming(on: s)
        }
    }

    private func teardown() {
        restartTask?.cancel(); restartTask = nil
        startTask?.cancel(); startTask = nil
        permissionTask?.cancel(); permissionTask = nil
        stream?.stop()
        camera?.stop()
        if let s = deviceSession, s.state != .stopped, s.state != .stopping { s.stop() }
        stateToken = nil
        frameToken = nil
        errorToken = nil
        sessionStateToken = nil
        sessionErrorToken = nil
        stream = nil
        camera = nil
        deviceSession = nil
        isRunning = false
    }

    func stop() {
        userStopped = true
        teardown()
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses not connected over Wi-Fi. Accept the glasses Wi-Fi prompt."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalHot: return "Glasses overheating. Streaming paused."
        case .batteryLow: return "Glasses battery low."
        case .peakPowerLimit: return "Glasses power limit reached."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError, .audioStreamingError: return "Stream failed. Restart app."
        case .photoCaptureFailed: return "Photo capture failed."
        case .localNetworkPermissionDenied: return "Allow Local Network for VisionClaude in iOS Settings."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Unknown glasses error: \(error)"
        }
    }
}
