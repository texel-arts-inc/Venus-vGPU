// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

import CryptoKit
import Darwin
import Foundation
import SwiftUI

private final class NVIDIADownloadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = request.url?.scheme == "https" && request.url?.host == "download.nvidia.com"
        completionHandler(allowed ? request : nil)
    }
}

@MainActor
final class NVIDIASetup: ObservableObject {
    struct Release: Decodable {
        let version: String
        let archive: URL
        let archiveSHA256: String
        let licenseSHA256: String
        let archiveSize: UInt64
    }

    let release: Release?
    @Published private(set) var agreement: String?
    @Published private(set) var busy = false
    @Published private(set) var ready = false
    @Published private(set) var hasCachedDriver = false
    @Published private(set) var status = ""
    @Published private(set) var checkingUpdate = false
    @Published private(set) var updateStatus = ""
    @Published var showingAgreement = false

    private let network = URLSession(configuration: .ephemeral,
                                     delegate: NVIDIADownloadDelegate(), delegateQueue: nil)
    private static let resources = URL(fileURLWithPath: "/Library/Frameworks/Venus.framework/Resources/MicroVM", isDirectory: true)

    private static let homeURL = FileManager.default.homeDirectoryForCurrentUser
    private static let supportComponents = ["Library", "Application Support", "Venus vGPU"]
    private static let supportURL = supportComponents.reduce(homeURL) { directory, component in
        directory.appendingPathComponent(component, isDirectory: true)
    }
    private static let archiveName = "nvidia-driver.raw"
    private static let receiptName = "nvidia-driver.accepted"
    private static let archiveURL = supportURL.appendingPathComponent(archiveName)
    private static let receiptURL = supportURL.appendingPathComponent(receiptName)

    init() {
        let manifestURL = Self.resources.appendingPathComponent("nvidia-driver.json")
        let data = try? Data(contentsOf: manifestURL)
        release = data.flatMap { try? JSONDecoder().decode(Release.self, from: $0) }
        refreshCacheState()
    }

    private func refreshCacheState() {
        let files = FileManager.default
        hasCachedDriver = files.fileExists(atPath: Self.archiveURL.path)
            || files.fileExists(atPath: Self.receiptURL.path)
        guard let release, let data = try? Data(contentsOf: Self.receiptURL) else {
            ready = false
            return
        }
        ready = String(decoding: data, as: UTF8.self) == Self.receipt(for: release)
            && (try? Self.archiveURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                == Self.paddedSize(release.archiveSize)
    }

    func uninstallDriver() throws {
        guard !busy, !checkingUpdate else { throw SetupError.driverInUse }
        defer { refreshCacheState() }
        try withInactiveCache(allowMissing: true) { directory in
            for name in [Self.archiveName, Self.receiptName] {
                if unlinkat(directory, name, 0) != 0 && errno != ENOENT { throw Self.fileError() }
            }
        }
        status = ""
        updateStatus = ""
    }

    private func withInactiveCache(allowMissing: Bool = false, action: (Int32) throws -> Void) throws {
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var directory = open(Self.homeURL.path, directoryFlags)
        guard directory >= 0 else { throw Self.fileError() }
        defer { close(directory) }
        for component in Self.supportComponents {
            let child = openat(directory, component, directoryFlags)
            if child < 0 {
                if allowMissing && errno == ENOENT { return }
                throw Self.fileError()
            }
            close(directory)
            directory = child
        }

        // The launcher holds this lock until the VM and its disk handles are closed.
        let lock = openat(directory, "manager.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Self.fileError() }
        defer { close(lock) }
        if flock(lock, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK { throw SetupError.driverInUse }
            throw Self.fileError()
        }

        try action(directory)
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func receipt(for release: Release) -> String { "\(release.licenseSHA256)\n\(release.archiveSHA256)\n" }

    nonisolated private static func paddedSize(_ size: UInt64) -> Int {
        Int((size + 511) / 512 * 512)
    }

    private func checkDownload(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.scheme == "https", http.url?.host == "download.nvidia.com" else {
            throw SetupError.unexpectedResponse
        }
    }

    func showAgreement(redownload: Bool = false) {
        guard release != nil, !ready || redownload else { return }
        showingAgreement = true
        loadAgreement()
    }

    func loadAgreement() {
        guard let release, agreement == nil, !busy else { return }
        do {
            let data = try Data(contentsOf: Self.resources.appendingPathComponent("nvidia-driver-license.txt"))
            guard Self.hex(SHA256.hash(data: data)) == release.licenseSHA256,
                  let text = String(data: data, encoding: .utf8) else { throw SetupError.checksum }
            agreement = text
            status = ""
        } catch {
            status = error.localizedDescription
        }
    }

    func acceptAndDownload() async {
        guard let release, agreement != nil, !busy else { return }
        busy = true
        status = "Downloading NVIDIA \(release.version)…"
        defer {
            refreshCacheState()
            busy = false
        }
        do {
            guard release.archive.scheme == "https", release.archive.host == "download.nvidia.com",
                  release.archive.user == nil, release.archive.password == nil
            else { throw SetupError.unexpectedResponse }
            let (download, response) = try await network.download(from: release.archive)
            try checkDownload(response)
            try FileManager.default.createDirectory(at: Self.supportURL, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let staged = Self.supportURL.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: download, to: staged)
            defer { try? FileManager.default.removeItem(at: staged) }
            try await Task.detached(priority: .userInitiated) { try Self.verifyAndPad(staged, release: release) }.value
            try withInactiveCache { directory in
                guard renameat(directory, staged.lastPathComponent, directory, Self.archiveName) == 0 else {
                    throw Self.fileError()
                }
                try Data(Self.receipt(for: release).utf8).write(to: Self.receiptURL, options: .atomic)
            }
            status = ""
            showingAgreement = false
        } catch {
            status = error.localizedDescription
        }
    }

    func checkForUpdates() async {
        guard let release, !checkingUpdate else { return }
        guard let index = URL(string: "https://download.nvidia.com/XFree86/Linux-aarch64/") else { return }
        checkingUpdate = true
        defer { checkingUpdate = false }
        do {
            let (data, response) = try await network.data(from: index)
            try checkDownload(response)
            let html = String(decoding: data, as: UTF8.self)
            let pattern = #/href=['"]([0-9]+\.[0-9]+\.[0-9]+)\/['"]/#
            let versions = html.matches(of: pattern).map { String($0.1) }
            guard let newest = versions.max(by: { $0.compare($1, options: .numeric) == .orderedAscending })
            else { throw SetupError.unexpectedResponse }
            if newest.compare(release.version, options: .numeric) == .orderedDescending {
                updateStatus = "NVIDIA \(newest) is available. Update Venus to a build with matching kernel modules before switching drivers."
            } else {
                updateStatus = "NVIDIA \(release.version) is current."
            }
        } catch {
            updateStatus = error.localizedDescription
        }
    }

    nonisolated private static func hex(_ hash: SHA256.Digest) -> String {
        hash.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func verifyAndPad(_ url: URL, release: Release) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        guard try file.seekToEnd() == release.archiveSize else { throw SetupError.checksum }
        try file.seek(toOffset: 0)
        var hash = SHA256()
        while let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty { hash.update(data: block) }
        guard hex(hash.finalize()) == release.archiveSHA256 else { throw SetupError.checksum }
        try file.truncate(atOffset: UInt64(paddedSize(release.archiveSize)))
    }

    private enum SetupError: LocalizedError {
        case unexpectedResponse, checksum, driverInUse

        var errorDescription: String? {
            switch self {
            case .unexpectedResponse: "NVIDIA’s server did not return the requested file."
            case .checksum: "The NVIDIA file did not match this release’s checksum."
            case .driverInUse: "Stop Venus before changing the downloaded driver."
            }
        }
    }
}

struct NVIDIAAgreementView: View {
    @ObservedObject var setup: NVIDIASetup

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("NVIDIA Driver License Agreement").font(.headline)
            if let agreement = setup.agreement {
                ScrollView {
                    Text(agreement).font(.system(.body, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !setup.status.isEmpty { Text(setup.status).font(.callout) }
            if setup.busy { ProgressView().controlSize(.small) }
            HStack {
                Button("Close") { setup.showingAgreement = false }.disabled(setup.busy)
                Spacer()
                if setup.agreement == nil {
                    Button("Retry") { setup.loadAgreement() }.disabled(setup.busy)
                } else {
                    Button("Accept and Download") { Task { await setup.acceptAndDownload() } }
                        .buttonStyle(.borderedProminent).disabled(setup.busy)
                }
            }
        }
        .padding(20)
        .frame(width: 650, height: 510)
        .interactiveDismissDisabled(setup.busy)
    }
}
