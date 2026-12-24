import CoreMedia
import Foundation
import IOSurface
import ScreenCaptureKit

/// Przechwytuje jeden ekran przez ScreenCaptureKit, bez okien tego programu i bez kursora.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let onFrame: (IOSurfaceRef) -> Void
    private let onStop: (Error) -> Void

    /// Czeka na odpowiedź systemu, więc nie wolno wołać z głównego wątku.
    /// - Parameter excludeWindow: okno nakładki, gdyby systemowa lista nie zawierała jeszcze tego programu.
    init(displayID: CGDirectDisplayID, w: Int, h: Int, excludeWindow: CGWindowID, queue: DispatchQueue,
         onFrame: @escaping (IOSurfaceRef) -> Void, onStop: @escaping (Error) -> Void) throws {
        self.onFrame = onFrame
        self.onStop = onStop
        super.init()

        let content: SCShareableContent = try Self.wait { done in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { c, e in done(c, e) }
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw GpuError("Tego ekranu nie da się przechwycić.") }
        let own = content.applications.filter { $0.processID == getpid() }
        let filter = own.isEmpty
            ? SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.windowID == excludeWindow })
            : SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])

        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = false // system rysuje kursor sam, nad nakładką
        cfg.queueDepth = 6 // silnik trzyma do trzech klatek naraz; przy czterech buforach strumień staje
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        cfg.capturesAudio = false

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        do { let _: Bool = try Self.wait { done in s.startCapture { e in done(e == nil ? true : nil, e) } } }
        catch {
            s.stopCapture { _ in } // spóźniony start nie może zostawić nagrywania w tle
            throw error
        }
        stream = s
    }

    private static func wait<T>(_ start: (@escaping (T?, Error?) -> Void) -> Void) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        var value: T?, failure: Error?
        start { v, e in value = v; failure = e; sem.signal() }
        if sem.wait(timeout: .now() + 10) == .timedOut { throw GpuError("System nie odpowiedział na prośbę o przechwytywanie.") }
        guard let value else { throw GpuError("Nie da się przechwycić ekranu: \(failure?.localizedDescription ?? "brak zgody")") }
        return value
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete, // pozostałe stany: obraz się nie zmienił
              let buffer = sampleBuffer.imageBuffer, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        onFrame(surface)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { onStop(error) }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
    }
}
