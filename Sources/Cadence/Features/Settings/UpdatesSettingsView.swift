import SwiftUI

struct UpdatesSettingsView: View {
    let updateController: any CadenceUpdateSettings

    @State private var automaticallyChecksForUpdates: Bool
    @State private var automaticallyDownloadsUpdates: Bool

    @AppStorage(CadenceUpdateController.includesBetaUpdatesKey)
    private var includesBetaUpdates = false

    init(updateController: any CadenceUpdateSettings) {
        self.updateController = updateController
        _automaticallyChecksForUpdates = State(
            initialValue: updateController.automaticallyChecksForUpdates
        )
        _automaticallyDownloadsUpdates = State(
            initialValue: updateController.automaticallyDownloadsUpdates
        )
    }

    var body: some View {
        SettingsCard(
            title: "Software updates",
            symbol: "arrow.triangle.2.circlepath"
        ) {
            SettingsToggleRow(
                "Check for updates automatically",
                isOn: $automaticallyChecksForUpdates
            )
            .onChange(of: automaticallyChecksForUpdates) {
                updateController.automaticallyChecksForUpdates =
                    automaticallyChecksForUpdates
            }

            SettingsToggleRow(
                "Download and install automatically",
                isOn: $automaticallyDownloadsUpdates
            )
            .onChange(of: automaticallyDownloadsUpdates) {
                updateController.automaticallyDownloadsUpdates =
                    automaticallyDownloadsUpdates
            }
            .disabled(
                !automaticallyChecksForUpdates
                    || !updateController.allowsAutomaticUpdates
            )

            Divider()

            SettingsToggleRow(
                "Include beta versions",
                isOn: $includesBetaUpdates
            )
            .onChange(of: includesBetaUpdates) {
                updateController.updateChannelPreferenceDidChange()
            }

            Text(
                includesBetaUpdates
                    ? "Beta versions may contain unfinished changes."
                    : "Only stable versions are shown."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Button("Check for Updates…") {
                    updateController.checkForUpdates()
                }
                .buttonStyle(.borderedProminent)
                .cadenceActionTint(.confirmation)

                Spacer()

                Text("Version \(appVersion)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var appVersion: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0.1.0"
    }
}
