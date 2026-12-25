import AppKit
import CoreAudio
import CoreGraphics
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

enum ScreenCaptureError: Error {
    case noDisplay
    case encodingFailed
}

enum ScreenCaptureManager {
    private static let thumbWidth = 64
    private static let thumbHeight = 40
    private static let thumbLock = NSLock()
    private static var lastThumbnail: [UInt8]?
    private static var _captureGeneration: UInt64 = 0

    /// Monotonic counter incremented on every successful ScreenCaptureKit frame capture.
    static var currentCaptureGeneration: UInt64 {
        thumbLock.lock()
        defer { thumbLock.unlock() }
        return _captureGeneration
    }

    /// Captures the main display scaled to fit 1280x800 (preserving aspect ratio) as base64 JPEG.
    @MainActor
    static func captureScreenBase64() async throws -> String {
        let cgImage = try await captureCGImage()
        updateLastThumbnail(from: cgImage)
        return try encodeJPEGAndSave(cgImage)
    }

    /// Fast 64x40 grayscale thumbnail diff helper. Returns base64 JPEG only when pixel change >= threshold.
    @MainActor
    static func hasScreenChanged(threshold: Double = 0.015) async -> (changed: Bool, base64JPEG: String?) {
        do {
            let cgImage = try await captureCGImage()
            let currentThumb = computeGrayscaleThumbnail(from: cgImage)
            let diff = compareAndStoreThumbnail(currentThumb)

            if diff >= threshold {
                let base64 = try encodeJPEGAndSave(cgImage)
                return (true, base64)
            }
            return (false, nil)
        } catch {
            print("[ScreenCapture ERROR] hasScreenChanged failed: \(error)")
            return (false, nil)
        }
    }

    /// Captures a 64x40 grayscale thumbnail cropped strictly to the center video column of `windowFrame`
    /// (horizontally 32%...72%, vertically 15%...82%) using the SCDisplay containing the window.
    static func captureVideoColumnThumb64x40(windowFrame: CGRect?) async -> [UInt8]? {
        do {
            let captured = try await captureCGImageWithBounds(containing: windowFrame)
            let cgImage = captured.image
            let displayBounds = captured.displayBounds
            let scaleX = Double(cgImage.width) / max(Double(displayBounds.width), 1.0)
            let scaleY = Double(cgImage.height) / max(Double(displayBounds.height), 1.0)
            let win = (windowFrame.map { $0.width >= 200 && $0.height >= 150 ? $0 : displayBounds }) ?? displayBounds

            // Strictly crop the inner center 50% of the video column (excludes top header,
            // bottom caption/audio bar, and right-side like/comment/share buttons).
            let normX = (win.minX - displayBounds.minX) + win.width * 0.36
            let normY = (win.minY - displayBounds.minY) + win.height * 0.25
            let normW = win.width * 0.28
            let normH = win.height * 0.45
            let imageBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            let cropRect = CGRect(
                x: normX * scaleX,
                y: normY * scaleY,
                width: normW * scaleX,
                height: normH * scaleY
            ).intersection(imageBounds).integral
            guard cropRect.width >= 8, cropRect.height >= 8,
                  let cropped = cgImage.cropping(to: cropRect) else { return nil }
            return computeGrayscaleThumbnail(from: cropped)
        } catch {
            return nil
        }
    }

    /// Samples app (or active display) audio RMS level entirely in RAM for ~550ms using ScreenCaptureKit.
    static func measureAppAudioRMS(bundleID: String?, durationSeconds: Double = 0.55) async -> Float {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let mainDisplayID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainDisplayID })
                ?? content.displays.first else {
                return 0.0
            }

            // Capture display-wide audio (excluding only Bloom) because Chromium/Brave emits audio from Helper subprocesses.
            let filter = SCContentFilter(display: display, excludingWindows: [])

            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
            config.showsCursor = false

            let collector = AudioRMSCollector()
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            let audioQueue = DispatchQueue(label: "com.bloom.audio-rms-probe")
            try stream.addStreamOutput(collector, type: .audio, sampleHandlerQueue: audioQueue)
            try await stream.startCapture()

            let millis = Int(max(0.2, min(durationSeconds, 2.0)) * 1000.0)
            try? await Task.sleep(for: .milliseconds(millis))
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(collector, type: .audio)
            return collector.rms()
        } catch {
            print("[ScreenCapture] measureAppAudioRMS unavailable: \(error.localizedDescription)")
            return 0.0
        }
    }

    /// Captures the center video region (middle 45% width x 70% height) as a 64x40 grayscale thumbnail in RAM.
    static func captureCenterGrayscaleThumb64x40() async -> [UInt8]? {
        await captureVideoColumnThumb64x40(windowFrame: nil)
    }

    /// Returns normalized mean absolute difference (0.0...1.0) between two equal-sized grayscale thumbnails.
    static func thumbnailDiff(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 1.0 }
        var totalDiff: Int = 0
        for i in 0..<lhs.count {
            totalDiff += abs(Int(lhs[i]) - Int(rhs[i]))
        }
        return Double(totalDiff) / Double(lhs.count * 255)
    }

    /// Captures a high-res normalized (0.0...1.0) region crop relative to the active window's display,
    /// keeping password-manager exclusions and zero disk writes, scaled cleanly up to `outputSize` px.
    static func captureRegionCropBase64(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        outputSize: Int = 384
    ) async -> String? {
        let winFrame = await AccessibilityTreeManager.frontmostWindowFrame()
        do {
            let captured = try await captureCGImageWithBounds(containing: winFrame, nativeResolution: true)
            let cgImage = captured.image
            let imgW = Double(cgImage.width)
            let imgH = Double(cgImage.height)

            let nx = max(0.0, min(1.0, x))
            let ny = max(0.0, min(1.0, y))
            let nw = max(0.02, min(1.0 - nx, width))
            let nh = max(0.02, min(1.0 - ny, height))

            let imageBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            let cropRect = CGRect(
                x: nx * imgW,
                y: ny * imgH,
                width: nw * imgW,
                height: nh * imgH
            ).intersection(imageBounds).integral
            guard cropRect.width >= 4, cropRect.height >= 4,
                  let cropped = cgImage.cropping(to: cropRect) else {
                return nil
            }

            let targetMax = Double(max(64, min(outputSize, 768)))
            let scale = min(targetMax / Double(cropped.width), targetMax / Double(cropped.height), 1.0)
            let outW = max(1, Int((Double(cropped.width) * scale).rounded()))
            let outH = max(1, Int((Double(cropped.height) * scale).rounded()))

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let scaled = ctx.makeImage() else { return nil }

            let bitmap = NSBitmapImageRep(cgImage: scaled)
            guard let jpegData = bitmap.representation(
                using: .jpeg,
                properties: [.compressionFactor: 0.78]
            ) else {
                return nil
            }
            return jpegData.base64EncodedString()
        } catch {
            print("[ScreenCapture ERROR] captureRegionCropBase64 failed: \(error.localizedDescription)")
            return nil
        }
    }

    private static func captureCGImage() async throws -> CGImage {
        try await captureCGImageWithBounds(containing: nil).image
    }

    private static func captureCGImageWithBounds(
        containing windowFrame: CGRect?,
        nativeResolution: Bool = false
    ) async throws -> (image: CGImage, displayBounds: CGRect) {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )

        let selectedDisplay: SCDisplay? = {
            if let wf = windowFrame, wf.width >= 10, wf.height >= 10 {
                let center = CGPoint(x: wf.midX, y: wf.midY)
                if let exact = content.displays.first(where: { $0.frame.contains(center) }) {
                    return exact
                }
                if let bestOverlap = content.displays
                    .map({ (display: $0, area: $0.frame.intersection(wf).width * $0.frame.intersection(wf).height) })
                    .filter({ $0.area > 0 })
                    .max(by: { $0.area < $1.area })?.display {
                    return bestOverlap
                }
            }
            let mainDisplayID = CGMainDisplayID()
            return content.displays.first(where: { $0.displayID == mainDisplayID })
                ?? content.displays.first
        }()

        guard let display = selectedDisplay else {
            throw ScreenCaptureError.noDisplay
        }

        let excludedKeywords = ["1password", "bitwarden", "keepassxc", "keepass", "keychain access", "passwords"]
        let excludedWindows = content.windows.filter { window in
            let appName = window.owningApplication?.applicationName.lowercased() ?? ""
            let bundleID = window.owningApplication?.bundleIdentifier.lowercased() ?? ""
            return excludedKeywords.contains { keyword in
                appName.contains(keyword) || bundleID.contains(keyword)
            }
        }

        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let config = SCStreamConfiguration()

        let srcW = Double(display.width)
        let srcH = Double(display.height)
        if nativeResolution {
            config.width = max(1, Int(srcW.rounded()))
            config.height = max(1, Int(srcH.rounded()))
        } else {
            let scale = min(800.0 / max(srcW, 1.0), 600.0 / max(srcH, 1.0), 1.0)
            config.width = max(1, Int((srcW * scale).rounded()))
            config.height = max(1, Int((srcH * scale).rounded()))
        }
        config.showsCursor = false

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        incrementCaptureGeneration()
        return (cgImage, display.frame)
    }

    private static func incrementCaptureGeneration() {
        thumbLock.lock()
        _captureGeneration &+= 1
        thumbLock.unlock()
    }

    private static func encodeJPEGAndSave(_ cgImage: CGImage) throws -> String {
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = bitmap.representation(
            using: .jpeg,
            properties: [.compressionFactor: 0.50]
        ) else {
            throw ScreenCaptureError.encodingFailed
        }

        // Keep screenshots 100% in RAM — never write to disk.
        return jpegData.base64EncodedString()
    }

    private static func computeGrayscaleThumbnail(from cgImage: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: thumbWidth * thumbHeight)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: thumbWidth,
            height: thumbHeight,
            bitsPerComponent: 8,
            bytesPerRow: thumbWidth,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))
        return pixels
    }

    private static func updateLastThumbnail(from cgImage: CGImage) {
        guard let thumb = computeGrayscaleThumbnail(from: cgImage) else { return }
        thumbLock.lock()
        lastThumbnail = thumb
        thumbLock.unlock()
    }

    private static func compareAndStoreThumbnail(_ current: [UInt8]?) -> Double {
        guard let current else { return 1.0 }
        thumbLock.lock()
        let previous = lastThumbnail
        lastThumbnail = current
        thumbLock.unlock()

        guard let previous, previous.count == current.count, !current.isEmpty else {
            return 1.0
        }

        var totalDiff: Int = 0
        for i in 0..<current.count {
            totalDiff += abs(Int(current[i]) - Int(previous[i]))
        }
        return Double(totalDiff) / Double(current.count * 255)
    }
}

/// In-memory SCStreamOutput collector that computes RMS float amplitude without touching disk.
private final class AudioRMSCollector: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var sumSquares: Double = 0.0
    private var sampleCount: Int = 0

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        var length: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer)
        guard status == kCMBlockBufferNoErr, let base = dataPointer, length > 0 else { return }

        var localSum = 0.0
        var localCount = 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        if isFloat && asbd.mBitsPerChannel == 32 {
            let count = length / MemoryLayout<Float>.size
            let floats = UnsafeRawPointer(base).bindMemory(to: Float.self, capacity: count)
            for i in 0..<count {
                let s = Double(floats[i])
                if s.isFinite {
                    localSum += s * s
                    localCount += 1
                }
            }
        } else if asbd.mBitsPerChannel == 16 {
            let count = length / MemoryLayout<Int16>.size
            let ints = UnsafeRawPointer(base).bindMemory(to: Int16.self, capacity: count)
            for i in 0..<count {
                let s = Double(ints[i]) / 32768.0
                localSum += s * s
                localCount += 1
            }
        }

        if localCount > 0 {
            lock.lock()
            sumSquares += localSum
            sampleCount += localCount
            lock.unlock()
        }
    }

    func rms() -> Float {
        lock.lock()
        let ss = sumSquares
        let count = sampleCount
        lock.unlock()
        guard count > 0 else { return 0.0 }
        return Float(sqrt(ss / Double(count)))
    }
}
