import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EditorView: View {
    @Environment(AppState.self) private var state
    @ViewState private var expanded: [FieldGroup: Bool] = [:]

    var body: some View {
        let files = state.selectedFiles
        if files.isEmpty {
            ContentUnavailableView {
                Label(state.files.isEmpty ? tr("No files") : tr("No selection"), systemImage: "square.and.pencil")
            } description: {
                Text(state.files.isEmpty ? tr("Add files to get started.") : tr("Select one or more files to edit their metadata."))
            }
        } else {
            let groups = SelectionFields.compute(files)
            VStack(spacing: 0) {
                EditorHeader(files: files)
                SignatureNotice(files: files)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PreviewSection(files: files)
                        ForEach(groups) { group in
                            FieldSectionView(group: group, files: files, isExpanded: binding(for: group.group))
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func binding(for group: FieldGroup) -> Binding<Bool> {
        Binding(
            get: { expanded[group] ?? !group.isCollapsedByDefault },
            set: { expanded[group] = $0 }
        )
    }
}

struct EditorHeader: View {
    @Environment(AppState.self) private var state
    let files: [FileItem]

    private static let multipleFilesIcon = NSWorkspace.shared.icon(for: .data)

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: files.count == 1 ? files[0].icon : Self.multipleFilesIcon)
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(files.count == 1 ? files[0].name : trPlural("%d files", files.count))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(files.count == 1 ? (files[0].url.path as NSString).abbreviatingWithTildeInPath : files.map(\.name).joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(files.map(\.name).joined(separator: "\n"))
            }
            Spacer()
            if !files.allSatisfy(\.isWritable) {
                Label(tr("Read-only"), systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if files.contains(where: \.hasOriginalCopy) {
                Button(tr("Restore Original…")) { state.requestRestore() }
                    .disabled(!state.canRestoreSelected)
                    .fixedSize()
                    .help(tr("Replace the file with the -original copy next to it."))
            }
            if files.contains(where: \.isDirty) {
                Text(tr("Edited"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.orange.opacity(0.2), in: Capsule())
                Button(tr("Revert")) { state.revert(files) }
            }
        }
        .padding(16)
    }
}

/// Says that a selected file carries a signature that edits invalidate. See docs/metadata-schema.md.
struct SignatureNotice: View {
    let files: [FileItem]

    var body: some View {
        if files.contains(where: \.stagedChangesBreakSignature) {
            notice(tr("Saving will invalidate the signature of the origin record (C2PA)."), tint: .orange)
        } else if files.contains(where: \.hasContentCredentials) {
            notice(tr("Signed origin record (C2PA): changing embedded metadata invalidates the signature. Changes in the File group do not."), tint: .secondary)
        }
    }

    private func notice(_ text: String, tint: Color) -> some View {
        Label(text, systemImage: "signature")
            .font(.caption)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
    }
}

struct FieldSectionView: View {
    let group: FieldGroupState
    let files: [FileItem]
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(spacing: 8) {
                ForEach(group.fields) { field in
                    FieldRow(field: field, files: files)
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 10) {
                Text(group.group.title).font(.headline)
                if group.group == .credentials {
                    CredentialsRemovalControl(files: files)
                }
            }
        }
    }
}

/// Removes the origin record alone, in one step, from the header of its group.
struct CredentialsRemovalControl: View {
    let files: [FileItem]

    private var signed: [FileItem] { files.filter(\.hasContentCredentials) }

    var body: some View {
        if !signed.isEmpty, signed.allSatisfy(\.isRemovingCredentials) {
            Text(tr("Will be removed"))
                .font(.caption)
                .foregroundStyle(.orange)
            Button(tr("Revert")) { signed.forEach { $0.revertCredentialsRemoval() } }
                .controlSize(.small)
        } else {
            Button(tr("Remove Signature Data"), role: .destructive) { signed.forEach { $0.stageCredentialsRemoval() } }
                .controlSize(.small)
                .disabled(!signed.allSatisfy(\.isWritable))
                .help(tr("Remove the whole origin record (C2PA): the values below, the signature and its thumbnails. Other metadata stays. Nothing changes until you save."))
        }
    }
}
