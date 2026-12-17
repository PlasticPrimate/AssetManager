import SwiftUI

struct RenameAssetSheet: View {
    let asset: AssetItem
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draftName: String = ""
    @FocusState private var isFocused: Bool

    private var isVirtualRename: Bool {
        library.usesVirtualRename(for: asset)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Asset")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(isVirtualRename
                 ? "Saved locally in AssetManager — your NAS file stays untouched."
                 : "Renames the file directly on disk (extension preserved).")
                .font(StudioTheme.ui(11.5))
                .foregroundStyle(StudioTheme.textSecondary)

            TextField("Name", text: $draftName)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )
                .onSubmit {
                    if !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        commitRename()
                    }
                }

            let isEmpty = draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack(spacing: 8) {
                Spacer()
                StudioSheetSecondaryButton(title: "Cancel") {
                    dismiss()
                }
                StudioSheetPrimaryButton(title: "Save", isDisabled: isEmpty) {
                    commitRename()
                }
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            let current = library.displayName(for: asset)
            let ext = asset.url.pathExtension
            if !ext.isEmpty && current.lowercased().hasSuffix(".\(ext.lowercased())") {
                draftName = String(current.dropLast(ext.count + 1))
            } else {
                draftName = current
            }
            DispatchQueue.main.async {
                isFocused = true
            }
        }
    }

    private func commitRename() {
        library.renameAsset(asset, to: draftName)
        dismiss()
    }
}

struct RenameDeviceSheet: View {
    let device: StorageDevice
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draftName: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Device")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text("Changes how this device is shown in Sources without touching any files.")
                .font(StudioTheme.ui(11.5))
                .foregroundStyle(StudioTheme.textSecondary)

            TextField("Device name", text: $draftName)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )
                .onSubmit {
                    if !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        commitRename()
                    }
                }

            let isEmpty = draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack(spacing: 8) {
                if library.hasCustomDeviceName(device.id) {
                    StudioSheetSecondaryButton(title: "Reset") {
                        library.renameDevice(device, to: "")
                        dismiss()
                    }
                }

                Spacer()

                StudioSheetSecondaryButton(title: "Cancel") {
                    dismiss()
                }
                StudioSheetPrimaryButton(title: "Save", isDisabled: isEmpty) {
                    commitRename()
                }
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            draftName = device.name
            DispatchQueue.main.async {
                isFocused = true
            }
        }
    }

    private func commitRename() {
        library.renameDevice(device, to: draftName)
        dismiss()
    }
}

struct LibraryFolderEditorSheet: View {
    let request: LibraryFolderEditorRequest
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draftName: String = ""
    @FocusState private var isFocused: Bool

    private var sheetTitle: String {
        switch request.mode {
        case .create(let parentID, _):
            return parentID == nil ? "New Library Folder" : "New Subfolder"
        case .renameFolder:
            return "Rename Folder"
        case .renameBuiltIn(let kind):
            return "Rename \(kind.defaultTitle)"
        }
    }

    private var sheetSubtitle: String {
        switch request.mode {
        case .create(let parentID, let initialAssetPath):
            if let parentID, let parent = library.libraryFolder(withID: parentID) {
                return "Creates a virtual folder inside \(parent.name). Your original files stay untouched."
            }
            if initialAssetPath != nil {
                return "Creates a virtual folder and adds this asset to it. Your original files stay untouched."
            }
            return "Virtual folders organize assets without moving or duplicating files on your Mac or NAS."
        case .renameFolder:
            return "Renames this virtual Library folder without touching any files on disk."
        case .renameBuiltIn:
            return "Changes how this item appears in Library."
        }
    }

    private var primaryButtonTitle: String {
        if case .create = request.mode { return "Create" }
        return "Save"
    }

    private var showResetButton: Bool {
        if case .renameBuiltIn(let kind) = request.mode {
            return library.hasCustomBuiltInName(kind)
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(sheetTitle)
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(sheetSubtitle)
                .font(StudioTheme.ui(11.5))
                .foregroundStyle(StudioTheme.textSecondary)

            TextField("Folder name", text: $draftName)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )
                .onSubmit {
                    commit()
                }

            let isEmpty = draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack(spacing: 8) {
                if showResetButton, case .renameBuiltIn(let kind) = request.mode {
                    StudioSheetSecondaryButton(title: "Reset") {
                        library.renameBuiltInLibraryItem(kind, to: "")
                        dismiss()
                    }
                }

                Spacer()

                StudioSheetSecondaryButton(title: "Cancel") {
                    dismiss()
                }
                StudioSheetPrimaryButton(title: primaryButtonTitle, isDisabled: isEmpty) {
                    commit()
                }
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            switch request.mode {
            case .create:
                draftName = ""
            case .renameFolder(let id):
                draftName = library.libraryFolder(withID: id)?.name ?? ""
            case .renameBuiltIn(let kind):
                draftName = library.builtInTitle(for: kind)
            }
            DispatchQueue.main.async {
                isFocused = true
            }
        }
    }

    private func commit() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch request.mode {
        case .create(let parentID, let initialAssetPath):
            library.createLibraryFolder(name: trimmed, parentID: parentID, initialAssetPath: initialAssetPath)
        case .renameFolder(let id):
            library.renameLibraryFolder(id, to: trimmed)
        case .renameBuiltIn(let kind):
            library.renameBuiltInLibraryItem(kind, to: trimmed)
        }
        dismiss()
    }
}

private struct StudioSheetPrimaryButton: View {
    let title: String
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12.5, weight: .medium))
                .foregroundStyle(isDisabled ? StudioTheme.textMuted : StudioTheme.bgCanvas)
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    isDisabled
                        ? StudioTheme.bgChip
                        : StudioTheme.textPrimary.opacity(isHovered ? 0.88 : 1.0),
                    in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

private struct StudioSheetSecondaryButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12.5, weight: .medium))
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
