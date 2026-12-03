import SwiftUI

struct ContentView: View {
    @StateObject private var activationManager = SystemExtensionActivationManager.shared
    @StateObject private var microVM = VenusMicroVM.shared
    @StateObject private var vulkan = VulkanDevices()
    @StateObject private var nvidiaSetup = NVIDIASetup()
    @State private var statusMessage: String = ""
    @State private var statusTimer: Timer?
    @State private var confirmNVIDIAUninstall = false
    @State private var confirmUninstall = false
    @State private var showingLicenses = false
    @AppStorage("useProprietaryNVIDIA") private var useProprietaryNVIDIA = false
    @State private var uninstallAfterShutdown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                LocationRow()
                ExtensionRow(
                    activationManager: activationManager,
                    canUninstall: !microVM.running && !microVM.disconnecting
                )
                if activationManager.isExtensionKnownActive {
                    let detail = microVM.gpus.map(\.label).joined(separator: "\n")
                    ChecklistRow(title: "External GPUs",
                                 detail: detail.isEmpty ? "No Thunderbolt display controllers found." : detail,
                                 state: detail.isEmpty ? .needsAction : .ok)
                }
                if nvidiaSetup.release != nil || nvidiaSetup.hasCachedDriver {
                    nvidiaDriverRow
                }
                HStack {
                    Text(microVM.status)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer()
                    SetupActionButton(microVM.running || microVM.disconnecting ? "Disconnect GPU" : "Start Venus") {
                        if microVM.running {
                            microVM.stop()
                        } else {
                            microVM.start(nvidiaReady: nvidiaSetup.ready, useProprietaryNVIDIA: useProprietaryNVIDIA)
                        }
                    }
                    .disabled(microVM.disconnecting || (!microVM.running &&
                              (!activationManager.isExtensionKnownActive || nvidiaSetup.busy)))
                }
                vulkanDeviceRow

            }

            Spacer(minLength: 0)

            Divider()

            footer
        }
        .padding(20)
        .frame(minWidth: 540, idealWidth: 580, minHeight: 360, idealHeight: 400)
        .onAppear {
            refreshState()
            startPolling()
            microVM.driverChanged(active: activationManager.isExtensionKnownActive)
            vulkan.refresh()
        }
        .onChange(of: activationManager.isExtensionKnownActive) { _, active in
            microVM.driverChanged(active: active)
        }
        .onChange(of: microVM.readyGPUs) { _, _ in vulkan.refresh() }
        .sheet(isPresented: $nvidiaSetup.showingAgreement) { NVIDIAAgreementView(setup: nvidiaSetup) }
        .sheet(isPresented: $showingLicenses) { LicenseView() }
        .onChange(of: microVM.disconnecting) { _, disconnecting in
            guard !disconnecting, uninstallAfterShutdown else { return }
            uninstallAfterShutdown = false
            if microVM.gpuReleaseConfirmed {
                deactivateForUninstall()
            } else {
                statusMessage = "Uninstall paused because Venus could not confirm GPU release."
            }
        }
        .alert("Uninstall downloaded NVIDIA driver?", isPresented: $confirmNVIDIAUninstall) {
            Button("Cancel", role: .cancel) {}
            Button("Uninstall NVIDIA Driver", role: .destructive) { uninstallNVIDIADriver() }
        } message: {
            Text("This removes the driver download and its license acceptance. Venus will use Mesa NVK when it is available.")
        }
        .alert("Uninstall Venus vGPU?", isPresented: $confirmUninstall) {
            Button("Cancel", role: .cancel) {}
            Button("Uninstall Venus", role: .destructive) { beginUninstall() }
        } message: {
            Text("Venus will stop its microVMs, deactivate its driver, and open the uninstaller. The uninstaller removes your downloaded NVIDIA driver and keeps your personal settings.")
        }
        .onDisappear { stopPolling() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Venus vGPU")
                .font(.title2)
                .fontWeight(.semibold)
            Text("This app installs a DriverKit system extension that lets QEMU pass PCI devices through to virtual machines on Apple Silicon. macOS requires the installer to live inside an app bundle in /Applications.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        let isReady = installedInApplications && activationManager.isExtensionKnownActive
        let footerText = statusMessage.isEmpty
            ? activationManager.statusMessage
            : statusMessage
        return HStack {
            Text(footerText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)

            Spacer()

            if isReady && !microVM.readyGPUs.isEmpty && !microVM.disconnecting {
                Label("Ready", systemImage: "checkmark.seal.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
            }

            Button("Licenses…") { showingLicenses = true }

            Button("Uninstall Venus…") { confirmUninstall = true }
                .disabled(!canUninstallVenus)

            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }

    private var vulkanDeviceRow: some View {
        ChecklistRow(title: "Default Vulkan device", detail: vulkan.status, state: .ok) {
            Picker("Default Vulkan device", selection: Binding(
                get: { vulkan.preferred }, set: { vulkan.select($0) }
            )) {
                Text("Automatic").tag("")
                if !vulkan.preferred.isEmpty && !vulkan.devices.contains(where: { $0.id == vulkan.preferred }) {
                    Text("Preferred device unavailable").tag(vulkan.preferred)
                }
                ForEach(vulkan.devices) { device in
                    Text(device.label).tag(device.id)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 280)
            SetupActionButton("Refresh Devices") { vulkan.refresh() }
                .disabled(vulkan.scanning)
        }
    }

    private var nvidiaDriverRow: some View {
        let ready = nvidiaSetup.ready
        return ChecklistRow(
            title: "Optional NVIDIA driver",
            detail: ready ? nvidiaSetup.updateStatus
                : "Download the proprietary driver if you prefer it to Mesa NVK.",
            state: ready ? .ok : .optional
        ) {
            VStack(alignment: .trailing, spacing: 6) {
                if ready {
                    Toggle("Use proprietary NVIDIA driver", isOn: $useProprietaryNVIDIA)
                        .disabled(!canChangeNVIDIADriver)
                    HStack(spacing: 8) {
                        SetupActionButton(nvidiaSetup.checkingUpdate ? "Checking…" : "Check for Updates") {
                            Task { await nvidiaSetup.checkForUpdates() }
                        }
                        .disabled(nvidiaSetup.checkingUpdate)
                        SetupActionButton("Redownload") { nvidiaSetup.showAgreement(redownload: true) }
                            .disabled(!canChangeNVIDIADriver)
                    }
                } else if nvidiaSetup.release != nil {
                    SetupActionButton("Review Agreement") { nvidiaSetup.showAgreement() }
                        .disabled(!canChangeNVIDIADriver)
                }
                if nvidiaSetup.hasCachedDriver {
                    SetupActionButton("Uninstall NVIDIA…") { confirmNVIDIAUninstall = true }
                        .disabled(!canChangeNVIDIADriver)
                }
            }
        }
    }

    private var canChangeNVIDIADriver: Bool {
        !microVM.running && !microVM.disconnecting && !nvidiaSetup.busy && !nvidiaSetup.checkingUpdate
    }

    private func uninstallNVIDIADriver() {
        guard canChangeNVIDIADriver else { return }
        do {
            try nvidiaSetup.uninstallDriver()
            useProprietaryNVIDIA = false
            statusMessage = "Downloaded NVIDIA driver removed."
        } catch {
            statusMessage = "Could not remove the downloaded driver. \(error.localizedDescription)"
        }
    }

    private var canUninstallVenus: Bool {
        installedInApplications && !microVM.disconnecting && !nvidiaSetup.busy
            && !activationManager.requestInFlight && activationManager.pendingReboot == nil
            && activationManager.hasRegisteredDriver != nil
    }

    private func beginUninstall() {
        guard canUninstallVenus else { return }
        statusMessage = ""
        if microVM.running {
            uninstallAfterShutdown = microVM.stop()
        } else {
            deactivateForUninstall()
        }
    }

    private func deactivateForUninstall() {
        guard let package = Bundle.main.url(forResource: "Uninstall Venus", withExtension: "pkg") else {
            statusMessage = "The Venus uninstall package is missing. Reinstall Venus vGPU."
            return
        }
        activationManager.deactivateForUninstall {
            if NSWorkspace.shared.open(package) {
                NSApplication.shared.terminate(nil)
            } else {
                statusMessage = "Could not open the Venus uninstall package."
            }
        }
    }

    private func refreshState() {
        activationManager.refreshExtensionActiveState()
        microVM.refreshGPUs()
    }

    private func startPolling() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            Task { @MainActor in refreshState() }
        }
    }

    private func stopPolling() {
        statusTimer?.invalidate()
        statusTimer = nil
    }
}

// MARK: - Row: Location

private var installedInApplications: Bool {
    Bundle.main.bundleURL.path.hasPrefix("/Applications/")
}

private struct LocationRow: View {
    var body: some View {
        let bundle = Bundle.main.bundleURL
        if installedInApplications {
            ChecklistRow(title: "Located in /Applications", detail: bundle.path, state: .ok)
        } else {
            ChecklistRow(
                title: "Move to /Applications",
                detail: "Currently at \(bundle.path). Drag this app to /Applications, then open it from there.",
                state: .needsAction
            ) {
                SetupActionButton("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([bundle])
                }
            }
        }
    }
}

// MARK: - Row: System extension

private struct ExtensionRow: View {
    @ObservedObject var activationManager: SystemExtensionActivationManager
    let canUninstall: Bool

    var body: some View {
        if let pendingReboot = activationManager.pendingReboot {
            ChecklistRow(title: "Restart required", detail: pendingReboot, state: .needsAction)
        } else if activationManager.driverState == .waitingForApproval {
            ChecklistRow(
                title: "Approve Venus Driver",
                detail: "Enable Venus in System Settings → Login Items & Extensions → Driver Extensions.",
                state: .needsAction
            ) {
                SetupActionButton("Open Settings", prominent: true) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SystemExtensions") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        } else if activationManager.requestInFlight {
            ChecklistRow(title: "Driver request in progress", detail: activationManager.statusMessage, state: .pending)
        } else {
            switch activationManager.driverState {
            case .checking:
                ChecklistRow(title: "Checking Driver", detail: "Reading the installed driver from macOS.", state: .pending)
            case .inactive:
                activationRow("Activate Venus Driver", detail: "macOS may ask you to approve the driver in System Settings.")
            case .active:
                ChecklistRow(
                    title: "Venus Driver active",
                    detail: activationManager.extensionIdentifier,
                    state: .ok
                ) {
                    SetupActionButton("Uninstall Driver") { confirmAndDeactivate() }
                        .disabled(!canUninstall)
                }
            case .differentBuild(let version, _):
                ChecklistRow(
                    title: "Replace Venus Driver",
                    detail: "Venus driver \(version) is installed. If macOS keeps that build, uninstall it here, then activate the bundled driver.",
                    state: .needsAction
                ) {
                    HStack {
                        SetupActionButton("Uninstall Driver") { confirmAndDeactivate() }
                            .disabled(!canUninstall)
                        SetupActionButton("Activate", prominent: true) { activationManager.activate() }
                    }
                }
            case .unverified:
                activationRow("Activate Bundled Driver", detail: "Venus could not verify the installed driver.")
            case .uninstalling:
                ChecklistRow(
                    title: "Driver removal pending",
                    detail: "Restart the Mac if macOS requires it to finish removing the driver.",
                    state: .needsAction
                )
            case .waitingForApproval:
                EmptyView()
            }
        }
    }

    private func activationRow(_ title: String, detail: String) -> some View {
        ChecklistRow(title: title, detail: detail, state: .needsAction) {
            SetupActionButton("Activate", prominent: true) { activationManager.activate() }
        }
    }

    private func confirmAndDeactivate() {
        let alert = NSAlert()
        alert.messageText = "Uninstall the Venus driver?"
        alert.informativeText = """
            This will deactivate \(activationManager.extensionIdentifier) and \
            remove it from /Library/SystemExtensions. macOS may require a \
            reboot to finish removing the driver.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            activationManager.deactivate()
        }
    }
}

private struct SetupActionButton: View {
    let title: LocalizedStringKey
    let prominent: Bool
    let action: () -> Void

    init(_ title: LocalizedStringKey, prominent: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.prominent = prominent
        self.action = action
    }

    var body: some View {
        Group {
            if prominent {
                button.buttonStyle(.borderedProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .controlSize(.small)
    }

    private var button: some View {
        Button(action: action) {
            Text(title).lineLimit(1).frame(width: 126)
        }
    }
}

// MARK: - Reusable checklist row

private enum RowState {
    case ok
    case optional
    case needsAction
    case pending
}

private struct ChecklistRow<Trailing: View>: View {
    let title: String
    let detail: String
    let state: RowState
    @ViewBuilder var trailing: () -> Trailing

    init(title: String,
         detail: String,
         state: RowState,
         @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.detail = detail
        self.state = state
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            iconView
                .font(.title3)
                .frame(width: 22, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout).fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            trailing()
        }
    }

    @ViewBuilder
    private var iconView: some View {
        switch state {
        case .ok:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .needsAction:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .optional:
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(.secondary)
        case .pending:
            ProgressView().controlSize(.small)
        }
    }
}

#Preview {
    ContentView()
}
