import AVFoundation
import SwiftUI
import Vision

/// One camera frame reduced to mouth and jaw shape, in units of the distance between the eyes,
/// measured along the face's own axes so distance to the camera and head tilt cancel out.
struct LipSample: Codable {
    let timestamp: Double
    let values: [Double]

    static let names = ["Lip height", "Lip width", "Opening", "Inner width", "Jaw drop", "Roundness"]
    static let scale: [Double] = [0.05, 0.05, 0.05, 0.05, 0.05, 0.10]
    static let emphasis: [Double] = [1.5, 1, 1.5, 1, 1.2, 1]
    static let opening = 2
    static let jaw = 4

    /// Computes the six features from Vision landmarks, or nil if a region is missing.
    static func features(_ face: VNFaceObservation, imageSize: CGSize) -> [Double]? {
        guard let landmarks = face.landmarks, let outer = landmarks.outerLips, let inner = landmarks.innerLips,
              let leftEye = landmarks.leftPupil ?? landmarks.leftEye,
              let rightEye = landmarks.rightPupil ?? landmarks.rightEye else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D) -> [CGPoint] { region.pointsInImage(imageSize: imageSize) }
        func centroid(_ points: [CGPoint]) -> CGPoint {
            let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            return CGPoint(x: sum.x / CGFloat(max(1, points.count)), y: sum.y / CGFloat(max(1, points.count)))
        }
        let left = centroid(points(leftEye))
        let right = centroid(points(rightEye))
        let dx = right.x - left.x
        let dy = right.y - left.y
        let eyeDistance = hypot(dx, dy)
        guard eyeDistance > 8 else { return nil }
        let middle = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
        let cosine = dx / eyeDistance
        let sine = dy / eyeDistance
        // Rotate into face coordinates: x along the eye line, y perpendicular, scaled by eye distance.
        func local(_ point: CGPoint) -> CGPoint {
            let x = point.x - middle.x
            let y = point.y - middle.y
            return CGPoint(x: (x * cosine + y * sine) / eyeDistance, y: (-x * sine + y * cosine) / eyeDistance)
        }
        func extent(_ points: [CGPoint]) -> (width: Double, height: Double) {
            let xs = points.map { Double($0.x) }
            let ys = points.map { Double($0.y) }
            return ((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))
        }
        let outerShape = extent(points(outer).map(local))
        let innerShape = extent(points(inner).map(local))
        // The chin is the face-contour point farthest below the eye line.
        let jaw = landmarks.faceContour.map { points($0).map { abs(Double(local($0).y)) }.max() ?? 0 } ?? 0
        let values = [outerShape.height, outerShape.width, innerShape.height, innerShape.width, jaw,
                      outerShape.height / max(0.05, outerShape.width)]
        return values.allSatisfy(\.isFinite) ? values : nil
    }
}

extension Trace {
    init?(lips raw: [LipSample], trim: Bool = true) {
        let samples = trim ? MouthActivity.trimmed(raw) : raw
        self.init(times: samples.map(\.timestamp), rows: samples.map(\.values), scale: LipSample.scale,
                  emphasis: LipSample.emphasis, maxGap: 0.4)
    }
}

enum CameraState: Equatable {
    case off
    case awaitingPermission
    case permissionDenied
    case unavailable
    case noFace
    case tracking(Double)

    var rate: Double? {
        if case let .tracking(rate) = self { return rate }
        return nil
    }

    var title: String {
        switch self {
        case .off: return "Camera starting…"
        case .awaitingPermission: return "Allow camera access"
        case .permissionDenied: return "Camera permission is off"
        case .unavailable: return "No camera found"
        case .noFace: return "Camera on · no face found"
        case let .tracking(rate): return String(format: "Lips tracked · %.0f fps", rate)
        }
    }

    var detail: String {
        switch self {
        case .off: return "Opening the camera."
        case .awaitingPermission: return "Click Allow in the macOS camera prompt. It may be behind this window."
        case .permissionDenied: return "Allow Silent Dictation in System Settings → Privacy & Security → Camera. Motion-only recognition still works."
        case .unavailable: return "Motion-only recognition still works."
        case .noFace: return "Face the camera with your mouth in view and good light."
        case .tracking: return "Mouth and jaw shape join the AirPods motion."
        }
    }
}

/// Camera capture and Vision face landmarks. Callbacks run on the main queue, like MotionFeed.
final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let displaySeconds: Double = 3

    let captureSession = AVCaptureSession()
    private let queue = DispatchQueue(label: "silent-dictation.camera", qos: .userInitiated)
    private let request = VNDetectFaceLandmarksRequest()
    private var configured = false
    private var timer: Timer?
    private var recentSamples: [LipSample] = []
    private var lastArrival: TimeInterval?
    private var lastFrameTime = -Double.infinity // Only touched on `queue`.
    private(set) var state: CameraState = .off
    var onState: ((CameraState) -> Void)?
    var onSample: ((LipSample) -> Void)?

    func start() {
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.check() }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configureAndRun()
        case .notDetermined:
            publish(.awaitingPermission)
            AVCaptureDevice.requestAccess(for: .video) { allowed in
                DispatchQueue.main.async { allowed ? self.configureAndRun() : self.publish(.permissionDenied) }
            }
        default: publish(.permissionDenied)
        }
    }

    func displaySamples() -> [LipSample] {
        guard let lastArrival, ProcessInfo.processInfo.systemUptime - lastArrival < 0.75 else { return [] }
        return recentSamples
    }

    private func configureAndRun() {
        guard !configured else { return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            publish(.unavailable)
            return
        }
        captureSession.beginConfiguration()
        if captureSession.canSetSessionPreset(.vga640x480) { captureSession.sessionPreset = .vga640x480 }
        if captureSession.canAddInput(input) { captureSession.addInput(input) }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.setSampleBufferDelegate(self, queue: queue)
        if captureSession.canAddOutput(output) { captureSession.addOutput(output) }
        captureSession.commitConfiguration()
        configured = true
        publish(.noFace)
        let session = captureSession
        queue.async { session.startRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard time.isFinite, time > lastFrameTime else { return }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let face = request.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        guard let values = LipSample.features(face, imageSize: size) else { return }
        lastFrameTime = time
        let sample = LipSample(timestamp: time, values: values)
        DispatchQueue.main.async { [weak self] in self?.receive(sample) }
    }

    private func receive(_ sample: LipSample) {
        let now = ProcessInfo.processInfo.systemUptime
        if let lastArrival, now - lastArrival >= 1 { recentSamples.removeAll(keepingCapacity: true) }
        lastArrival = now
        recentSamples.append(sample)
        let cutoff = sample.timestamp - Self.displaySeconds
        if let first = recentSamples.firstIndex(where: { $0.timestamp >= cutoff }), first > 0 {
            recentSamples.removeFirst(first)
        }
        onSample?(sample)
    }

    private func check() {
        guard configured else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastArrival, now - lastArrival < 0.6, let last = recentSamples.last,
           let index = recentSamples.firstIndex(where: { last.timestamp - $0.timestamp <= 1.5 }),
           last.timestamp - recentSamples[index].timestamp >= 0.3 {
            let rate = Double(recentSamples.count - 1 - index) / (last.timestamp - recentSamples[index].timestamp)
            publish(.tracking(rate.rounded()))
        } else {
            publish(.noFace)
        }
    }

    private func publish(_ current: CameraState) {
        guard current != state else { return }
        state = current
        onState?(current)
    }

    deinit {
        timer?.invalidate()
        captureSession.stopRunning()
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = CALayer()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(preview)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Camera preview plus a live trace of mouth opening and jaw drop, shown above the motion plots.
@MainActor
struct CameraPanel: View {
    let state: CameraState
    let session: AVCaptureSession
    let samples: () -> [LipSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Camera").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(state.title).font(.caption)
                .foregroundStyle(state.rate == nil ? Color.orange : Color.mint)
                .help(state.detail)
            if state == .awaitingPermission {
                Text(state.detail).font(.caption).foregroundStyle(.secondary)
            } else if state != .permissionDenied && state != .unavailable {
                CameraPreview(session: session)
                    .frame(height: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Camera preview")
                TimelineView(.periodic(from: Date(), by: 1.0 / 20)) { _ in
                    LipPlot(samples: samples())
                }
                .frame(height: 54)
            } else {
                Text(state.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(15)
        .frame(width: 230)
        .background(.white.opacity(0.025))
    }
}

private struct LipPlot: View {
    let samples: [LipSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 9) {
                Label("Opening", systemImage: "circle.fill").foregroundStyle(.mint)
                Label("Jaw", systemImage: "circle.fill").foregroundStyle(.orange)
            }
            .font(.caption2).labelStyle(.titleOnly)
            GeometryReader { geometry in
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.04))
                    line(LipSample.opening, in: geometry.size).stroke(.mint, lineWidth: 1.5)
                    line(LipSample.jaw, in: geometry.size).stroke(.orange, lineWidth: 1.5)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func line(_ channel: Int, in size: CGSize) -> Path {
        Path { path in
            guard let last = samples.last, samples.count > 1 else { return }
            let values = samples.map { $0.values[channel] }
            let mean = values.reduce(0, +) / Double(values.count)
            let range = max(0.04, values.map { abs($0 - mean) }.max() ?? 0)
            for (index, sample) in samples.enumerated() {
                let x = size.width * (1 - (last.timestamp - sample.timestamp) / CameraFeed.displaySeconds)
                let y = size.height / 2 - (sample.values[channel] - mean) / range * size.height * 0.42
                let point = CGPoint(x: x, y: y)
                index == 0 ? path.move(to: point) : path.addLine(to: point)
            }
        }
    }
}
