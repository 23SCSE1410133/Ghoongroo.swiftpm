import SwiftUI
import AVFoundation

// MARK: - Camera Manager (AVFoundation + Vision + Recording)
// Handles live front-camera capture, feeds frames to Vision, and records local 720p video.

// MARK: - Video Constants

private enum VideoConstants {
    static let captureWidth: Int = 720
    static let captureHeight: Int = 1280
    /// Only push a CGImage to SwiftUI every Nth frame to reduce main-thread load.
    static let uiFrameSkip: Int = 3
}

@MainActor
final class CameraManager: NSObject, ObservableObject, @unchecked Sendable {

    @Published var currentFrame: CGImage?
    @Published var isRunning = false
    @Published var permissionGranted = false
    @Published var errorMessage: String?
    
    // Video Recording State
    @Published var isRecording = false
    private(set) var recordingURL: URL?

    /// Current image orientation for Vision framework
    nonisolated(unsafe) var imageOrientation: CGImagePropertyOrientation = .leftMirrored

    // Delegate for pose detection — set by PracticeView
    nonisolated(unsafe) var frameHandler: ((CMSampleBuffer, CGImagePropertyOrientation) -> Void)?

    // AVFoundation Core
    nonisolated(unsafe) private let captureSession = AVCaptureSession()
    nonisolated(unsafe) private let videoDataOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.taalsen.camera", qos: .userInteractive)
    private let context = CIContext()
    
    // Recording Core - Modified exclusively on sessionQueue
    nonisolated(unsafe) private var assetWriter: AVAssetWriter?
    nonisolated(unsafe) private var assetWriterInput: AVAssetWriterInput?
    nonisolated(unsafe) private var sessionAtSourceTime: CMTime?
    
    // Frame throttling counter (accessed on sessionQueue only)
    nonisolated(unsafe) private var frameCount: Int = 0

    override init() {
        super.init()
    }

    // MARK: - Permissions

    func checkAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            self.permissionGranted = true
            setupAndStartSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.permissionGranted = granted
                    if granted {
                        self?.setupAndStartSession()
                    } else {
                        self?.errorMessage = "Camera access denied."
                    }
                }
            }
        case .denied, .restricted:
            self.permissionGranted = false
            self.errorMessage = "Camera access is restricted or denied."
        @unknown default:
            break
        }
    }

    // MARK: - Session Setup

    private func setupAndStartSession() {
        guard !isRunning, permissionGranted else { return }
        
        sessionQueue.async {
            self.configureSession()
            self.captureSession.startRunning()
            Task { @MainActor in
                self.isRunning = true
            }
        }
    }

    nonisolated private func configureSession() {
        captureSession.beginConfiguration()
        captureSession.sessionPreset = .hd1280x720 // 720p for fast ML processing & smaller file size

        // Use front camera (it's a mirror app)
        guard let videoDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let videoDeviceInput = try? AVCaptureDeviceInput(device: videoDevice) else {
            Task { @MainActor in self.errorMessage = "Unable to access front camera." }
            captureSession.commitConfiguration()
            return
        }

        if captureSession.canAddInput(videoDeviceInput) {
            captureSession.addInput(videoDeviceInput)
        }

        if captureSession.canAddOutput(videoDataOutput) {
            captureSession.addOutput(videoDataOutput)
            videoDataOutput.setSampleBufferDelegate(self, queue: sessionQueue)
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            
            // Mirror output so it looks like a mirror
            if let connection = videoDataOutput.connection(with: .video) {
                if connection.isVideoMirroringSupported {
                    connection.isVideoMirrored = true
                }
                // Lock to portrait
#if os(iOS)
                if #available(iOS 17.0, *) {
                    if connection.isVideoRotationAngleSupported(90) {
                        connection.videoRotationAngle = 90
                    }
                } else {
                    if connection.isVideoOrientationSupported {
                        connection.videoOrientation = .portrait
                    }
                }
#elseif os(macOS)
                if #available(macOS 14.0, *) {
                    if connection.isVideoRotationAngleSupported(90) {
                        connection.videoRotationAngle = 90
                    }
                } else {
                    if connection.isVideoOrientationSupported {
                        connection.videoOrientation = .portrait
                    }
                }
#endif
            }
        }
        
        // For front camera mapped to portrait, Vision needs .leftMirrored usually
        // But since we forcibly mirror the AVCaptureConnection above, Vision expects standard orientation.
        // The frame comes in already mirrored and upright.
        self.imageOrientation = .up
        
        captureSession.commitConfiguration()
    }

    // MARK: - Start / Stop

    func start() {
        checkAndStart()
    }

    func stop() {
        sessionQueue.async {
            self.captureSession.stopRunning()
            Task { @MainActor in
                self.isRunning = false
            }
        }
    }

    // MARK: - Video Recording (AVAssetWriter)
    
    func startRecording() {
        sessionQueue.async {
            self.setupAssetWriter()
            Task { @MainActor in
                self.isRecording = true
            }
        }
    }
    
    func stopRecording(completion: @escaping @Sendable (URL?) -> Void) {
        sessionQueue.async { [self] in
            Task { @MainActor in self.isRecording = false }
            
            guard let writer = self.assetWriter, writer.status == .writing else {
                Task { @MainActor in completion(nil) }
                return
            }
            
            self.assetWriterInput?.markAsFinished()
            let outputURL = writer.outputURL
            writer.finishWriting { [self] in
                self.assetWriter = nil
                self.assetWriterInput = nil
                self.sessionAtSourceTime = nil
                
                Task { @MainActor [self] in
                    self.recordingURL = outputURL
                    completion(outputURL)
                }
            }
        }
    }
    
    nonisolated private func setupAssetWriter() {
        // Output to temporary directory, clean up old file if exists
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("taalsen_practice_\(UUID().uuidString).mp4")
        
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        
        do {
            assetWriter = try AVAssetWriter(outputURL: fileURL, fileType: .mp4)
            
            let outputSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: VideoConstants.captureWidth,
                AVVideoHeightKey: VideoConstants.captureHeight
            ]
            
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
            input.expectsMediaDataInRealTime = true
            
            if assetWriter!.canAdd(input) {
                assetWriter!.add(input)
                assetWriterInput = input
            }
            
            assetWriter?.startWriting()
        } catch {
            print("Failed to setup AVAssetWriter: \(error.localizedDescription)")
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        
        frameCount += 1
        
        // 1. Send to Vision (PoseDetector) — every frame for accurate tracking
        frameHandler?(sampleBuffer, imageOrientation)
        
        // 2. Send to AssetWriter — every frame for full-quality recording
        if let writer = assetWriter, let input = assetWriterInput, writer.status == .writing {
            if sessionAtSourceTime == nil {
                let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                sessionAtSourceTime = time
                writer.startSession(atSourceTime: time)
            }
            if input.isReadyForMoreMediaData {
                input.append(sampleBuffer)
            }
        }
        
        // 3. Convert to CGImage for SwiftUI preview — throttled to reduce main-thread load
        guard frameCount % VideoConstants.uiFrameSkip == 0 else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        
        Task { @MainActor [weak self] in
            self?.currentFrame = cgImage
        }
    }
}
