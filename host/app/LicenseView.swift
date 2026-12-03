// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

import SwiftUI

struct LicenseCatalog {
    struct Document: Identifiable {
        let id: String
        let group: String
        let title: String
        let url: URL
    }

    let documents: [Document]

    init(directory: URL) {
        let files = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var documents: [Document] = []
        while let url = files?.nextObject() as? URL {
            guard let type = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  type.isSymbolicLink == false, type.isRegularFile == true else { continue }
            let components = url.pathComponents.dropFirst(directory.pathComponents.count)
            guard !components.isEmpty, !components.contains("QEMU-build"),
                  !(components.first == "qemu" && (components.contains("patches") || components.contains("pm")))
            else { continue }
            documents.append(Document(
                id: components.joined(separator: "/"),
                group: components.count > 1 ? components.dropLast().joined(separator: " / ") : "Venus vGPU",
                title: url.lastPathComponent,
                url: url
            ))
        }
        self.documents = documents.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}

struct LicenseView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selected: String?
    @State private var query = ""
    @State private var text = ""
    private let catalog: LicenseCatalog

    init(bundle: Bundle = .main) {
        let resources = bundle.resourceURL ?? bundle.bundleURL
        let directory = resources.appendingPathComponent("OpenSourceLicenses", isDirectory: true)
        catalog = LicenseCatalog(directory: directory)
    }

    private var documents: [LicenseCatalog.Document] {
        query.isEmpty ? catalog.documents : catalog.documents.filter { $0.id.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Licenses and Notices").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    TextField("Find a license", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .padding(10)
                    List(selection: $selected) {
                        ForEach(documents) { document in
                            VStack(alignment: .leading) {
                                Text(document.title)
                                Text(document.group)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(document.id)
                        }
                    }
                }
                .frame(minWidth: 230, idealWidth: 265)
                ScrollView {
                    Text(text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .frame(minWidth: 450)
            }
        }
        .frame(width: 820, height: 580)
        .onAppear { selected = catalog.documents.first(where: { $0.id == "NOTICE" })?.id ?? catalog.documents.first?.id }
        .onChange(of: selected, initial: true) { _, id in
            guard let document = catalog.documents.first(where: { $0.id == id }) else {
                text = catalog.documents.isEmpty ? "No license documents are installed." : "Select a document to read it."
                return
            }
            do {
                text = String(decoding: try Data(contentsOf: document.url), as: UTF8.self)
            } catch {
                text = "Could not read \(document.title)."
            }
        }
    }
}
