import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI
import UniformTypeIdentifiers

struct FrequencyManagerSheet: View {
    @ObservedObject var session: ReceiverSession
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: FrequencyManagerModel

    init(session: ReceiverSession) {
        self.session = session
        _model = StateObject(wrappedValue: FrequencyManagerModel(session: session))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                entryList
                Divider()
                inspector
            }
            Divider()
            footer
        }
        .frame(width: 1_040, height: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await model.load() }
        .onChange(of: model.selectedListID) { _, _ in
            model.reconcileSelection()
            model.listNameDraft = model.selectedList.map(\.name) ?? ""
        }
        .onChange(of: model.searchText) { _, _ in model.reconcileSelection() }
        .onChange(of: model.selectedTag) { _, _ in model.reconcileSelection() }
        .alert(item: $model.pendingConfirmation) { confirmation in
            switch confirmation {
            case .replaceImport:
                Alert(
                    title: Text("Replace Current Frequency Lists?"),
                    message: Text("Importing replaces the lists and bookmarks currently stored on this Mac."),
                    primaryButton: .destructive(Text("Replace")) { model.confirmPendingConfirmation() },
                    secondaryButton: .cancel()
                )
            case let .deleteList(id):
                Alert(
                    title: Text("Delete List?"),
                    message: Text("“\(model.document.list(id: id)?.name ?? "List")” and its bookmarks will be removed."),
                    primaryButton: .destructive(Text("Delete")) { model.confirmPendingConfirmation() },
                    secondaryButton: .cancel()
                )
            case let .deleteBookmark(id):
                Alert(
                    title: Text("Delete Bookmark?"),
                    message: Text("“\(model.document.bookmark(id: id)?.name ?? "Bookmark")” will be removed."),
                    primaryButton: .destructive(Text("Delete")) { model.confirmPendingConfirmation() },
                    secondaryButton: .cancel()
                )
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.pathExtension.lowercased() == "json" else { return false }
            Task { await model.importDocument(from: url) }
            return true
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "list.bullet.rectangle")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Frequency Manager").font(.headline)
                let entries = model.document.bookmarks.count
                let lists = model.document.lists.count
                Text("\(entries) \(entries == 1 ? "entry" : "entries") · \(lists) \(lists == 1 ? "list" : "lists")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Import…") { chooseImport() }
                .disabled(model.isLoading || model.isSaving)
            Button("Export…") { chooseExport() }
                .disabled(model.isLoading || model.isSaving || model.document.bookmarks.isEmpty)
        }
        .padding(16)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LISTS")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Button {
                model.selectedListID = nil
            } label: {
                HStack {
                    Label("All Entries", systemImage: "tray")
                    Spacer()
                    Text("\(model.document.bookmarks.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(6)
            .background(
                model.selectedListID == nil ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )

            List(selection: $model.selectedListID) {
                ForEach(model.document.lists) { list in
                    HStack {
                        Label(list.name, systemImage: "folder")
                            .lineLimit(1)
                        Spacer()
                        Text("\(list.bookmarks.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .tag(list.id)
                    .contentShape(Rectangle())
                }
            }
            .listStyle(.sidebar)

            Button { model.addList() } label: {
                Label("New List", systemImage: "plus")
            }
            .disabled(model.isSaving)

            if let list = model.selectedList {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("List name", text: $model.listNameDraft)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Selected list name")
                    HStack {
                        Button("Save Name") { model.saveListName() }
                            .disabled(model.isSaving || model.listNameDraft == list.name)
                        Spacer()
                        Button {
                            model.pendingConfirmation = .deleteList(list.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(list.name)")
                    }
                }
                .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 220)
        .background(.bar)
    }

    private var entryList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                    TextField("Search name, notes, tags, frequency", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search frequency bookmarks")
                        .keyboardShortcut("f", modifiers: .command)
                }
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))

                Picker("Tag", selection: $model.selectedTag) {
                    Text("All Tags").tag(nil as String?)
                    ForEach(model.document.allTags, id: \.self) { tag in
                        Text(tag).tag(tag as String?)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
                .accessibilityLabel("Filter bookmarks by tag")

                Button { model.addBookmark(using: session) } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Add bookmark")
                .disabled(model.isSaving)
            }
            .padding(12)

            Divider()

            if model.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.filteredBookmarks.isEmpty {
                ContentUnavailableView(
                    model.document.bookmarks.isEmpty ? "No Bookmarks Yet" : "No Matching Entries",
                    systemImage: model.document.bookmarks.isEmpty ? "bookmark" : "magnifyingglass",
                    description: Text(model.document.bookmarks.isEmpty
                        ? "Add a bookmark or import a ChromaSDR frequency-list JSON file."
                        : "Clear the search or choose another list or tag.")
                )
            } else {
                List(selection: $model.selectedBookmarkID) {
                    ForEach(model.filteredBookmarks) { bookmark in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(bookmark.name).font(.callout.weight(.medium)).lineLimit(1)
                                Spacer()
                                Text(bookmark.mode.title)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                Text(formatHz(bookmark.frequency)).monospacedDigit()
                                if let bandwidth = bookmark.channelBandwidthHz {
                                    Text("· \(formatHz(bandwidth)) BW")
                                }
                                if !bookmark.tags.isEmpty {
                                    Spacer()
                                    Text(bookmark.tags.joined(separator: ", "))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .tag(bookmark.id)
                        .contextMenu {
                            Button("Apply to Active Pane") { apply(bookmark) }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            if model.selectedBookmark != nil {
                ScrollView {
                    Form {
                        Section("Entry") {
                            TextField("Name", text: $model.draft.name)
                                .accessibilityLabel("Bookmark name")
                            HStack {
                                TextField("100.000000", text: $model.draft.frequencyText)
                                    .accessibilityLabel("Bookmark frequency in MHz")
                                Text("MHz").foregroundStyle(.secondary)
                            }
                            Picker("Mode", selection: $model.draft.mode) {
                                ForEach(DemodulationMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            TextField("Sample rate (Hz)", text: $model.draft.sampleRateText)
                                .accessibilityLabel("Bookmark sample rate in hertz")
                        }
                        Section("Channel") {
                            HStack {
                                TextField("Bandwidth (kHz)", text: $model.draft.bandwidthText)
                                    .accessibilityLabel("Channel bandwidth in kilohertz")
                                Text("kHz").foregroundStyle(.secondary)
                            }
                            TextField("Gain (dB) · blank for AGC", text: $model.draft.gainText)
                                .accessibilityLabel("Bookmark gain in decibels")
                            TextField("Squelch (dBFS)", text: $model.draft.squelchText)
                                .accessibilityLabel("Bookmark squelch in dBFS")
                        }
                        Section("Organization") {
                            TextField("Comma-separated tags", text: $model.draft.tagsText)
                                .accessibilityLabel("Bookmark tags")
                            TextEditor(text: $model.draft.notes)
                                .font(.body)
                                .frame(minHeight: 72)
                                .accessibilityLabel("Bookmark notes")
                        }
                    }
                    .formStyle(.grouped)
                    .id(model.selectedBookmarkID)
                    .padding(8)
                }
                Divider()
                VStack(spacing: 8) {
                    Button("Save Changes") { model.saveDraft() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(model.isSaving)
                    Button("Delete Entry") {
                        if let bookmark = model.selectedBookmark {
                            model.pendingConfirmation = .deleteBookmark(bookmark.id)
                        }
                    }
                    .foregroundStyle(.red)
                    .disabled(model.isSaving)
                }
                .frame(maxWidth: .infinity)
                .padding(12)
            } else {
                ContentUnavailableView(
                    "Select a Bookmark",
                    systemImage: "bookmark",
                    description: Text("Choose an entry to edit its receiver settings, notes, tags, and channel bandwidth.")
                )
            }
        }
        .frame(width: 300)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else if model.hasUnsavedChanges {
                Text("Apply tunes without saving. Use Save Changes to keep your edits.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if model.isSaving {
                ProgressView().controlSize(.small)
            }
            Button("Apply to Active Pane") {
                if let bookmark = model.selectedBookmark { apply(bookmark) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(model.selectedBookmark == nil || model.isSaving)
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    private func apply(_ bookmark: Bookmark) {
        if model.apply(bookmark) { dismiss() }
    }

    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.title = "Import Frequency Lists"
        panel.message = "Choose a ChromaSDR frequency-list JSON file or a legacy flat bookmark JSON file."
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task { await model.importDocument(from: url) }
        }
    }

    private func chooseExport() {
        do {
            let data = try model.document.encodedData()
            let panel = NSSavePanel()
            panel.title = "Export Frequency Lists"
            panel.nameFieldStringValue = "ChromaSDR-Frequencies.json"
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            panel.begin { result in
                guard result == .OK, let url = panel.url else { return }
                do {
                    try data.write(to: url, options: .atomic)
                    model.statusMessage = "Exported \(model.document.bookmarks.count) bookmarks."
                    model.errorMessage = nil
                } catch {
                    model.errorMessage = error.localizedDescription
                }
            }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

@MainActor
package final class FrequencyManagerModel: ObservableObject {
    @Published package var document = FrequencyListDocument(lists: [])
    @Published var selectedListID: UUID?
    @Published package var selectedBookmarkID: UUID? {
        didSet {
            if oldValue != selectedBookmarkID { errorMessage = nil }
        }
    }
    @Published var searchText = ""
    @Published var selectedTag: String?
    @Published var listNameDraft = ""
    @Published private var drafts: [UUID: BookmarkDraft] = [:]
    @Published var isLoading = true
    @Published var isSaving = false
    @Published var errorMessage: String?
    @Published var statusMessage = "Loading frequency lists…"
    @Published fileprivate var pendingConfirmation: FrequencyManagerConfirmation?

    private let store = BookmarkStore()
    private let session: ReceiverSession

    package init(session: ReceiverSession) {
        self.session = session
    }

    var hasUnsavedChanges: Bool { !drafts.isEmpty }

    package var draft: BookmarkDraft {
        get {
            if let id = selectedBookmarkID, let draft = drafts[id] { return draft }
            return BookmarkDraft(bookmark: selectedBookmark)
        }
        set {
            guard let bookmark = selectedBookmark else { return }
            drafts[bookmark.id] = newValue == BookmarkDraft(bookmark: bookmark) ? nil : newValue
            errorMessage = nil
        }
    }

    package func apply(_ bookmark: Bookmark) -> Bool {
        guard !isSaving else { return false }
        do {
            let channel = try drafts[bookmark.id]?.makeBookmark(id: bookmark.id) ?? bookmark
            session.errorMessage = nil
            session.recallBookmark(channel)
            errorMessage = session.errorMessage
            return errorMessage == nil
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    var selectedList: FrequencyList? {
        selectedListID.flatMap { document.list(id: $0) }
    }

    var selectedBookmark: Bookmark? {
        selectedBookmarkID.flatMap { document.bookmark(id: $0) }
    }

    var filteredBookmarks: [Bookmark] {
        document.filteredBookmarks(query: searchText, listID: selectedListID, tag: selectedTag)
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            document = try await store.loadDocument()
            await synchronizeSessions()
            selectedListID = nil
            selectedBookmarkID = nil
            drafts.removeAll()
            listNameDraft = ""
            errorMessage = nil
            statusMessage = "Loaded \(document.bookmarks.count) bookmarks."
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Frequency lists could not be loaded."
        }
    }

    func reconcileSelection() {
        if let selectedBookmarkID, !filteredBookmarks.contains(where: { $0.id == selectedBookmarkID }) {
            self.selectedBookmarkID = nil
        }
        if let selectedTag, !document.allTags.contains(where: { $0.caseInsensitiveCompare(selectedTag) == .orderedSame }) {
            self.selectedTag = nil
        }
    }

    func addList() {
        var number = 1
        while document.lists.contains(where: { $0.name.caseInsensitiveCompare("New List \(number)") == .orderedSame }) { number += 1 }
        let list = FrequencyList(name: "New List \(number)")
        var updated = document
        updated.lists.append(list)
        Task {
            guard await commit(updated, message: "Added \(list.name).") else { return }
            selectedListID = list.id
            listNameDraft = list.name
            selectedBookmarkID = nil
        }
    }

    func saveListName() {
        guard let list = selectedList,
              let index = document.lists.firstIndex(where: { $0.id == list.id }) else { return }
        var updated = document
        updated.lists[index].name = listNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await commit(updated, message: "Renamed list.") }
    }

    func addBookmark(using session: ReceiverSession) {
        var updated = document
        if updated.lists.isEmpty {
            updated.lists = [FrequencyList(id: FrequencyListDocument.legacyListID, name: "Bookmarks")]
        }
        let listIndex = selectedListID.flatMap { id in updated.lists.firstIndex(where: { $0.id == id }) } ?? 0
        var number = 1
        while updated.bookmarks.contains(where: { $0.name.caseInsensitiveCompare("New Entry \(number)") == .orderedSame }) { number += 1 }
        let bookmark = session.currentChannelBookmark(name: "New Entry \(number)")
        updated.lists[listIndex].bookmarks.append(bookmark)
        Task {
            guard await commit(updated, message: "Added bookmark.") else { return }
            selectedListID = updated.lists[listIndex].id
            searchText = ""
            selectedTag = nil
            selectedBookmarkID = bookmark.id
        }
    }

    func saveDraft() {
        guard let id = selectedBookmarkID, let location = document.location(for: id) else { return }
        do {
            let submitted = draft
            let bookmark = try submitted.makeBookmark(id: id)
            var updated = document
            updated.lists[location.listIndex].bookmarks[location.bookmarkIndex] = bookmark
            Task {
                guard await commit(updated, message: "Saved bookmark.") else { return }
                if drafts[id] == submitted { drafts[id] = nil }
                reconcileSelection()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func importDocument(from url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let decoded = try FrequencyListDocument.decode(contentsOf: url)
            if document.requiresImportReplacementConfirmation {
                pendingConfirmation = .replaceImport(decoded.document, decoded.migratedLegacy)
            } else {
                await replaceWith(decoded.document, migratedLegacy: decoded.migratedLegacy)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func confirmPendingConfirmation() {
        guard let confirmation = pendingConfirmation else { return }
        pendingConfirmation = nil
        switch confirmation {
        case let .replaceImport(document, migratedLegacy):
            Task { await replaceWith(document, migratedLegacy: migratedLegacy) }
        case let .deleteList(id):
            var updated = document
            updated.lists.removeAll { $0.id == id }
            if selectedListID == id { selectedListID = nil }
            selectedBookmarkID = nil
            Task { await commit(updated, message: "Deleted list.") }
        case let .deleteBookmark(id):
            var updated = document
            guard let location = updated.location(for: id) else { return }
            updated.lists[location.listIndex].bookmarks.remove(at: location.bookmarkIndex)
            if selectedBookmarkID == id { selectedBookmarkID = nil }
            Task { await commit(updated, message: "Deleted bookmark.") }
        }
    }

    private func replaceWith(_ document: FrequencyListDocument, migratedLegacy: Bool) async {
        guard await commit(document, message: migratedLegacy ? "Imported and migrated legacy bookmarks." : "Imported frequency lists.") else { return }
        selectedListID = nil
        selectedBookmarkID = nil
        drafts.removeAll()
    }

    @discardableResult
    private func commit(_ updated: FrequencyListDocument, message: String) async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            try updated.validate()
            try await store.save(updated)
            document = updated
            drafts = drafts.filter { updated.bookmark(id: $0.key) != nil }
            await synchronizeSessions()
            statusMessage = message
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func synchronizeSessions() async {
        await session.loadBookmarks()
        session.bookmarksChanged?(session.bookmarks)
    }
}

private enum BookmarkDraftError: LocalizedError {
    case invalidName
    case invalidFrequency
    case invalidSampleRate
    case invalidGain
    case invalidSquelch
    case invalidBandwidth

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a bookmark name."
        case .invalidFrequency: "Enter a frequency such as 145.620000 MHz."
        case .invalidSampleRate: "Enter a positive sample rate in hertz."
        case .invalidGain: "Gain must be a number or left blank for AGC."
        case .invalidSquelch: "Squelch must be a number or left blank."
        case .invalidBandwidth: "Channel bandwidth must be a positive value no greater than the sample rate."
        }
    }
}

package struct BookmarkDraft: Equatable {
    private let originalFrequencyHz: Double?
    package var name = ""
    package var frequencyText = ""
    package var mode: DemodulationMode = .fm
    var sampleRateText = ""
    var bandwidthText = ""
    var gainText = ""
    var squelchText = ""
    var tagsText = ""
    var notes = ""

    init(bookmark: Bookmark? = nil) {
        originalFrequencyHz = bookmark?.frequency
        guard let bookmark else { return }
        name = bookmark.name
        frequencyText = formattedFrequency(bookmark.frequency)
        mode = bookmark.mode
        sampleRateText = String(bookmark.sampleRate)
        bandwidthText = bookmark.channelBandwidthHz.map { String($0 / 1_000) } ?? ""
        gainText = bookmark.gainDB.map { String($0) } ?? ""
        squelchText = bookmark.squelchDBFS.map { String($0) } ?? ""
        tagsText = bookmark.tags.joined(separator: ", ")
        notes = bookmark.notes
    }

    func makeBookmark(id: UUID) throws -> Bookmark {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw BookmarkDraftError.invalidName }
        let frequency: Double
        if let originalFrequencyHz, frequencyText == formattedFrequency(originalFrequencyHz) {
            // Spectrum clicks can resolve fractional hertz beyond the displayed digits.
            frequency = originalFrequencyHz
        } else if let parsed = FrequencyParser.parse(frequencyText, defaultUnit: .mhz) {
            frequency = parsed
        } else {
            throw BookmarkDraftError.invalidFrequency
        }
        guard let sampleRate = FrequencyParser.parse(sampleRateText, defaultUnit: .hz), sampleRate > 0 else {
            throw BookmarkDraftError.invalidSampleRate
        }
        let gain = try optionalDouble(gainText, error: BookmarkDraftError.invalidGain)
        let squelch = try optionalDouble(squelchText, error: BookmarkDraftError.invalidSquelch)
        let bandwidth: Double?
        if bandwidthText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bandwidth = nil
        } else {
            guard let parsed = FrequencyParser.parse(bandwidthText, defaultUnit: .khz),
                  parsed > 0, parsed <= sampleRate else {
                throw BookmarkDraftError.invalidBandwidth
            }
            bandwidth = parsed
        }
        var tags: [String] = []
        var seenTags = Set<String>()
        for rawTag in tagsText.split(separator: ",") {
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            if seenTags.insert(tag.lowercased()).inserted {
                tags.append(tag)
            }
        }
        return Bookmark(
            id: id,
            name: trimmedName,
            frequency: frequency,
            mode: mode,
            sampleRate: sampleRate,
            gainDB: gain,
            squelchDBFS: squelch,
            notes: notes,
            tags: tags,
            channelBandwidthHz: bandwidth
        )
    }

    private func optionalDouble(_ text: String, error: BookmarkDraftError) throws -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Double(trimmed), value.isFinite else { throw error }
        return value
    }
}

private enum FrequencyManagerConfirmation: Identifiable {
    case replaceImport(FrequencyListDocument, Bool)
    case deleteList(UUID)
    case deleteBookmark(UUID)

    var id: String {
        switch self {
        case .replaceImport: "replace-import"
        case let .deleteList(id): "delete-list-\(id.uuidString)"
        case let .deleteBookmark(id): "delete-bookmark-\(id.uuidString)"
        }
    }
}
