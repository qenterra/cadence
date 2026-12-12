import AppKit
import SwiftUI

struct ManagedLibrarySettingsCard: View {
    @Bindable var model: CadenceAppModel
    let openDestination: ((NavigationDestination) -> Void)?
    @State private var libraryStorageSize = "Calculating…"
    @State private var isDeleteConfirmationPresented = false

    private var store: LibraryStore {
        model.librarySession.store
    }

    init(
        model: CadenceAppModel,
        openDestination: ((NavigationDestination) -> Void)? = nil
    ) {
        self.model = model
        self.openDestination = openDestination
    }

    var body: some View {
        SettingsCard(
            title: "Storage",
            symbol: "externaldrive"
        ) {
            storageMode
            libraryDetails
            libraryActions
            deletionAction
            relocationProgress
            cloudStatus
        }
        .task(id: "\(libraryPath)|\(model.libraryResetRevision)") {
            libraryStorageSize = await LibraryPackageSize.formatted(
                at: model.librarySession.location?.packageURL
            )
        }
        .confirmationDialog(
            "Delete your library?",
            isPresented: $isDeleteConfirmationPresented
        ) {
            Button("Delete Library", role: .destructive) {
                Task { await model.deleteEntireManagedLibrary() }
            }
            .cadenceActionTint(.destructive)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Playback will stop and the Cadence folder will move to Trash. You can recover it there."
            )
        }
        .alert(
            "Library deleted",
            isPresented: Binding(
                get: { model.libraryResetNotice != nil },
                set: {
                    if !$0 {
                        model.dismissLibraryResetNotice()
                    }
                }
            )
        ) {
            Button("Done", role: .cancel) {
                model.dismissLibraryResetNotice()
            }
        } message: {
            Text(
                model.libraryResetNotice
                    ?? "Your previous library is in Trash."
            )
        }
    }

    private var usesCloudDrive: Bool {
        model.librarySession.location?.usesCloudDrive == true
    }

    private var storageMode: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Library Storage", selection: Binding(
                get: { usesCloudDrive },
                set: { cloud in
                    if cloud != usesCloudDrive { model.chooseLibraryLocation(cloud: cloud) }
                }
            )) {
                Text("On This Mac").tag(false)
                Text("iCloud Drive").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(model.isMovingLibrary || model.isResumingCloudImport || model.importPreviewStage == .importing)
            Text(usesCloudDrive
                ? String(localized: "Media and playlists are saved in Cadence Library. Music downloads when you play it.")
                : String(localized: "Media and playlists are stored on this Mac. Changing storage moves the managed library."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var cloudStatus: some View {
        if usesCloudDrive {
            switch model.cloudLibrarySync.status {
            case .idle:
                EmptyView()
            case .syncing:
                ProgressView("Syncing Library Catalog")
                    .controlSize(.small)
            case .synced:
                Label("Library Catalog Synced", systemImage: "checkmark.icloud")
            case let .failed(message):
                Text(message).font(.caption).foregroundStyle(.secondary)
                Button("Retry Catalog Sync") { model.cloudLibrarySync.requestSync() }
            }
            if model.pendingCloudImport {
                Button("Resume iCloud Import") { Task { await model.resumePendingCloudImport() } }
                    .disabled(model.isMovingLibrary || model.isResumingCloudImport || model.importPreviewStage == .importing)
            }
            if model.isResumingCloudImport {
                ProgressView("Uploading to iCloud Drive").controlSize(.small)
            }
            if let message = model.cloudImportRecoveryMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if let message = model.cloudOfflineLibrary.status {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if model.cloudOfflineLibrary.canRetry {
                Button("Retry Offline Downloads") { model.cloudOfflineLibrary.refresh() }
            }
        }
    }

    @ViewBuilder
    private var libraryDetails: some View {
        LabeledContent("Location") {
            Text(libraryPath)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        LabeledContent("Tracks") {
            Text(store.catalogCounts.liveTrackCount.formatted())
        }
        LabeledContent("In Trash") {
            Text(store.catalogCounts.trashedTrackCount.formatted())
        }
        LabeledContent("Size on Disk") {
            Text(libraryStorageSize)
                .monospacedDigit()
        }
    }

    private var libraryActions: some View {
        HStack {
            Button("Import Music…", systemImage: "folder.badge.plus") {
                navigate(to: .importMusic)
            }
            Button("View Trash", systemImage: "trash") {
                navigate(to: .trash)
            }
            Button("Move Library…", systemImage: "externaldrive.badge.plus") {
                model.chooseLibraryLocation()
            }
            .disabled(model.isMovingLibrary || model.isResumingCloudImport || model.importPreviewStage == .importing)
            Button("Show in Finder", systemImage: "folder") {
                guard let packageURL = model.librarySession.location?.packageURL else {
                    return
                }
                let revealURL = usesCloudDrive ? packageURL.deletingLastPathComponent() : packageURL
                NSWorkspace.shared.activateFileViewerSelecting([revealURL])
            }
            .disabled(model.librarySession.location == nil)
        }
    }

    @ViewBuilder
    private var deletionAction: some View {
        if !usesCloudDrive {
            VStack(alignment: .leading, spacing: 6) {
                Button(
                    "Delete Library…",
                    systemImage: "trash.slash",
                    role: .destructive
                ) {
                    isDeleteConfirmationPresented = true
                }
                .cadenceActionTint(.destructive)
                .disabled(
                    model.librarySession.location == nil
                        || model.isMovingLibrary
                        || model.isResettingLibrary
                )

                Text("Moves the Cadence folder to Trash without touching the files you originally imported.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var relocationProgress: some View {
        if let progress = model.libraryRelocationProgress {
            VStack(alignment: .leading, spacing: 6) {
                Text(progress.phase.title)
                    .font(.callout.weight(.medium))
                if let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(progress.label)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var libraryPath: String {
        model.librarySession.location?.packageURL.path
            ?? "~/Music/Cadence"
    }

    private func navigate(to destination: NavigationDestination) {
        if let openDestination {
            openDestination(destination)
        } else {
            model.requestNavigationDestination(destination)
        }
    }
}
