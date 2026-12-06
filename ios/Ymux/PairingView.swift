import SwiftUI
import AVFoundation
import YmuxPairing
import YmuxProtocol

/// First launch: pair with ymux on the Mac by scanning its code or pasting its link.
struct PairingView: View {
    let model: AppModel
    @State private var link = ""
    @State private var scanning = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("On your Mac, open ymux Settings → Phone, turn on Allow phone connections, then scan the code or paste the pairing link here.")
                    Text("Your phone and Mac must be on the same Tailscale network.").foregroundStyle(.secondary)
                }
                Section {
                    Button { scanning = true } label: { Label("Scan pairing code", systemImage: "qrcode.viewfinder") }
                }
                Section("Or paste the pairing link") {
                    TextField("ymux://pair?…", text: $link, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
                        .accessibilityIdentifier("pairingLink")
                    Button("Pair") { pair(link) }.disabled(link.isEmpty).accessibilityIdentifier("pairButton")
                }
                if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Pair with your Mac")
            .sheet(isPresented: $scanning) {
                QRScanner { code in scanning = false; pair(code) }.ignoresSafeArea()
            }
        }
    }

    private func pair(_ text: String) {
        guard let pairing = HostPairing(link: text) else { problem = "That isn't a ymux pairing link. Copy it again from ymux Settings → Phone."; return }
        problem = nil
        model.pair(pairing)
    }
}

/// The camera, reading QR codes.
struct QRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> Controller { Controller(found: found) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession()
        private let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
                let label = UILabel(); label.text = "The camera isn't available. Paste the pairing link instead."; label.textColor = .white
                label.numberOfLines = 0; label.textAlignment = .center; label.frame = view.bounds.insetBy(dx: 24, dy: 24)
                label.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.addSubview(label); return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]
            }
            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.frame = view.layer.bounds; preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
        }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); session.stopRunning() }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); view.layer.sublayers?.first?.frame = view.bounds }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, HostPairing(link: code) != nil else { return }
            done = true
            found(code)
        }
    }
}
