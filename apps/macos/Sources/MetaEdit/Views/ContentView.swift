import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        NavigationSplitView {
            FileListView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 480)
        } detail: {
            EditorView()
        }
        .searchable(text: $state.filterText, placement: .sidebar, prompt: Text(tr("Filter files")))
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { state.openPanel() } label: { Label(tr("Add Files…"), systemImage: "plus") }
                    .help(tr("Add files or folders (%@)", Shortcut.open.symbols))
                Button { state.removeSelected() } label: { Label(tr("Remove"), systemImage: "minus") }
                    .disabled(state.selection.isEmpty)
                    .help(tr("Remove from list"))
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { state.requestClear() } label: { Label(tr("Clear Metadata…"), systemImage: "eraser") }
                    .disabled(!state.canClearSelected)
                    .help(tr("Remove metadata before sending a file, in a clean copy or in the original."))
                Menu {
                    Button(tr("Names and Tags…")) { state.requestNames() }
                    Button(tr("Shift Dates…")) { state.requestDateShift() }
                } label: {
                    Label(tr("More"), systemImage: "ellipsis.circle")
                }
                .disabled(state.selection.isEmpty)
                .help(tr("More tools for the selected files"))
                Button { state.saveSelected() } label: { Label(tr("Save"), systemImage: "square.and.arrow.down") }
                    .disabled(!state.canSaveSelected)
                    .help(tr("Save selected files (%@)", Shortcut.save.symbols))
                Button { state.saveAll() } label: { Label(tr("Save All"), systemImage: "square.and.arrow.down.on.square") }
                    .disabled(!state.canSaveAll)
                    .help(tr("Save all changed files (%@)", Shortcut.saveAll.symbols))
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            state.addURLs(urls)
            return true
        }
        .sheet(item: $state.pendingSave) { request in
            SaveConfirmationView(request: request)
        }
        .sheet(item: $state.pendingClear) { request in
            ClearSheet(files: request.files)
        }
        .sheet(item: $state.pendingNames) { request in
            NamesSheet(files: request.files)
        }
        .sheet(item: $state.pendingDateShift) { request in
            DateShiftSheet(files: request.files)
        }
    }
}

struct SettingsView: View {
    @Environment(AppState.self) private var state
    @Environment(Localizer.self) private var localizer

    var body: some View {
        @Bindable var state = state
        @Bindable var localizer = localizer
        Form {
            Picker(tr("Language"), selection: $localizer.choice) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.nativeName).tag(language)
                }
            }
            Text(tr("Menus provided by macOS switch after the app is restarted."))
                .font(.caption)
                .foregroundStyle(.secondary)
            if AppUpdater.shared.isConfigured {
                Divider()
                Toggle(tr("Check for updates automatically"), isOn: Binding(
                    get: { AppUpdater.shared.checksAutomatically },
                    set: { AppUpdater.shared.checksAutomatically = $0 }
                ))
                Text(tr("Once a day the app asks GitHub for a new version. Nothing about your files is sent, and an update is installed only when you agree."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle(tr("Preserve file modification date when saving"), isOn: $state.preserveModificationDate)
            Text(tr("When on, writing tags does not change the date shown in Finder."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 440)
    }
}
