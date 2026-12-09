// Camera QR scanning with AVFoundation — the Mac scans the other
// device's pairing code and joins as the new device (§17.1). Native
// frameworks only.

import AVFoundation
import AppKit
import SPCore
import SwiftUI

/// Parses a pairing payload from any client's QR: the native form
/// stillpost://pair?host=...&code=..., or the web form carrying
/// #pair=...&code=... in its hash.
func parsePairPayload(_ raw: String) -> (host: String, code: String)? {
    let pattern = "(?:#pair=|stillpost://pair\\?host=)([^&]*)&code=([^&\\s]+)"
    guard let m = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(raw.startIndex..., in: raw)
    guard let hit = m.firstMatch(in: raw, range: range) else { return nil }
    guard let hostRange = Range(hit.range(at: 1), in: raw),
          let codeRange = Range(hit.range(at: 2), in: raw) else { return nil }
    let host = String(raw[hostRange]).removingPercentEncoding ?? String(raw[hostRange])
    let code = String(raw[codeRange]).removingPercentEncoding ?? String(raw[codeRange])
    return (host, code)
}

/// Owns the capture session; publishes the first QR string it reads.
final class QRScanner: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var found: String?
    /// How much of a Stillcode the camera can make out so far (0...1); 0 when none is in view.
    @Published var progress: Double = 0
    let session = AVCaptureSession()
    private var configured = false
    private let frameQueue = DispatchQueue(label: "dev.stillpost.sealscan")
    private var lastFrame = Date.distantPast
    private let ciContext = CIContext()
    private var acc = [Float]()
    private var accCount = 0
    private var best = 0.0

    func start() {
        guard !configured else { session.startRunning(); return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
              let input = try? AVCaptureDeviceInput(device: device) else {
            DispatchQueue.main.async { self.found = "__nocamera__" }
            return
        }
        if (try? device.lockForConfiguration()) != nil {
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            device.unlockForConfiguration()
        }
        session.beginConfiguration()
        session.sessionPreset = .high
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        // The same camera also feeds the Stillcode reader: a QR the system
        // decoder finds wins; otherwise a few frames a second go to the core.
        let video = AVCaptureVideoDataOutput()
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: frameQueue)
        if session.canAddOutput(video) { session.addOutput(video) }
        session.commitConfiguration()
        session.startRunning()
        // The metadata output only has a connection once the session is
        // committed and running; setting types before that throws.
        if output.availableMetadataObjectTypes.contains(.qr) {
            output.metadataObjectTypes = [.qr]
        }
        configured = true
    }

    func stop() {
        if configured { session.stopRunning() }
    }

    private static let norm = 512      // size of the normalised crop around a located ring
    private static let normR = 190.0   // the ring's radius in that crop

    /// A CIImage region as top-down greyscale bytes, resampled to w x h.
    private func gray(_ img: CIImage, rect: CGRect, w: Int, h: Int) -> [UInt8] {
        let moved = img.cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / rect.width, y: CGFloat(h) / rect.height))
        var g = [UInt8](repeating: 0, count: w * h)
        ciContext.render(moved, toBitmap: &g, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        // CoreImage's origin is bottom-left: flip rows to the top-down order the core expects.
        var flipped = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { flipped.replaceSubrange(y * w..<(y + 1) * w, with: g[(h - 1 - y) * w..<(h - y) * w]) }
        return flipped
    }

    private func locate(_ g: [UInt8], _ w: Int, _ h: Int) -> (cx: Double, cy: Double, r: Double, conf: Double)? {
        guard let o = try? Core.callObject("stillcode_locate", ["w": w, "h": h, "luma": Data(g).base64EncodedString()]),
              let cx = (o["cx"] as? NSNumber)?.doubleValue, let cy = (o["cy"] as? NSNumber)?.doubleValue,
              let r = (o["r"] as? NSNumber)?.doubleValue else { return nil }
        return (cx, cy, r, (o["conf"] as? NSNumber)?.doubleValue ?? 0)
    }

    private func report(_ conf: Double?) {
        // rise with the best look so far, fall slowly when the view gets worse
        guard let conf else { best = 0; DispatchQueue.main.async { self.progress = 0 }; return }
        best = conf > best ? conf : best * 0.9 + conf * 0.1
        let p = best
        DispatchQueue.main.async { self.progress = p }
    }

    private func finish(_ text: String) {
        DispatchQueue.main.async {
            guard self.found == nil else { return }
            self.progress = 1
            self.found = text
            self.stop()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastFrame) > 0.08, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrame = now
        let img = CIImage(cvPixelBuffer: pb)
        let full = img.extent
        let k = min(1.0, 480.0 / max(full.width, full.height))
        let w = Int(full.width * k), h = Int(full.height * k)
        guard w >= 40, h >= 40 else { return }
        // 1. a quick read of a small frame
        let small = gray(img, rect: full, w: w, h: h)
        if let text = Stillcode.decode(gray: small, width: w, height: h) { return finish(text) }
        // 2. no read: is there a ring at all?
        guard let loc = locate(small, w, h) else { acc = []; accCount = 0; report(nil); return }
        var conf = loc.conf
        report(conf)
        // 3. cut the ring out of the full-resolution frame at a fixed scale
        let n = Self.norm
        let rr = loc.r / k, cx = loc.cx / k, cy = loc.cy / k
        let side = Double(n) / Self.normR * rr
        let rect = CGRect(x: cx - side / 2, y: Double(full.height) - cy - side / 2, width: side, height: side)
        guard rect.width >= 16, full.insetBy(dx: -side, dy: -side).contains(rect) else { return }
        let crop = gray(img, rect: rect, w: n, h: n)
        if let text = Stillcode.decode(gray: crop, width: n, height: n) { return finish(text) }
        // 4. align on the ring and average with the last few frames
        guard let l2 = locate(crop, n, n), abs(l2.r - Self.normR) < 45 else { return }
        conf = max(conf, l2.conf); report(conf)
        let dx = Int((Double(n) / 2 - l2.cx).rounded()), dy = Int((Double(n) / 2 - l2.cy).rounded())
        guard abs(dx) < 40, abs(dy) < 40 else { return }
        if acc.isEmpty { acc = crop.map { Float($0) }; accCount = 0 }
        let a = 1 / Float(min(accCount + 1, 5))
        for y in 0..<n {
            let sy = min(n - 1, max(0, y - dy))
            for x in 0..<n {
                let sx = min(n - 1, max(0, x - dx))
                acc[y * n + x] += (Float(crop[sy * n + sx]) - acc[y * n + x]) * a
            }
        }
        accCount += 1
        if accCount >= 2 {
            let avg = acc.map { UInt8(max(0, min(255, $0))) }
            if let text = Stillcode.decode(gray: avg, width: n, height: n) { return finish(text) }
            if let la = locate(avg, n, n) { conf = max(conf, la.conf); report(conf) }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard found == nil,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr, let text = obj.stringValue else { return }
        found = text
        stop()
    }
}

/// The live camera preview, layer-backed.
struct CameraPreview: NSViewRepresentable {
    let scanner: QRScanner

    final class PreviewView: NSView {
        override func makeBackingLayer() -> CALayer { AVCaptureVideoPreviewLayer() }
        var previewLayer: AVCaptureVideoPreviewLayer? { layer as? AVCaptureVideoPreviewLayer }
    }

    func makeNSView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.wantsLayer = true
        if let layer = v.previewLayer {
            layer.session = scanner.session
            layer.videoGravity = .resizeAspectFill
        }
        scanner.start()
        return v
    }

    func updateNSView(_ view: PreviewView, context: Context) {}
}

/// The scanning sheet: camera preview, permission errors, and the
/// moment a code lands.
struct ScanCodeSheet: View {
    @StateObject private var scanner = QRScanner()
    let onPayload: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Text("Scan the other device's code")
                .font(.headline)
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black)
                    .frame(width: 320, height: 320)
                if let found = scanner.found {
                    if found == "__nocamera__" {
                        Text("No camera available. Type the code instead.")
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding()
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 64))
                            .foregroundColor(.green)
                    }
                } else {
                    CameraPreview(scanner: scanner)
                        .frame(width: 320, height: 320)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.8), lineWidth: 2)
                        .frame(width: 240, height: 240)
                        .opacity(scanner.progress > 0 ? 0 : 1)
                    // the frame thickens and turns green as the code comes into focus
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color(red: 0.65, green: 0.89, blue: 0.63).opacity(0.25 + 0.7 * scanner.progress), lineWidth: 2 + 12 * scanner.progress)
                        .frame(width: 320, height: 320)
                        .opacity(scanner.progress > 0 ? 1 : 0)
                        .animation(.easeOut(duration: 0.15), value: scanner.progress)
                    if scanner.progress > 0 {
                        VStack {
                            Spacer()
                            Text("\(Int((scanner.progress * 100).rounded()))%")
                                .font(.system(.title3, design: .rounded).weight(.semibold))
                                .foregroundColor(.white)
                                .shadow(radius: 3)
                            ProgressView(value: scanner.progress)
                                .tint(Color(red: 0.65, green: 0.89, blue: 0.63))
                                .frame(width: 200)
                        }
                        .padding(.bottom, 22)
                        .frame(width: 320, height: 320)
                    }
                }
            }
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .onChange(of: scanner.found) { _, value in
            guard let value, value != "__nocamera__" else { return }
            onPayload(value)
            dismiss()
        }
    }
}
