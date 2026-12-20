import SwiftUI

struct LibraryActivitySettingsView: View {
    @Environment(\.visualRegressionPreservesFixtureState) private var preservesFixtureState
    @Bindable var model: CadenceAppModel
    @AppStorage(CloudCachePolicy.sizeKey) private var cacheLimit = 5
    @AppStorage(CloudCachePolicy.retentionKey) private var cacheRetention = 14
    @State private var cacheBytes: Int64 = 0
    @State private var missingExpanded = false
    @State private var offlineExpanded = false
    @State private var cloudChoice = false
    @State private var macChoice = false

    private var cloud: Bool {
        model.librarySession.location?.usesCloudDrive == true
    }

    private var snapshot: LibraryHealthSnapshot {
        preservesFixtureState ? LibraryHealthSnapshot() : model.libraryHealth.snapshot
    }

    private var isCheckingLibrary: Bool {
        !preservesFixtureState && model.libraryHealth.running
    }

    var body: some View {
        VStack(spacing: SettingsLayoutMetrics.sectionSpacing) {
            inventory
            recovery
            if cloud {
                synchronization
                cache
                offlineDownloads
            }
            linkedFolders
            devices
        }
        .task(id: model.librarySession.location?.packageURL) {
            guard !preservesFixtureState else { return }
            while !Task.isCancelled {
                if cloud {
                    await measureCache(clean: true)
                }
                await model.checkLibraryHealth()
                let interval: Duration = snapshot.pending > 0 ? .seconds(30) : .seconds(120)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
        .onChange(of: cacheLimit) { refreshCachePolicy() }
        .onChange(of: cacheRetention) { refreshCachePolicy() }
        .confirmationDialog("Use the iCloud catalog?", isPresented: $cloudChoice) {
            Button("Use iCloud and Quit") { model.useCloudCatalogAfterRestart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Cadence saves a copy of the Mac catalog. Open Cadence again to use the iCloud catalog.")
        }
        .confirmationDialog("Use this Mac’s catalog?", isPresented: $macChoice) {
            Button("Publish Mac Catalog") { Task { await model.cloudLibrarySync.keepLocalCatalog() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Cadence saves the current iCloud catalog in Catalog Recovery before publishing this Mac’s version.")
        }
        .alert("Library Activity", isPresented: Binding(
            get: { model.libraryHealthActionMessage != nil },
            set: {
                if !$0 {
                    model.libraryHealthActionMessage = nil
                }
            }
        )) {
            Button("OK") { model.libraryHealthActionMessage = nil }
        } message: {
            Text(model.libraryHealthActionMessage ?? "")
        }
    }

    private var recovery: some View {
        SettingsCard(title: String(localized: "Library Backup"), symbol: "externaldrive.badge.timemachine") {
            ViewThatFits(in: .horizontal) {
                HStack { recoveryActions }
                VStack(alignment: .leading) { recoveryActions }
            }
            if model.isMovingLibrary {
                ProgressView().controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var recoveryActions: some View {
        Button("Create Library Backup…") { model.exportLibraryBackup() }
            .disabled(
                model.isMovingLibrary || model.pendingCloudImport
                    || model.importPreviewStage == .importing || model.librarySession.availability != .ready
            )
        Button("Connect Existing Library…") { model.connectExistingLibrary() }
            .disabled(model.isMovingLibrary || model.importPreviewStage == .importing)
        Button("Restore Backup…") { model.restoreLibraryBackup() }
            .disabled(model.isMovingLibrary || model.importPreviewStage == .importing)
    }

    private var inventory: some View {
        SettingsCard(title: String(localized: "File Availability"), symbol: "checkmark.circle") {
            if let date = snapshot.checkedAt {
                LabeledContent("Last Checked") { Text(date, style: .relative) }
            }
            Button("Check Now", systemImage: "arrow.clockwise") {
                guard !preservesFixtureState else { return }
                Task {
                    model.linkedLibrarySources.refresh()
                    if cloud, model.cloudLibrarySync.status == .synced {
                        model.cloudLibrarySync.requestSync()
                    }
                    if cloud {
                        await measureCache(clean: true)
                    }
                    await model.checkLibraryHealth()
                }
            }
            .disabled(isCheckingLibrary)
            if !preservesFixtureState, let error = model.libraryHealth.error {
                Text(error).font(.caption)
            }
            if isCheckingLibrary {
                ProgressView().controlSize(.small)
            }
            LabeledContent("Indexed Tracks", value: snapshot.indexed.formatted())
            LabeledContent("Available on This Mac", value: snapshot.onDevice.formatted())
            if cloud {
                LabeledContent("Uploaded to iCloud", value: snapshot.inCloud.formatted())
                LabeledContent("Awaiting Upload", value: snapshot.pending.formatted())
                LabeledContent("Kept for Offline Use", value: snapshot.pinned.formatted())
            }
            if snapshot.unavailable > 0 {
                LabeledContent("Source Unavailable", value: snapshot.unavailable.formatted())
            }
            if snapshot.missing.isEmpty {
                LabeledContent("Missing Files", value: "0")
            } else {
                DisclosureGroup(isExpanded: $missingExpanded) {
                    ForEach(snapshot.missing.prefix(100)) { track in
                        HStack {
                            Label(track.title, systemImage: "exclamationmark.triangle")
                                .lineLimit(1)
                            Spacer()
                            Button("Locate…") { model.restoreMissingFile(track) }
                        }
                    }
                    if snapshot.missing.count > 100 {
                        Text("Showing the first 100 missing files.").font(.caption).foregroundStyle(.secondary)
                    }
                } label: {
                    LabeledContent("Missing Files", value: snapshot.missing.count.formatted())
                }
            }
        }
    }

    private var offlineDownloads: some View {
        SettingsCard(title: String(localized: "Offline Downloads"), symbol: "arrow.down.circle") {
            if model.cloudOfflineLibrary.selections.isEmpty {
                Text("Use Keep on This Mac to download a track, album, or playlist.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                DisclosureGroup(isExpanded: $offlineExpanded) {
                    ForEach(model.cloudOfflineLibrary.downloadList) { item in
                        LabeledContent(item.title) {
                            Text("\(item.available) of \(item.tracks) available")
                                .foregroundStyle(.secondary)
                            Button("Remove Offline Download") { model.cloudOfflineLibrary.toggle(item.id) }
                        }
                    }
                } label: {
                    LabeledContent("Kept on This Mac", value: model.cloudOfflineLibrary.selections.count.formatted())
                }
                .task(id: offlineExpanded ? model.cloudOfflineLibrary.selections : []) {
                    guard !preservesFixtureState else { return }
                    while offlineExpanded, !Task.isCancelled {
                        await model.cloudOfflineLibrary.refreshDownloadList()
                        do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    }
                }
            }
        }
    }

    private var synchronization: some View {
        SettingsCard(
            title: String(localized: "iCloud Synchronization"),
            symbol: "arrow.triangle.2.circlepath.icloud"
        ) {
            switch model.cloudLibrarySync.status {
            case .idle, .paused:
                Button("Resume Catalog Sync") { model.cloudLibrarySync.requestSync() }
            case .syncing:
                ProgressView("Syncing Library Catalog").controlSize(.small)
                Button("Pause Catalog Sync") { model.cloudLibrarySync.pause() }
            case .synced:
                Label("Library Catalog Synced", systemImage: "checkmark.icloud")
            case .conflict:
                Label("Catalog versions differ", systemImage: "exclamationmark.icloud")
                HStack {
                    Button("Use This Mac’s Catalog…") { macChoice = true }
                    Button("Use iCloud Catalog…") { cloudChoice = true }
                }
            case let .failed(message):
                Text(message).font(.caption).foregroundStyle(.secondary)
                Button("Retry Catalog Sync") { model.cloudLibrarySync.requestSync() }
            }
            if let date = model.cloudLibrarySync.lastSyncedAt {
                LabeledContent("Last Catalog Sync") { Text(date, style: .relative) }
            }
            if model.isResumingCloudImport || model.managedImportProgress?.phase == .uploading {
                ProgressView("Uploading to iCloud Drive").controlSize(.small)
                Button("Pause Import") { model.pausePendingCloudImport() }
            } else if model.pendingCloudImport {
                Button("Resume iCloud Import") { model.startPendingCloudImport() }
                    .disabled(model.isMovingLibrary || model.importPreviewStage == .importing)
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

    private var linkedFolders: some View {
        SettingsCard(title: String(localized: "Linked Folders"), symbol: "folder.badge.plus") {
            Button("Connect Music Folder…") { model.chooseLinkedFolder() }
                .disabled(model.isMovingLibrary || model.importPreviewStage == .importing)
            ForEach(model.linkedLibrarySources.folders) { folder in
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent(folder.name) {
                        if model.linkedLibrarySources.roots[folder.id] == nil {
                            Button("Reconnect…") { model.chooseLinkedFolder(replacing: folder.id) }
                        } else {
                            Button("Disconnect") { model.disconnectLinkedFolder(folder.id) }
                        }
                    }
                    if let error = model.linkedLibrarySources.errors[folder.id] {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

extension LibraryActivitySettingsView {
    private var cache: some View {
        SettingsCard(title: String(localized: "Playback Cache"), symbol: "internaldrive") {
            LabeledContent(
                "Temporary Cache",
                value: ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
            )
            Picker("Cache Limit", selection: $cacheLimit) {
                ForEach(CloudCachePolicy.sizeChoices, id: \.self) { size in
                    Text("\(size) GB").tag(size)
                }
            }
            Picker("Remove Cached Files After", selection: $cacheRetention) {
                ForEach(CloudCachePolicy.retentionChoices, id: \.self) { days in
                    Text("\(days) days").tag(days)
                }
            }
            Text("""
            Cadence clears temporary copies based on when they were last played. \
            Offline downloads are kept separately. macOS manages its own iCloud Drive cache.
            """)
            .font(.caption)
            .foregroundStyle(.secondary)
            Button("Clear Temporary Cache") {
                Task {
                    _ = try? await CloudPlaybackCache.shared.clean(clearing: true)
                    await measureCache()
                    await model.checkLibraryHealth()
                }
            }
        }
    }

    @ViewBuilder
    private var devices: some View {
        if cloud {
            SettingsCard(
                title: String(localized: "Library Devices"),
                symbol: "laptopcomputer.and.iphone"
            ) {
                if snapshot.devices.isEmpty {
                    Text("Device activity appears after a library check.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshot.devices) { device in
                    VStack(alignment: .leading, spacing: 5) {
                        Label(
                            device.id == snapshot.currentDeviceID ? String(localized: "This Mac") : device.name,
                            systemImage: "laptopcomputer"
                        )
                        HStack {
                            Text("\(device.indexed) indexed")
                            Text("\(device.available) available")
                            Spacer()
                            Text(device.lastSeen, style: .relative)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func refreshCachePolicy() {
        guard !preservesFixtureState else { return }
        Task { await measureCache(clean: true) }
    }

    private func measureCache(clean: Bool = false) async {
        if clean {
            _ = try? await CloudPlaybackCache.shared.clean()
        }
        cacheBytes = await (try? CloudPlaybackCache.shared.bytesOnDisk()) ?? 0
    }
}
