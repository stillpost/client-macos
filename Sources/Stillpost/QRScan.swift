// Camera QR scanning with AVFoundation — the Mac scans the other
// device's pairing code and joins as the new device (§17.1). Native
// frameworks only.

import AVFoundation
import AppKit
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
final class QRScanner: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate {
    @Published var found: String?
    let session = AVCaptureSession()
    private var configured = false

    func start() {
        guard !configured else { session.startRunning(); return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
              let input = try? AVCaptureDeviceInput(device: device) else {
            DispatchQueue.main.async { self.found = "__nocamera__" }
            return
        }
        session.beginConfiguration()
        session.sessionPreset = .high
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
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
