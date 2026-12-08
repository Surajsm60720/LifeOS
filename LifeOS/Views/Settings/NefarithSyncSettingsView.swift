import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Settings › Nefarith. Sync is a shared folder, not a server.
struct NefarithSyncSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @AppStorage(NefarithSync.enabledKey) private var isEnabled = false

    @State private var showingFolderPicker = false
    @State private var folderName: String?
    @State private var folderPath: String?
    @State private var folderConfigured = false
    @State private var lastExport: Date?
    @State private var lastApply: Date?
    @State private var lastError: String?
    @State private var receipts: [NefarithReceipt] = []
    @State private var sandboxWarning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Sync", isOn: $isEnabled)
                        .disabled(!folderConfigured && !isEnabled)
                } footer: {
                    Text("When sync is on, LifeOS writes snapshot.json into the folder you pick. Nefarith reads that file. It never opens the LifeOS database.")
                }

                Section {
                    LabeledContent("Folder") {
                        Text(folderName ?? "Not set")
                            .foregroundStyle(folderConfigured ? LifeOSTheme.softText : Color.orange)
                    }

                    if let folderPath {
                        Text(folderPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }

                    Button(folderConfigured ? "Change Folder" : "Choose Folder…") {
                        showingFolderPicker = true
                    }

                    if folderConfigured {
                        Button("Remove Folder", role: .destructive) {
                            NefarithSync.clearFolder()
                            isEnabled = false
                            refresh()
                        }
                    }
                } header: {
                    Text("Folder")
                } footer: {
                    Text(sandboxWarning
                         ? "This folder is inside the app. Pick iCloud Drive/LifeOS so the companion on your Mac can see it."
                         : "Use the same folder on the Mac, usually iCloud Drive/LifeOS.")
                }

                Section {
                    LabeledContent("Last export", value: lastExport.map(BackupFormatting.full) ?? "Never")
                    LabeledContent("Last apply", value: lastApply.map(BackupFormatting.full) ?? "Never")
                    if let lastError {
                        Label(lastError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("Status")
                }

                Section {
                    if receipts.isEmpty {
                        Text("No changes from Nefarith yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(receipts) { receipt in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(receipt.entryTitle)
                                Text("\(receipt.status == .applied ? "Applied" : "Rejected") · \(BackupFormatting.full(receipt.createdAt))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if receipt.status == .rejected, !receipt.reason.isEmpty {
                                    Text(receipt.reason)
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Recent changes")
                } footer: {
                    Text("Dismissing the card does not undo the change. Edit the event in LifeOS if you want it different.")
                }
            }
            .navigationTitle("Nefarith")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .tint(LifeOSTheme.accent)
            .preferredColorScheme(.dark)
            .fileImporter(
                isPresented: $showingFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                handleFolder(result)
            }
            .onChange(of: isEnabled) { _, enabled in
                guard enabled else { return }
                NefarithSync.exportNow(modelContext: modelContext)
                refresh()
            }
            .onAppear(perform: refresh)
        }
    }

    private func refresh() {
        folderName = NefarithSync.folderName
        folderPath = NefarithSync.folderPath
        folderConfigured = NefarithSync.isConfigured
        lastExport = NefarithSync.lastExport
        lastApply = NefarithSync.lastApply
        lastError = NefarithSync.lastError
        receipts = NefarithSync.receipts
        if folderConfigured, let url = try? NefarithSync.resolve() {
            sandboxWarning = BackupDestination.isInsideAppSandbox(url)
        } else {
            sandboxWarning = false
        }
    }

    private func handleFolder(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            lastError = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try NefarithSync.store(url: url)
                if isEnabled {
                    NefarithSync.exportNow(modelContext: modelContext)
                }
            } catch {
                lastError = error.localizedDescription
            }
            refresh()
        }
    }
}
