import SwiftUI

struct UpdateModalView: View {
    @Bindable var updater: UpdateChecker
    @State private var showTokenInput: Bool = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.56)
                .ignoresSafeArea()
                .onTapGesture { updater.isPresented = false }

            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Software Update")
                            .font(StudioTheme.ui(14, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("Current version: v\(updater.currentVersion)")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    Spacer()
                    Button {
                        updater.isPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .frame(width: 24, height: 24)
                            .background(StudioTheme.bgChip, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                }

                // State Content
                statusContent

                // Optional Private Repo Token Input
                if showTokenInput {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("GITHUB TOKEN (OPTIONAL · PRIVATE REPO)")
                            .font(StudioTheme.eyebrow(9.5))
                            .tracking(0.8)
                            .foregroundStyle(StudioTheme.textMuted)
                        HStack(spacing: 8) {
                            SecureField("ghp_... or github_pat_...", text: $updater.githubToken)
                                .textFieldStyle(.plain)
                                .font(StudioTheme.mono(11.5))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(StudioTheme.bgCanvas)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6)
                                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                        )
                                )
                            Button("Check") {
                                Task { await updater.checkForUpdates() }
                            }
                            .buttonStyle(.plain)
                            .font(StudioTheme.ui(11.5, weight: .medium))
                            .foregroundStyle(StudioTheme.bgCanvas)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
            .padding(22)
            .frame(width: 440)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusModal)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusModal)
                            .stroke(StudioTheme.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.55), radius: 40, y: 18)
            )
        }
    }

    @ViewBuilder
    private var statusContent: some View {
        switch updater.state {
        case .idle, .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking GitHub Releases...")
                    .font(StudioTheme.ui(12.5))
                    .foregroundStyle(StudioTheme.textSecondary)
            }
            .padding(.vertical, 10)

        case .upToDate(let latest):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(StudioTheme.accentOnline)
                    Text("You’re up to date (\(latest)).")
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                }
                HStack {
                    Button("Open Releases Page") {
                        updater.openReleasesInBrowser()
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textSecondary)

                    Spacer()

                    Button("Done") {
                        updater.isPresented = false
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
            }

        case .updateAvailable(let version, let notes, let htmlURL, let dmgAPIURL):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(StudioTheme.accentDownload)
                        .frame(width: 8, height: 8)
                    Text("AssetManager \(version) is available")
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                }

                if !notes.isEmpty {
                    Text(notes)
                        .font(StudioTheme.ui(11.5))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .lineLimit(4)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.bgCanvas, in: RoundedRectangle(cornerRadius: 6))
                }

                HStack(spacing: 10) {
                    Button("View on GitHub") {
                        NSWorkspace.shared.open(htmlURL)
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12))
                    .foregroundStyle(StudioTheme.textSecondary)

                    Spacer()

                    if let dmgAPIURL {
                        Button("Download & Open DMG") {
                            Task { await updater.downloadAndOpenDMG(from: dmgAPIURL, version: version) }
                        }
                        .buttonStyle(.plain)
                        .font(StudioTheme.ui(12, weight: .medium))
                        .foregroundStyle(StudioTheme.bgCanvas)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

        case .downloading:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading AssetManager.dmg...")
                        .font(StudioTheme.ui(12.5))
                        .foregroundStyle(StudioTheme.textPrimary)
                }
                Text("The installer will open automatically once finished.")
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.vertical, 6)

        case .readyToInstall(let dmgURL):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(StudioTheme.accentOnline)
                    Text("DMG downloaded & opened")
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                }
                Text("Drag AssetManager.app into Applications to replace this version, then relaunch.")
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
                HStack {
                    Button("Reveal DMG") {
                        NSWorkspace.shared.activateFileViewerSelecting([dmgURL])
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
                    Spacer()
                    Button("Quit to Replace") {
                        NSApplication.shared.terminate(nil)
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
            }

        case .needsAuth:
            VStack(alignment: .leading, spacing: 12) {
                Text("PlasticPrimate/AssetManager is a private repository. Open Releases in your browser, or add a read-only GitHub token for in-app checks.")
                    .font(StudioTheme.ui(12))
                    .foregroundStyle(StudioTheme.textSecondary)

                HStack(spacing: 10) {
                    Button(showTokenInput ? "Hide Token" : "Add GitHub Token") {
                        showTokenInput.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(11.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)

                    Spacer()

                    Button("Open Releases Page") {
                        updater.openReleasesInBrowser()
                        updater.isPresented = false
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
            }

        case .error(let msg):
            VStack(alignment: .leading, spacing: 10) {
                Text(msg)
                    .font(StudioTheme.mono(11))
                    .foregroundStyle(StudioTheme.accentError)
                HStack {
                    Button("Open Releases Page") {
                        updater.openReleasesInBrowser()
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
                    Spacer()
                    Button("Retry") {
                        Task { await updater.checkForUpdates() }
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }
}
