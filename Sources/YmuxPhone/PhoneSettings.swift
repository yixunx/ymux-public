import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import YmuxPairing

/// Settings → Phone: lets the ymux iPhone app reach this Mac over Tailscale. The app shows
/// it as a Settings tab when it's built with phone access (`AppExtensions`, #310).
public struct PhoneSettings: View {
    @Bindable var phone: PhoneAccess
    @State private var copied = false

    public init(phone: PhoneAccess) { self.phone = phone }

    public var body: some View {
        Form {
            Section {
                Toggle("Allow phone connections", isOn: $phone.enabled)
                Text("The ymux iPhone app can then read your goals and reply, over Tailscale only: ymux listens on this Mac's Tailscale addresses, never on other networks, and lets in only a phone that scanned the pairing code below.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if phone.enabled {
                Section("Status") { status }
                if let pairing = phone.pairing {
                    Section("Pairing") {
                        HStack(alignment: .top, spacing: 16) {
                            if let image = Self.qr(pairing.link.absoluteString) {
                                Image(nsImage: image).interpolation(.none).resizable().frame(width: 180, height: 180)
                                    .accessibilityLabel("Pairing code for the ymux iPhone app")
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("In the ymux app on your iPhone, scan this code, or paste the pairing link.").font(.callout)
                                Text(pairing.dnsName ?? pairing.address).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                Button(copied ? "Copied" : "Copy pairing link") {
                                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(pairing.link.absoluteString, forType: .string); copied = true
                                }
                                Button("Reset pairing…") { phone.resetPairing(); copied = false }
                                Text("Reset makes a new code. Phones paired with the old one are disconnected and must scan again.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text("The code is a password to this Mac's goals: show it only to your own phone.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Staying awake") {
                    Toggle("Keep this Mac awake while on power", isOn: $phone.keepAwake)
                    Text(phone.holdingAwake ? "This Mac won't sleep when idle while phone access is on and it's on power." :
                         "While phone access is on and this Mac is on its power adapter, it won't sleep when idle, so your phone can reach it. Closing the lid still puts it to sleep.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var status: some View {
        switch phone.status {
        case .off: Text("Off")
        case .starting: Text("Starting…")
        case .listening(let addresses, let port):
            LabeledContent("Listening on", value: addresses.map { $0.contains(":") ? "[\($0)]:\(port)" : "\($0):\(port)" }.joined(separator: ", "))
            LabeledContent("Connected phones", value: String(phone.connectedDevices))
            LabeledContent("Last connection", value: phone.lastConnection.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
            if let attempt = phone.lastAttempt {
                LabeledContent("Last attempt", value: "\(attempt.remote), \(attempt.at.formatted(.relative(presentation: .named))): \(attempt.outcome)")
            } else {
                LabeledContent("Last attempt", value: "No phone has reached this Mac since Phone was turned on")
            }
        case .unavailable(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8); filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
