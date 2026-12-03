// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

import Foundation
import SwiftUI

@MainActor
final class VulkanDevices: ObservableObject {
    struct Device: Identifiable {
        let id: String
        let label: String
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var preferred = ""
    @Published private(set) var status = ""
    @Published private(set) var scanning = false
    private var refreshPending = false

    private static let preference = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Venus vGPU/default-vulkan-device")

    init() {
        preferred = (try? String(contentsOf: Self.preference, encoding: .utf8))?
            .trimmingCharacters(in: .newlines) ?? ""
    }

    func refresh() {
        if scanning {
            refreshPending = true
            return
        }
        scanning = true
        status = ""
        Task {
            defer {
                scanning = false
                if refreshPending {
                    refreshPending = false
                    refresh()
                }
            }
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/venus-vulkan-devices")
            let result = await VenusMicroVM.runHelper(helper, [])
            var seen = Set<String>()
            devices = result?.split(separator: "\n").compactMap { line in
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 3, fields[0].count == 64 else { return nil }
                let id = String(fields[0])
                guard id.contains(where: { $0 != "0" }), seen.insert(id).inserted else { return nil }
                return Device(id: id, label: fields[2].isEmpty ? String(fields[1]) : "\(fields[1]) (\(fields[2]))")
            } ?? []
            if devices.isEmpty { status = "No Vulkan devices are available." }
        }
    }

    func select(_ id: String) {
        let files = FileManager.default
        do {
            if id.isEmpty {
                if files.fileExists(atPath: Self.preference.path) { try files.removeItem(at: Self.preference) }
            } else {
                try files.createDirectory(at: Self.preference.deletingLastPathComponent(),
                                          withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                try Data((id + "\n").utf8).write(to: Self.preference, options: .atomic)
            }
            preferred = id
            status = ""
        } catch {
            status = "Could not save the Vulkan device preference. \(error.localizedDescription)"
        }
    }
}
