import AppKit
import MapKit
import SwiftUI

/// One dialog for clearing: what to remove and where to save it.
struct ClearSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let files: [FileItem]
    @ViewState private var preset = ClearPreset.everything
    @ViewState private var keepsOriginals = true

    private var incomplete: [FileItem] { files.filter { !$0.clearsCompletely(preset) } }
    private var untouched: Int { files.filter { !$0.hasSomethingToClear(preset) }.count }
    private var hasUnsavedChanges: Bool { files.contains(where: \.isDirty) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Clear Metadata")).font(.title2.weight(.semibold))
                Text(files.count == 1 ? files[0].name : trPlural("%d files", files.count))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            section(tr("What to remove")) {
                ForEach(ClearPreset.allCases) { option in
                    radio(option.title, option.detail, isOn: preset == option) { preset = option }
                }
            }
            section(tr("Where to save")) {
                radio(tr("Clean copy"), tr("The original stays as it is. You choose the folder."), isOn: keepsOriginals) { keepsOriginals = true }
                radio(tr("Change the original"), state.keepsOriginals ? tr("A copy with all the data stays next to it, named -original. Do not send that copy.") : tr("This cannot be undone."),
                      isOn: !keepsOriginals) { keepsOriginals = false }
            }
            notices
            HStack {
                Spacer()
                Button(tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if keepsOriginals {
                    Button(tr("Choose Folder…")) {
                        dismiss()
                        state.clearToCopies(files, preset: preset)
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(tr("Clear Originals"), role: .destructive) {
                        dismiss()
                        state.clearOriginals(files, preset: preset)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
    }

    private func radio(_ title: String, _ detail: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isOn ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isOn ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder
    private var notices: some View {
        if !incomplete.isEmpty {
            notice(tr("Not everything can be removed from: %@", incomplete.map(\.name).joined(separator: ", ")), symbol: "exclamationmark.triangle.fill", tint: .orange)
        }
        if untouched > 0, files.count > 1 || preset != .everything {
            notice(tr("Nothing to remove in %d of the selected files.", untouched), symbol: "info.circle", tint: .secondary)
        }
        if hasUnsavedChanges {
            notice(keepsOriginals ? tr("Copies are made from the saved files, without unsaved changes.") : tr("Unsaved changes in these files will be saved too."),
                   symbol: "info.circle", tint: .secondary)
        }
    }

    private func notice(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(tint)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// File names from tags and tags from file names, with a live preview.
struct NamesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var state
    let files: [FileItem]
    @ViewState private var namesFromTags = true
    @ViewState private var patternText = "{artist} - {title}"

    private var changes: [NameChange] {
        let pattern = NamePattern(patternText)
        return namesFromTags ? NameChange.renames(files, pattern: pattern) : NameChange.tagging(files, pattern: pattern)
    }

    var body: some View {
        let changes = changes
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Names and Tags")).font(.title2.weight(.semibold))
            Picker("", selection: $namesFromTags) {
                Text(tr("File name from tags")).tag(true)
                Text(tr("Tags from file name")).tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            TextField(tr("Pattern"), text: $patternText)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
            HStack(spacing: 4) {
                ForEach(NamePattern.tokens, id: \.name) { token in
                    Button(tr(token.field.label(for: .audio))) { patternText += "{\(token.name)}" }
                        .controlSize(.small)
                }
            }
            List(changes) { change in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(change.file.name).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    result(of: change).lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(minHeight: 160, maxHeight: 280)
            HStack {
                Text(tr("Nothing is written until you save.")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(tr("Apply")) {
                    changes.forEach { $0.apply() }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!changes.contains { $0.problem == nil })
            }
        }
        .padding(20)
        .frame(width: 620)
    }

    private func result(of change: NameChange) -> Text {
        switch change.problem {
        case .missingValue: return Text(tr("No value for this pattern")).foregroundStyle(.orange)
        case .noMatch: return Text(tr("The name does not match the pattern")).foregroundStyle(.orange)
        case .nameTaken: return Text(tr("This name is already taken")).foregroundStyle(.orange)
        case nil:
            if let newName = change.newName { return Text(newName) }
            let parts = NamePattern.tokens.compactMap { token in
                change.tags[token.field].map { "\(tr(token.field.label(for: .audio))): \($0)" }
            }
            return Text(parts.joined(separator: ", "))
        }
    }
}

/// Moves the date taken of the selection, for a camera set to the wrong time.
struct DateShiftSheet: View {
    @Environment(\.dismiss) private var dismiss
    let files: [FileItem]
    @ViewState private var days = 0
    @ViewState private var hours = 0
    @ViewState private var minutes = 0

    private var seconds: Int { days * 86400 + hours * 3600 + minutes * 60 }
    private var shiftable: [FileItem] { files.filter(DateShift.canShift) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Shift Dates")).font(.title2.weight(.semibold))
            Grid(alignment: .leading, verticalSpacing: 8) {
                row(tr("Days"), $days, range: -3650...3650)
                row(tr("Hours"), $hours, range: -48...48)
                row(tr("Minutes"), $minutes, range: -59...59)
            }
            if let first = shiftable.first, let date = DateShift.currentDate(of: first), let moved = DateShift.shifted(date, by: seconds) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(first.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Text("\(date)  →  \(moved)").font(.body.monospacedDigit())
                }
            }
            if shiftable.count < files.count {
                Label(tr("Files without a date and time are skipped: %d", files.count - shiftable.count), systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text(tr("Nothing is written until you save.")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(tr("Apply")) {
                    shiftable.forEach { DateShift.apply(to: $0, by: seconds) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(seconds == 0 || shiftable.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func row(_ title: String, _ value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Stepper(value: value, in: range) {
                Text(value.wrappedValue, format: .number).monospacedDigit().frame(width: 50, alignment: .trailing)
            }
        }
    }
}

/// Where a file was made. The map loads only on request, because loading it tells the map service the location.
struct LocationSection: View {
    let coordinates: Coordinates
    @ViewState private var showsMap = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "location.fill").foregroundStyle(.secondary)
                Text(String(format: "%.5f, %.5f", coordinates.latitude, coordinates.longitude))
                    .textSelection(.enabled)
                    .monospacedDigit()
                Spacer()
                Button(showsMap ? tr("Hide Map") : tr("Show on Map")) { showsMap.toggle() }
                    .controlSize(.small)
                    .help(tr("Loading the map sends this location to the map service."))
                if showsMap, let url = coordinates.mapsURL {
                    Link(tr("Open in Maps"), destination: url).controlSize(.small)
                }
            }
            if showsMap {
                let center = CLLocationCoordinate2D(latitude: coordinates.latitude, longitude: coordinates.longitude)
                Map(initialPosition: .region(MKCoordinateRegion(center: center, latitudinalMeters: 2000, longitudinalMeters: 2000))) {
                    Marker("", coordinate: center)
                }
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}
