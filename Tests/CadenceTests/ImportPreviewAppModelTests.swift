@testable import Cadence
import Foundation
import Testing

@MainActor
struct ImportPreviewAppModelTests {
    @Test("Preview lifecycle stays deterministic and in memory")
    func lifecycle() {
        let model = CadenceAppModel.testFixture()

        model.startImportPreview()
        #expect(model.importPreviewStage == .scanning)

        model.completeImportPreviewScan()
        #expect(model.importPreviewStage == .review)
        #expect(!model.selectedImportCandidateIDs.isEmpty)

        model.beginImportPreview()
        #expect(model.importPreviewStage == .importing)

        model.completeImportPreview()
        #expect(model.importPreviewStage == .complete)
    }

    @Test("Cancel returns scanning to an empty preview")
    func cancel() {
        let model = CadenceAppModel.testFixture()

        model.startImportPreview()
        model.cancelImportPreviewScan()

        #expect(model.importPreviewStage == .empty)
        #expect(model.selectedImportCandidateIDs.isEmpty)
    }

    @Test("Unsupported import notice survives beside review and can be dismissed")
    func unsupportedNotice() {
        let model = CadenceAppModel.testFixture()
        model.applyImportCoordinatorState(
            .review(
                [],
                unsupportedFiles: [
                    SourceScanner.UnsupportedFile(
                        url: URL(fileURLWithPath: "/tmp/demo.xyz"),
                        relativePath: "demo.xyz"
                    ),
                ]
            )
        )

        #expect(model.importPreviewStage == .review)
        #expect(model.unsupportedImportMessage?.contains("demo.xyz") == true)

        model.clearUnsupportedImportNotice()
        #expect(model.unsupportedImportMessage == nil)
    }

    @Test("Review tabs expose their own canonical candidates")
    func reviewTabs() {
        let model = CadenceAppModel.testFixture()
        model.showImportPreviewStage(.review)

        #expect(
            model.visibleImportCandidates.allSatisfy {
                $0.classification.reviewCategory == .ready
            }
        )

        model.selectImportReviewCategory(.duplicates)

        #expect(
            model.visibleImportCandidates.allSatisfy {
                $0.classification.reviewCategory == .duplicates
            }
        )
    }

    @Test("Select All targets only eligible candidates in the active tab")
    func selectAll() {
        let model = CadenceAppModel.testFixture()
        model.showImportPreviewStage(.review)
        model.selectImportReviewCategory(.duplicates)

        model.selectAllImportCandidates()

        #expect(
            model.selectedImportCandidateIDs == Set(["possible-afterimage"])
        )
    }

    @Test("Inclusion ignores exact duplicates and blocking issues")
    func inclusionSafety() {
        let model = CadenceAppModel.testFixture()

        model.toggleImportCandidateInclusion("exact-night-drive")
        model.toggleImportCandidateInclusion("unsupported-demo")
        model.toggleImportCandidateInclusion("possible-afterimage")

        #expect(
            !model.includedImportCandidateIDs.contains("exact-night-drive")
        )
        #expect(!model.includedImportCandidateIDs.contains("unsupported-demo"))
        #expect(model.includedImportCandidateIDs.contains("possible-afterimage"))
    }

    @Test("Summary derives from included candidates")
    func summary() {
        let model = CadenceAppModel.testFixture()
        let initialSummary = model.importPreviewSummary

        model.toggleImportCandidateInclusion("possible-afterimage")
        let updatedSummary = model.importPreviewSummary

        #expect(
            updatedSummary.importedTrackCount
                == initialSummary.importedTrackCount + 1
        )
        #expect(
            updatedSummary.importedSizeInBytes
                == initialSummary.importedSizeInBytes + 104_000_000
        )
    }

    @Test("Replacing import review candidates updates visible rows, range order, and summary")
    func replacementUpdatesReviewProjection() {
        let model = CadenceAppModel.testFixture()
        let original = model.importCandidates
        let reversedReady = Array(original.filter {
            $0.classification == .ready
        }.reversed())
        let duplicates = original.filter {
            $0.classification.reviewCategory == .duplicates
        }
        let readyIDs = reversedReady.map(\.id)

        model.showImportPreviewStage(.review)
        _ = model.importPreviewSummary

        model.importCandidates = reversedReady + duplicates
        #expect(model.visibleImportCandidates.map(\.id) == readyIDs)
        #expect(model.importCandidateCount(in: .ready) == readyIDs.count)
        #expect(model.importCandidateCount(in: .issues) == 0)
        #expect(model.importPreviewSummary.importedTrackCount == readyIDs.count)
        #expect(model.importPreviewSummary.issueCount == 0)

        guard let first = readyIDs.first, let last = readyIDs.last else {
            Issue.record("Expected ready fixture rows")
            return
        }
        model.updateImportCandidateSelection(.replace, candidateID: first)
        model.updateImportCandidateSelection(.range, candidateID: last)
        #expect(model.selectedImportCandidateIDs == Set(readyIDs))
        model.updateImportCandidateSelection(.toggle, candidateID: first)
        #expect(model.importSelectionAnchorID == readyIDs.dropFirst().first)

        model.selectImportReviewCategory(.duplicates)
        model.selectAllImportCandidates()
        #expect(model.selectedImportCandidateIDs == Set(["possible-afterimage"]))
        model.toggleImportCandidateInclusion("exact-night-drive")
        #expect(!model.isImportCandidateIncluded("exact-night-drive"))
        model.toggleImportCandidateInclusion("possible-afterimage")
        #expect(model.importPreviewSummary.importedTrackCount == readyIDs.count + 1)
    }

    @Test("Repeated candidate IDs do not crash and keep first-row selection order")
    func repeatedReviewIDs() {
        let model = CadenceAppModel.testFixture()
        let rows = model.importCandidates.filter {
            $0.classification == .ready
        }
        guard rows.count >= 3 else {
            Issue.record("Expected three ready rows")
            return
        }
        let first = rows[0]
        let second = rows[1]
        let third = rows[2]
        model.importCandidates = [first, second, third, first]

        #expect(model.visibleImportCandidates.map(\.id) == [first.id, second.id, third.id, first.id])
        model.updateImportCandidateSelection(.replace, candidateID: first.id)
        model.updateImportCandidateSelection(.range, candidateID: second.id)
        #expect(model.selectedImportCandidateIDs == Set([first.id, second.id]))
    }

    @Test("View Imported Tracks returns to Browse")
    func viewImportedTracks() {
        let model = CadenceAppModel.testFixture()
        model.requestNavigationDestination(.importMusic)
        model.showImportPreviewStage(.complete)

        model.viewImportedPreviewTracks()

        #expect(model.selectedDestination == .library)
        #expect(model.selectedTrackID == 1)
    }

    @Test("Preview State holds transient stages for inspection")
    func previewStateInspector() {
        let model = CadenceAppModel.testFixture()

        model.showImportPreviewStage(.scanning)

        #expect(model.importPreviewStage == .scanning)
        #expect(!model.isImportPreviewAutoAdvanceEnabled)

        model.startImportPreview()

        #expect(model.isImportPreviewAutoAdvanceEnabled)
    }

    @Test("Accepted drop opens deterministic scanning preview")
    func acceptedDrop() {
        let model = CadenceAppModel.testFixture()
        model.setImportDropTargeted(true)

        model.acceptImportDrop(
            urls: [URL(fileURLWithPath: "/DesignPreview/Track.flac")]
        )

        #expect(!model.isImportDropTargeted)
        #expect(model.selectedDestination == .importMusic)
        #expect(model.importPreviewStage == .scanning)
        #expect(model.isImportPreviewAutoAdvanceEnabled)
    }

    @Test("Active navigation no longer contains Graph")
    func navigationDestinations() {
        #expect(
            NavigationDestination.allCases == [
                .home,
                .library,
                .allTracks,
                .albums,
                .artists,
                .favorites,
                .tags,
                .smartCollections,
                .playlists,
                .importMusic,
                .trash,
            ]
        )
    }

    @Test("Home is a first-class navigation destination")
    func homeNavigationDestination() {
        #expect(
            NavigationDestination(rawValue: "home")?.title == "Home"
        )
    }

    @Test("New app models open Home")
    @MainActor
    func defaultNavigationDestination() {
        let model = CadenceAppModel.testFixture()

        #expect(model.selectedDestination.rawValue == "home")
    }

    @Test("Settings is not a navigation destination")
    func settingsBelongToTheApplicationMenu() {
        #expect(NavigationDestination(rawValue: "settings") == nil)
    }
}
