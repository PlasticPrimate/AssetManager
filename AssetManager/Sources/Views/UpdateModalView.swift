import SwiftUI

struct UpdateModalView: View {
    @Bindable var updater: UpdateChecker

    var body: some View {
        ZStack {
            Color.black.opacity(0.56)
                .ignoresSafeArea()
                .onTapGesture {
                    if case .installing = updater.state { return }
                    updater.isPresented = false
                }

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
                    if case .installing = updater.state {
                        EmptyView()
                    } else {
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
                }

                statusContent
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
                Text("Checking for updates...")
                    .font(StudioTheme.ui(12.5))
                    .foregroundStyle(StudioTheme.textSecondary)
            }
            .padding(.vertical, 10)

        case .upToDate(let latest):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(StudioTheme.accentOnline)
                    Text("AssetManager is up to date (\(latest)).")
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                }
                HStack {
                    Button("View Releases") {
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

        case .updateAvailable(let version, let notes, let htmlURL, let zipURL, let dmgURL):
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
                    Button("Release Notes") {
                        NSWorkspace.shared.open(htmlURL)
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12))
                    .foregroundStyle(StudioTheme.textSecondary)

                    Spacer()

                    Button("Update & Relaunch") {
                        Task {
                            await updater.updateAndRelaunch(
                                zipURL: zipURL,
                                dmgURL: dmgURL,
                                version: version
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
            }

        case .installing(let status):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(status)
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                }
                Text("AssetManager will automatically relaunch when ready.")
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.vertical, 6)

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
