import SwiftUI
import AVFoundation
import AVKit
import Photos

// MARK: - Capture Mode
enum CaptureMode: String, CaseIterable, Identifiable {
    case photo = "PHOTO"
    case video = "VIDEO"
    var id: String { rawValue }
}

// MARK: - ViewModel
final class CameraViewModel: NSObject, ObservableObject {
    // Session + IO
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "camera.session.queue")
    private var videoDeviceInput: AVCaptureDeviceInput?
    private var audioDeviceInput: AVCaptureDeviceInput?
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var isConfigured = false

    // UI State
    @Published var mode: CaptureMode = .photo
    @Published var isRecording = false
    @Published var recordingSeconds: Int = 0
    private var recordingTimer: Timer?

    // Zoom
    @Published var zoomFactor: CGFloat = 1.0
    @Published var maxZoom: CGFloat = 10.0

    // Gallery / Last media
    @Published var lastThumbnail: UIImage?
    @Published var lastMediaURL: URL?
    @Published var lastMediaIsVideo: Bool = false

    // Storage
    private lazy var mediaFolder: URL = {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Media", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    override init() {
        super.init()
        checkPermissionsAndConfigure()
    }

    // MARK: Permissions + Audio
    private func checkPermissionsAndConfigure() {
        let group = DispatchGroup()
        var videoOK = false, audioOK = false

        group.enter()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: videoOK = true; group.leave()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in videoOK = ok; group.leave() }
        default: group.leave()
        }

        group.enter()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: audioOK = true; group.leave()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in audioOK = ok; group.leave() }
        default: group.leave()
        }

        group.notify(queue: .main) {
            self.configureAudioSession()
            self.configureSession(addAudio: audioOK)
        }
    }

    private func configureAudioSession() {
        do {
            let av = AVAudioSession.sharedInstance()
            try av.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
            try av.setActive(true)
        } catch { print("Audio session error:", error) }
    }

    // MARK: Session config
    private func configureSession(addAudio: Bool) {
        guard !isConfigured else { startSession(); return }

        sessionQueue.async {
            self.session.beginConfiguration()
            self.session.sessionPreset = .hd1920x1080

            // Video input
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let vInput = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(vInput) else {
                print("Cannot add video input")
                self.session.commitConfiguration()
                return
            }
            self.session.addInput(vInput)
            self.videoDeviceInput = vInput
            self.maxZoom = min(15.0, device.activeFormat.videoMaxZoomFactor)

            // Photo output
            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
                self.photoOutput.isHighResolutionCaptureEnabled = true
            }

            // Movie output
            if self.session.canAddOutput(self.movieOutput) {
                self.session.addOutput(self.movieOutput)
                self.movieOutput.movieFragmentInterval = .invalid
                if let conn = self.movieOutput.connection(with: .video) {
                    conn.videoOrientation = .portrait
                    if conn.isVideoStabilizationSupported {
                        conn.preferredVideoStabilizationMode = .cinematic
                    }
                }
            }

            // Audio input
            if addAudio,
               let aDev = AVCaptureDevice.default(for: .audio),
               let aInput = try? AVCaptureDeviceInput(device: aDev),
               self.session.canAddInput(aInput) {
                self.session.addInput(aInput)
                self.audioDeviceInput = aInput
            }

            self.session.commitConfiguration()
            self.isConfigured = true
            self.startSession()
        }
    }

    // MARK: Session control
    func startSession() {
        sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
    }
    func stopSession() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    // MARK: Zoom
    func setZoom(_ factor: CGFloat) {
        guard let device = videoDeviceInput?.device else { return }
        let clamped = min(max(factor, 1.0), maxZoom)
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.zoomFactor = clamped }
            } catch { print("Zoom error:", error) }
        }
    }

    // MARK: Switch camera
    func switchCamera() {
        sessionQueue.async {
            guard let current = self.videoDeviceInput else { return }
            let target: AVCaptureDevice.Position = (current.device.position == .back) ? .front : .back
            guard let newDev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: target),
                  let newInput = try? AVCaptureDeviceInput(device: newDev) else { return }

            self.session.beginConfiguration()
            self.session.removeInput(current)
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoDeviceInput = newInput
            } else { self.session.addInput(current) }
            if let conn = self.movieOutput.connection(with: .video) {
                conn.videoOrientation = .portrait
                if conn.isVideoStabilizationSupported {
                    conn.preferredVideoStabilizationMode = .cinematic
                }
            }
            self.session.commitConfiguration()

            DispatchQueue.main.async {
                self.maxZoom = min(15.0, newDev.activeFormat.videoMaxZoomFactor)
                self.setZoom(1.0)
            }
        }
    }

    // MARK: Photo
    func capturePhoto() {
        photoOutput.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
    }

    // MARK: Video
    func startStopRecording() {
        if isRecording {
            movieOutput.stopRecording()
            return // state flips in delegate
        }
        // ensure connection each time
        if let conn = movieOutput.connection(with: .video) {
            if conn.isVideoOrientationSupported { conn.videoOrientation = .portrait }
            if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .cinematic }
        }
        // add audio on-demand if available
        if audioDeviceInput == nil,
           let aDev = AVCaptureDevice.default(for: .audio),
           let aInput = try? AVCaptureDeviceInput(device: aDev),
           session.canAddInput(aInput) {
            session.beginConfiguration(); session.addInput(aInput); session.commitConfiguration()
            audioDeviceInput = aInput
        }

        let url = mediaFolder.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        movieOutput.startRecording(to: url, recordingDelegate: self)
    }

    // MARK: Display magnification (UI mapping up to 1000x)
    func displayMagnification(maxDisplay: CGFloat = 1000) -> Int {
        guard maxZoom > 1 else { return Int(zoomFactor.rounded()) }
        let t = (zoomFactor - 1) / (maxZoom - 1) // 0...1
        let mag = 1 + t * (maxDisplay - 1)
        return max(1, Int(mag.rounded()))
    }

    // MARK: Timers
    private func startTimer() {
        recordingSeconds = 0
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            self.recordingSeconds += 1
        }
        RunLoop.main.add(recordingTimer!, forMode: .common)
    }
    private func stopTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    // MARK: - Helpers
    private func makeVideoThumbnail(url: URL) -> UIImage? {
        let asset = AVAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceAfter = .zero
        gen.requestedTimeToleranceBefore = .zero
        let time = CMTime(seconds: 0.2, preferredTimescale: 600)
        do {
            let cg = try gen.copyCGImage(at: time, actualTime: nil)
            return UIImage(cgImage: cg)
        } catch {
            print("Thumbnail error:", error)
            return nil
        }
    }
}

// MARK: - Delegates
extension CameraViewModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard let data = photo.fileDataRepresentation() else { return }
        let url = mediaFolder.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
        try? data.write(to: url)

        if let img = UIImage(data: data) {
            DispatchQueue.main.async {
                self.lastThumbnail = img
                self.lastMediaURL = url
                self.lastMediaIsVideo = false
            }
        }

        // To also save to Photos:
        // PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: UIImage(data: data)!) }
    }
}

extension CameraViewModel: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput,
                    didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        DispatchQueue.main.async { self.isRecording = true; self.startTimer() }
    }

    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        DispatchQueue.main.async {
            self.isRecording = false
            self.stopTimer()
        }
        if let error = error {
            print("Video save error:", error)
        } else {
            // create thumbnail and update gallery
            let thumb = makeVideoThumbnail(url: outputFileURL)
            DispatchQueue.main.async {
                self.lastThumbnail = thumb ?? self.lastThumbnail
                self.lastMediaURL = outputFileURL
                self.lastMediaIsVideo = true
            }
        }
        // To also save to Photos:
        // PHPhotoLibrary.shared().performChanges {
        //     PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
        // }
    }
}

// MARK: - Preview Layer
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = UIScreen.main.bounds
        v.layer.addSublayer(layer)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

// MARK: - Custom Mode Toggle (replaces Picker)
struct ModeToggle: View {
    @Binding var mode: CaptureMode

    var body: some View {
        HStack(spacing: 10) {
            modeButton(title: "VIDEO", target: .video)
            modeButton(title: "PHOTO", target: .photo)
        }
        .padding(6)
        .background(.black.opacity(0.45))
        .clipShape(Capsule())
    }

    private func modeButton(title: String, target: CaptureMode) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                mode = target
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            }
        } label: {
            Text(title)
                .font(.headline)
                .padding(.vertical, 6)
                .padding(.horizontal, 16)
                .background(mode == target ? Color.yellow.opacity(0.9) : Color.clear)
                .foregroundColor(mode == target ? .black : .white)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }
}

// MARK: - Media Preview
struct MediaPreview: View {
    let isVideo: Bool
    let image: UIImage?
    let url: URL?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isVideo, let url {
                VideoPlayerView(url: url)
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding()
            } else {
                Text("No media").foregroundColor(.white)
            }
        }
    }
}

struct VideoPlayerView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = AVPlayer(url: url)
        vc.player?.play()
        return vc
    }
    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {}
}

// MARK: - Main View
struct ContentView: View {
    @StateObject private var vm = CameraViewModel()
    @State private var lastScale: CGFloat = 1.0
    @State private var showPreview = false

    // how far below the top to place logo + magnification
    private let topRightPadding: CGFloat = 64

    var body: some View {
        ZStack {
            // Live preview with pinch zoom
            CameraPreview(session: vm.session)
                .ignoresSafeArea()
                .gesture(MagnificationGesture()
                    .onChanged { scale in
                        let delta = scale / lastScale
                        lastScale = scale
                        vm.setZoom(vm.zoomFactor * delta)
                    }
                    .onEnded { _ in lastScale = 1.0 }
                )

            // TOP-RIGHT: logo + magnification (safely below Dynamic Island)
            VStack {
                HStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Text(vm.isRecording
                             ? timeString(vm.recordingSeconds)
                             : "\(vm.displayMagnification())x")
                            .font(.headline)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.45))
                            .clipShape(Capsule())

                        if let ui = UIImage(named: "uhandyLogo") {
                            Image(uiImage: ui)
                                .resizable().scaledToFit()
                                .frame(width: 34, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        } else {
                            Circle().fill(.white.opacity(0.2)).frame(width: 34, height: 34)
                        }
                    }
                    .padding(.trailing, 18)
                    .padding(.top, topRightPadding)
                }
                Spacer()
            }
            .ignoresSafeArea(edges: .top)

            // BOTTOM controls
            VStack {
                Spacer()

                // Mode toggle
                ModeToggle(mode: $vm.mode)
                    .padding(.bottom, 12)
                    .zIndex(2)
                    .onChange(of: vm.mode) { newMode in
                        if vm.isRecording && newMode == .photo { vm.startStopRecording() }
                    }

                // Bottom row
                HStack {
                    // Gallery thumb (tap to open preview)
                    Button {
                        showPreview = (vm.lastThumbnail != nil || vm.lastMediaURL != nil)
                    } label: {
                        ZStack {
                            if let thumb = vm.lastThumbnail {
                                Image(uiImage: thumb)
                                    .resizable().scaledToFill()
                                    .frame(width: 58, height: 58)
                                    .clipped().cornerRadius(10)
                            } else {
                                Image(systemName: "photo.on.rectangle.angled")
                                    .foregroundStyle(.white)
                                    .frame(width: 58, height: 58)
                            }
                            if vm.lastMediaIsVideo {
                                // Video indicator overlay
                                Circle().fill(Color.black.opacity(0.45))
                                    .frame(width: 24, height: 24)
                                    .overlay(
                                        Image(systemName: "play.fill")
                                            .foregroundColor(.white)
                                            .font(.system(size: 12))
                                    )
                                    .offset(x: 18, y: 18)
                            }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    // Shutter / Record (changes visually)
                    Button {
                        if vm.mode == .photo {
                            vm.capturePhoto()
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } else {
                            vm.startStopRecording()
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        }
                    } label: {
                        ZStack {
                            Circle().stroke(.white, lineWidth: 6).frame(width: 88, height: 88)
                            if vm.mode == .photo {
                                Circle().fill(.white).frame(width: 72, height: 72)
                            } else {
                                if vm.isRecording {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(.red).frame(width: 42, height: 42)
                                } else {
                                    Circle().fill(.red).frame(width: 70, height: 70)
                                }
                            }
                        }
                        .animation(.easeInOut(duration: 0.18), value: vm.mode)
                        .animation(.easeInOut(duration: 0.18), value: vm.isRecording)
                    }

                    Spacer()

                    // Flip camera
                    Button(action: vm.switchCamera) {
                        Image(systemName: "arrow.triangle.2.circlepath.camera")
                            .foregroundStyle(.white)
                            .font(.system(size: 32))
                            .frame(width: 58, height: 58)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.7)],
                                   startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: .bottom)
                )

                // Zoom slider (comment out to hide)
                Slider(value: Binding(get: {
                    Double(vm.zoomFactor)
                }, set: { vm.setZoom(CGFloat($0)) }),
                       in: 1...Double(vm.maxZoom), step: 0.1)
                .tint(.white)
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
            }
        }
        .sheet(isPresented: $showPreview) {
            MediaPreview(isVideo: vm.lastMediaIsVideo,
                         image: vm.lastMediaIsVideo ? nil : vm.lastThumbnail,
                         url: vm.lastMediaURL)
        }
        .preferredColorScheme(.dark)
        .onAppear { vm.startSession() }
        .onDisappear { vm.stopSession() }
    }

    private func timeString(_ s: Int) -> String {
        let m = s / 60, r = s % 60
        return String(format: "%d:%02d", m, r)
    }
}

// MARK: - App Entry
@main
struct uhandy: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

#Preview { ContentView() }
