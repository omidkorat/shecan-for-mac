//
//  ShecanApp.swift
//  Shecan
//
//  Created by Omid Korat on 5/5/26.
//

import SwiftUI
import Combine
import ServiceManagement

// MARK: - DNS Manager

class DNSManager: ObservableObject {
    static let shared = DNSManager()

    static let regularDNS = ["178.22.122.100", "185.51.200.2"]
    static let proDNS     = ["178.22.122.101", "185.51.200.1"]

    enum Status { case disabled, regular, pro }

    @Published var status: Status = .disabled

    // Read current DNS from all hardware 'en' ports and infer status (no admin needed)
    func refreshStatus() {
        DispatchQueue.global(qos: .utility).async {
            let output = DNSManager.shell(
                "networksetup -listnetworkserviceorder | grep -E \"Hardware Port: .*, Device: en\" | sed -E 's/.*Hardware Port: (.*), Device.*/\\1/' | while read S; do networksetup -getdnsservers \"$S\"; done"
            )
            let lines = output.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("There aren") }

            let detected: Status
            if lines.isEmpty {
                detected = .disabled
            } else if Set(lines).isSubset(of: Set(DNSManager.proDNS)) {
                detected = .pro
            } else if Set(lines).isSubset(of: Set(DNSManager.regularDNS)) {
                detected = .regular
            } else {
                detected = .disabled
            }

            DispatchQueue.main.async { self.status = detected }
        }
    }

    func enable(isPro: Bool) {
        setDNS(servers: isPro ? DNSManager.proDNS : DNSManager.regularDNS)
    }

    func disable() {
        setDNS(servers: ["Empty"])
    }

    private func setDNS(servers: [String]) {
        let serversStr = servers.joined(separator: " ")
        let bash = "networksetup -listnetworkserviceorder | grep -E \"Hardware Port: .*, Device: en\" | sed -E 's/.*Hardware Port: (.*), Device.*/\\1/' | while read S; do networksetup -setdnsservers \"$S\" \(serversStr); done; dscacheutil -flushcache; killall -HUP mDNSResponder"
        let escaped = bash
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        // Run on background thread to avoid blocking the main thread
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            try? p.run()
            p.waitUntilExit()
            // Update status after change
            self.refreshStatus()
        }
    }

    // Run a shell command and return its stdout
    @discardableResult
    static func shell(_ command: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", command]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe() // suppress stderr
        try? p.run()
        p.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}

// MARK: - IP Manager

class IPManager: ObservableObject {
    static let shared = IPManager()

    @Published var currentIP: String?
    @AppStorage("ipCheckURL") var savedURL: String = ""

    private var refreshTimer: Timer?

    var hasURL: Bool { !savedURL.isEmpty }

    func fetchIP(completion: ((String?) -> Void)? = nil) {
        guard !savedURL.isEmpty, let url = URL(string: savedURL) else {
            completion?(nil)
            return
        }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            let trimmed = (data.flatMap { String(data: $0, encoding: .utf8) } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let ip = IPManager.isValidIP(trimmed) ? trimmed : nil
            DispatchQueue.main.async {
                if let ip { self.currentIP = ip }
                completion?(ip)
            }
        }.resume()
    }

    func startAutoRefresh() {
        refreshTimer?.invalidate()
        guard hasURL else { return }
        fetchIP()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            self?.fetchIP()
        }
    }

    static func isValidIP(_ str: String) -> Bool {
        let parts = str.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts.allSatisfy { $0 >= 0 && $0 <= 255 }
            && str.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
    }

    static func isValidURL(_ str: String) -> Bool {
        guard let url = URL(string: str),
              let scheme = url.scheme, (scheme == "http" || scheme == "https"),
              url.host != nil else { return false }
        return true
    }
}

// MARK: - App

@main
struct ShecanApp: App {
    @AppStorage("isPro") private var isPro = false
    @StateObject private var dns = DNSManager.shared
    @StateObject private var ipManager = IPManager.shared

    @State private var showURLInput = false
    @State private var isChangingURL = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    init() {
        DNSManager.shared.refreshStatus()
        IPManager.shared.startAutoRefresh()
    }

    var body: some Scene {
        MenuBarExtra("Shecan", systemImage: dns.status != .disabled ? "shield.fill" : "shield") {

            Toggle("Enable Shecan", isOn: Binding(
                get: { dns.status != .disabled },
                set: { enabled in
                    if enabled { dns.enable(isPro: isPro) }
                    else { dns.disable() }
                }
            ))

            Divider()

            Toggle("Shecan Pro", isOn: Binding(
                get: { isPro },
                set: { newValue in
                    isPro = newValue
                    // If Shecan is currently enabled, re-apply with the new mode
                    if dns.status != .disabled {
                        dns.enable(isPro: newValue)
                    }
                }
            ))

            Divider()

            // --- IP Update section ---
            if ipManager.hasURL {
                Button("Refresh IP") { ipManager.fetchIP() }
                if let ip = ipManager.currentIP {
                    Text("IP: \(ip)").foregroundColor(.secondary)
                }
                Button("Change URL") {
                    isChangingURL = true
                    showURLInput = true
                }
            } else {
                Button("Update IP") {
                    isChangingURL = false
                    showURLInput = true
                }
            }

            Divider()

            Toggle("Launch at Login", isOn: Binding(
                get: { launchAtLogin },
                set: { newValue in
                    launchAtLogin = newValue
                    do {
                        if newValue {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        print("Failed to update launch at login status: \(error)")
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
            ))

            Divider()

            Button("Exit") { NSApplication.shared.terminate(nil) }
        }
        .onChange(of: showURLInput) { oldValue, newValue in
            if newValue { presentURLDialog() }
        }
    }

    // MARK: URL dialog

    private func presentURLDialog() {
        showURLInput = false // Reset state
        
        let currentURL = isChangingURL ? ipManager.savedURL : ""
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 200),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = isChangingURL ? "Change URL" : "Update IP URL"
        window.isReleasedWhenClosed = false
        window.center()
        window.level = .floating // Keep it on top
        window.titlebarAppearsTransparent = true
        
        let hostingView = NSHostingView(rootView: URLInputView(
            urlString: currentURL,
            onSave: { [weak window] enteredURL in
                window?.close()
                self.processEnteredURL(enteredURL)
            },
            onCancel: { [weak window] in
                window?.close()
            }
        ))
        
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func processEnteredURL(_ enteredString: String) {
        let entered = enteredString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard IPManager.isValidURL(entered) else {
            showAlert(title: "Invalid URL", message: "Please enter a valid http or https URL.")
            return
        }

        ipManager.savedURL = entered
        ipManager.currentIP = nil
        ipManager.startAutoRefresh()
        ipManager.fetchIP { result in
            if result == nil {
                self.showAlert(title: "No IP Returned", message: "The URL did not return a valid IP address.")
            }
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

// MARK: - Modern URL Input UI

struct URLInputView: View {
    @State var urlString: String
    var onSave: (String) -> Void
    var onCancel: () -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("IP Refresh URL")
                    .font(.system(size: 16, weight: .semibold))
                Text("Enter your IP update link in Shekan:")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }
            
            URLTextFieldRepresentable(text: $urlString, placeholder: "https://ddns.shecan.ir/update?password=")
                .frame(height: 32)
            
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                Button("Save") { onSave(urlString) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .padding(24)
        .frame(width: 420)
        // Background to ensure it looks good regardless of system theme
        .background(Color(NSColor.windowBackgroundColor))
    }
}

struct URLTextFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String

    func makeNSView(context: Context) -> URLTextField {
        let field = URLTextField()
        field.placeholderString = placeholder
        field.bezelStyle = .roundedBezel
        field.font = NSFont.systemFont(ofSize: 14)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: URLTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: URLTextFieldRepresentable

        init(_ parent: URLTextFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                parent.text = field.stringValue
            }
        }
    }
}

// MARK: - URLTextField

class URLTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            let command = NSEvent.ModifierFlags.command.rawValue
            let commandShift = NSEvent.ModifierFlags.command.rawValue | NSEvent.ModifierFlags.shift.rawValue
            let flags = event.modifierFlags.rawValue & NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue

            if flags == command {
                switch event.charactersIgnoringModifiers {
                case "x": if NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) { return true }
                case "c": if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) { return true }
                case "v": if NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) { return true }
                case "z": if NSApp.sendAction(Selector(("undo:")), to: nil, from: self) { return true }
                case "a": if NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: self) { return true }
                default: break
                }
            } else if flags == commandShift {
                if event.charactersIgnoringModifiers == "Z" {
                    if NSApp.sendAction(Selector(("redo:")), to: nil, from: self) { return true }
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
