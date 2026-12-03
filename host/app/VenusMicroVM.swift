import AppKit
import Foundation
import SwiftUI

@MainActor
final class VenusMicroVM: ObservableObject {
    static let shared = VenusMicroVM()

    struct GPU: Identifiable, Sendable {
        let id: String
        let vendor: UInt32
        let device: String
        let busy: Bool
        let supported: Bool
        let needsNVIDIADownload: Bool
        let offersProprietaryNVIDIA: Bool

        var label: String {
            let company = switch vendor {
            case 0x10de: "NVIDIA"
            case 0x1002: "AMD"
            case 0x8086: "Intel"
            default: "PCI display controller"
            }
            let suffix = supported ? "" : " · driver unavailable"
            return "\(company) \(device.uppercased()) · \(id)\(suffix)"
        }
    }

    private final class Session {
        let process = Process()
        let output = Pipe()
        var pending = Data()
    }

    @Published private(set) var status = "Waiting for DriverKit."
    @Published private(set) var gpus: [GPU] = []
    @Published private(set) var readyGPUs: Set<String> = []
    @Published private(set) var running = false
    @Published private(set) var disconnecting = false
    private(set) var gpuReleaseConfirmed = false
    private var sessions: [String: Session] = [:]
    private var releaseChecks: [String] = []
    private var driverActive = false
    private var scanning = false

    private var helper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/venus-vgpud")
    }

    func driverChanged(active: Bool) {
        driverActive = active
        if !active {
            stop()
            gpus = []
            status = "Waiting for DriverKit."
        } else {
            if !running && !disconnecting { status = "Start Venus when the GPUs are connected." }
            refreshGPUs()
        }
    }

    func refreshGPUs() {
        guard driverActive, !scanning else { return }
        scanning = true
        Task {
            defer { scanning = false }
            let result = await Self.runHelper(helper, ["--list-gpus"])
            guard driverActive else { return }
            gpus = result?.split(separator: "\n").compactMap { line in
                let fields = line.split(separator: "\t")
                guard fields.count == 5, let vendor = UInt32(fields[1], radix: 16) else { return nil }
                return GPU(id: String(fields[0]), vendor: vendor, device: String(fields[2]), busy: fields[3] == "busy",
                           supported: fields[4] != "unsupported", needsNVIDIADownload: fields[4] == "download",
                           offersProprietaryNVIDIA: fields[4] == "choice")
            }.sorted { $0.id < $1.id } ?? []
        }
    }

    func start(nvidiaReady: Bool, useProprietaryNVIDIA: Bool) {
        guard driverActive, sessions.isEmpty, !disconnecting else { return }
        let available = gpus.filter { !$0.busy && $0.supported && (!$0.needsNVIDIADownload || nvidiaReady) }
        guard !available.isEmpty else {
            status = gpus.contains(where: { !$0.busy && $0.needsNVIDIADownload }) && !nvidiaReady
                ? "Download the NVIDIA driver to start the NVIDIA GPU."
                : "No compatible external GPU is available."
            return
        }
        for (slot, gpu) in available.prefix(4).enumerated() {
            launch(gpu, slot: slot, proprietaryNVIDIA: gpu.offersProprietaryNVIDIA && nvidiaReady && useProprietaryNVIDIA)
        }
        running = !sessions.isEmpty
        if running { status = "Starting Venus on \(sessions.count) external GPU(s)…" }
    }

    private func launch(_ gpu: GPU, slot: Int, proprietaryNVIDIA: Bool) {
        let session = Session()
        let process = session.process
        let reader = session.output.fileHandleForReading
        process.executableURL = helper
        process.arguments = ["--gpu", gpu.id, "--slot", String(slot)] +
            (proprietaryNVIDIA ? ["--proprietary-nvidia"] : [])
        process.standardOutput = session.output
        process.standardError = session.output
        reader.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                DispatchQueue.main.async {
                    guard let self, self.sessions[gpu.id]?.process === process else { return }
                    self.receive(data, gpu: gpu.id)
                }
            }
        }
        process.terminationHandler = { [weak self] process in
            let result = process.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.sessions[gpu.id]?.process === process else { return }
                self.sessions[gpu.id] = nil
                self.readyGPUs.remove(gpu.id)
                self.running = !self.sessions.isEmpty
                if self.disconnecting && !self.running {
                    Task { await self.checkDriverRelease() }
                } else if result != 0 && !self.disconnecting {
                    self.status = "Venus on \(gpu.id) exited. See the guest and QEMU logs in Application Support/Venus vGPU."
                }
            }
        }
        do {
            try process.run()
            sessions[gpu.id] = session
        } catch {
            reader.readabilityHandler = nil
            status = "Could not launch Venus on \(gpu.id): \(error.localizedDescription)"
        }
    }

    @discardableResult
    func stop() -> Bool {
        guard !sessions.isEmpty, !disconnecting else { return false }
        gpuReleaseConfirmed = false
        releaseChecks = Array(sessions.keys)
        disconnecting = true
        status = "Stopping Venus and releasing the external GPUs…"
        for session in sessions.values where session.process.isRunning { session.process.terminate() }
        return true
    }

    private func checkDriverRelease() async {
        defer { disconnecting = false }
        for _ in 0..<20 {
            var idle = true
            for gpu in releaseChecks {
                if await Self.runHelper(helper, ["--probe", gpu]) == nil { idle = false }
            }
            if idle {
                gpuReleaseConfirmed = true
                status = "GPU(s) released. You can unplug the enclosures."
                refreshGPUs()
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        status = "Could not confirm GPU release. Keep the enclosures connected."
    }

    nonisolated static func runHelper(_ helper: URL, _ arguments: [String]) async -> String? {
        await Task.detached {
            let probe = Process()
            let output = Pipe()
            probe.executableURL = helper
            probe.arguments = arguments
            probe.standardOutput = output
            probe.standardError = FileHandle.nullDevice
            do {
                try probe.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                probe.waitUntilExit()
                return probe.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
            } catch {
                return nil
            }
        }.value
    }

    private func receive(_ data: Data, gpu: String) {
        guard let session = sessions[gpu] else { return }
        session.pending.append(data)
        while let newline = session.pending.firstIndex(of: 10) {
            let line = String(decoding: session.pending[..<newline], as: UTF8.self)
            session.pending.removeSubrange(...newline)
            if disconnecting {
                if line.hasPrefix("QEMU has not released") { status = "\(gpu) · \(line)" }
                continue
            }
            if line == "Venus vGPU ready" {
                readyGPUs.insert(gpu)
                let ready = readyGPUs.count
                status = ready == sessions.count ? "Venus vGPU ready" : "\(ready) of \(sessions.count) external GPUs ready"
            } else if !line.isEmpty && !line.hasPrefix("Starting the Venus microVM") {
                status = "\(gpu) · \(line)"
            }
        }
    }
}
