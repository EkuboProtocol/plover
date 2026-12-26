import SwiftUI
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Fills a recipient field only. Wallet RPC validates the address, network,
/// amount and URI before the separate payment review.
struct ScanButton: View {
    let accept: (String) -> Void
    @ViewState private var camera = false
    @ViewState private var picker = false
    @ViewState private var error: String?
    @ViewState private var reading: Task<Void, Never>?

    var body: some View {
        Menu {
            Button("Scan with camera…", systemImage: "camera") { camera = true }
            Button("Choose QR image…", systemImage: "photo") { picker = true }
        } label: {
            Label("Scan QR code", systemImage: "qrcode.viewfinder")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Scan a Monero payment QR code")
        .disabled(reading != nil)
        .sheet(isPresented: $camera) {
            CameraSheet { result in
                guard camera else { return }
                camera = false
                if let result { accept(result) }
            }
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.png, .jpeg, .heic, .tiff]) { selected in
            do {
                let url = try selected.get()
                reading = Task {
                    let value = await Task.detached(priority: .userInitiated) {
                        try? PaymentQR.readFile(url)
                    }.value
                    guard !Task.isCancelled else { return }
                    reading = nil
                    if let value { accept(value) }
                    else { error = "Choose a local image under 12 MB with exactly one Monero payment QR code." }
                }
            } catch {
                if (error as? CocoaError)?.code != .userCancelled {
                    self.error = "This image could not be opened."
                }
            }
        }
        .alert("Couldn’t read QR code", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .onDisappear {
            reading?.cancel()
            reading = nil
            camera = false
            picker = false
        }
    }
}

enum PaymentQR {
    private enum Failure: Error { case invalid }

    /// Limit both the encoded file size and decoded dimensions. Downsample
    /// before detection, and never follow a URL from the QR code itself.
    static func readFile(_ url: URL) throws -> String {
        guard url.isFileURL else { throw Failure.invalid }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let attributes = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .volumeIsLocalKey, .isUbiquitousItemKey, .fileSizeKey
        ])
        let limit = 12 * 1024 * 1024
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              attributes.volumeIsLocal == true, attributes.isUbiquitousItem != true,
              let size = attributes.fileSize, (1..<limit).contains(size) else { throw Failure.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit), data.count < limit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png, .jpeg, .heic, .tiff].contains(where: { $0.identifier == type }),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height),
              width * height <= 32_000_000 else { throw Failure.invalid }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let detector = detector(),
              let value = read(CIImage(cgImage: image), with: detector) else { throw Failure.invalid }
        return value
    }

    static func detector() -> CIDetector? {
        CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(options: [.cacheIntermediates: false]),
                   options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
    }

    static func read(_ image: CIImage, with detector: CIDetector) -> String? {
        let codes = detector.features(in: image).compactMap { $0 as? CIQRCodeFeature }
        guard codes.count == 1, let raw = codes.first?.messageString,
              raw.utf8.count <= 8192, !raw.isEmpty,
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let address: Substring
        if raw.hasPrefix("monero:") {
            address = raw.dropFirst(7).prefix { $0 != "?" }
        } else {
            address = raw[...]
        }
        let alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8
        guard [95, 106].contains(address.utf8.count),
              address.utf8.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return raw
    }
}

private struct CameraSheet: View {
    let finish: (String?) -> Void
    @ViewState private var preview = false
    @ViewState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Scan a payment code").font(.title2.bold())
            ZStack {
                Color.black
                if preview {
                    CameraPreview { result in
                        guard preview else { return }
                        preview = false
                        if let result { finish(result) }
                        else { issue = "Connect a camera or choose a QR image instead." }
                    }
                } else if let issue {
                    ContentUnavailableView("Camera unavailable", systemImage: "camera.fill",
                                           description: Text(issue))
                        .environment(\.colorScheme, .dark)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 480, height: 300)
            .clipShape(.rect(cornerRadius: 12))
            HStack {
                Text("Show one Monero QR code. Plover never saves frames.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(issue == nil ? "Cancel" : "Close") {
                    preview = false
                    finish(nil)
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .task {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let allowed: Bool
            if status == .notDetermined { allowed = await AVCaptureDevice.requestAccess(for: .video) }
            else { allowed = status == .authorized }
            guard !Task.isCancelled else { return }
            if allowed { preview = true }
            else { issue = "Allow camera access in System Settings under Privacy & Security, or choose a QR image." }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if preview {
                preview = false
                finish(nil)
            }
        }
        .onDisappear { preview = false }
    }
}

private struct CameraPreview: NSViewRepresentable {
    let finish: @MainActor (String?) -> Void

    func makeCoordinator() -> Reader { Reader() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let reader = context.coordinator
        let layer = AVCaptureVideoPreviewLayer(session: reader.session)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        reader.finish = finish
        reader.start()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Reader) {
        coordinator.finish = nil
        coordinator.stop()
        nsView.layer = nil
    }

    /// Session calls and frame detection share a single serial queue. Late
    /// frames are dropped and no samples are retained after the callback.
    final class Reader: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        let session = AVCaptureSession()
        @MainActor var finish: ((String?) -> Void)?
        private let queue = DispatchQueue(label: "plover.qr.camera", qos: .userInitiated)
        private var detector: CIDetector?
        private var lastFrame: TimeInterval = 0
        private var finished = false

        func start() {
            queue.async { [self] in
                let output = AVCaptureVideoDataOutput()
                guard let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      session.canAddInput(input), let detector = PaymentQR.detector()
                else { complete(nil); return }
                self.detector = detector
                session.addInput(input)
                if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                else if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
                else { complete(nil); return }
                output.alwaysDiscardsLateVideoFrames = true
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                guard session.canAddOutput(output) else { complete(nil); return }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: queue)
                session.startRunning()
                if !session.isRunning { complete(nil) }
            }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer,
                           from connection: AVCaptureConnection) {
            guard !finished, let detector else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastFrame >= 0.2, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
            lastFrame = now
            if let value = PaymentQR.read(CIImage(cvPixelBuffer: pixels), with: detector) {
                complete(value)
            }
        }

        private func complete(_ value: String?) {
            guard !finished else { return }
            finished = true
            stop()
            DispatchQueue.main.async { [weak self] in self?.finish?(value) }
        }

        func stop() {
            queue.async { [self] in
                finished = true
                if session.isRunning { session.stopRunning() }
                for output in session.outputs { session.removeOutput(output) }
                for input in session.inputs { session.removeInput(input) }
                detector = nil
            }
        }
    }
}
