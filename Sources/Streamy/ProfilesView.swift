import SwiftUI
import AppKit
import StreamyCore

/// Editable copy of one client, including its stream keys (kept only in memory until Save).
struct ClientDraft: Identifiable, Equatable {
    struct Dest: Identifiable, Equatable {
        var id: String
        var platform: String
        var aspect: Aspect
        var rtmpURL: String
        var streamKey: String
    }
    var id: String
    var isNew: Bool
    var clientName: String
    var showTitle: String
    var destinations: [Dest]
    var notes: String
    var thumbnailPath: String
    /// A logo chosen but not saved yet (square PNG).
    var newLogo: Data?
    var rehearsal: Dest?
    var recordShows = false

    init(profile: ClientProfile, keys: (String) -> String) {
        id = profile.id; isNew = false; clientName = profile.clientName; showTitle = profile.showTitle
        destinations = profile.destinations.map { Dest(id: $0.id, platform: $0.platform, aspect: $0.aspect, rtmpURL: $0.rtmpURL, streamKey: keys($0.id)) }
        rehearsal = profile.rehearsal.map { Dest(id: $0.id, platform: $0.platform, aspect: .landscape, rtmpURL: $0.rtmpURL, streamKey: keys($0.id)) }
        recordShows = profile.recordShows == true
        notes = profile.notes ?? ""; thumbnailPath = profile.thumbnailPath ?? ""
    }

    init(newWith existingIDs: Set<String>) {
        id = ""; isNew = true; clientName = ""; showTitle = ""; notes = ""; thumbnailPath = ""; recordShows = true
        destinations = [Self.newYouTube()]
    }

    static func newYouTube() -> Dest {
        Dest(id: Destination.newID(), platform: "YouTube", aspect: .landscape, rtmpURL: DestinationEditor.servers["YouTube"]!, streamKey: "")
    }

    private static func clean(_ d: Dest) -> Destination {
        Destination(id: d.id, platform: d.platform.trimmingCharacters(in: .whitespaces), aspect: d.aspect, rtmpURL: d.rtmpURL.trimmingCharacters(in: .whitespaces))
    }

    /// The show's destinations and the rehearsal one: everything that has a stream key.
    var allDestinations: [Dest] { destinations + (rehearsal.map { [$0] } ?? []) }

    /// A rehearsal on the show's own key would be the show.
    var rehearsalError: String? {
        guard let r = rehearsal else { return nil }
        let key = r.streamKey.trimmingCharacters(in: .whitespaces)
        return !key.isEmpty && destinations.contains { $0.streamKey.trimmingCharacters(in: .whitespaces) == key }
            ? "This is the show's own stream key. A rehearsal needs a different one." : nil
    }

    var profile: ClientProfile {
        ClientProfile(id: id, clientName: clientName.trimmingCharacters(in: .whitespaces),
                      showTitle: showTitle.trimmingCharacters(in: .whitespaces),
                      destinations: destinations.map(Self.clean),
                      notes: notes.isEmpty ? nil : notes, thumbnailPath: thumbnailPath.isEmpty ? nil : thumbnailPath,
                      rehearsal: rehearsal.map(Self.clean), recordShows: recordShows)
    }

    // Inline validation
    var nameError: String? { clientName.trimmingCharacters(in: .whitespaces).isEmpty ? "Client name is required." : nil }
    var titleError: String? { showTitle.trimmingCharacters(in: .whitespaces).isEmpty ? "Show title is required." : nil }
    var destinationsError: String? { destinations.isEmpty ? "Add at least one destination." : nil }

    static func urlError(_ url: String) -> String? {
        let u = url.trimmingCharacters(in: .whitespaces).lowercased()
        if u.isEmpty { return "RTMP URL is required." }
        if !(u.hasPrefix("rtmp://") || u.hasPrefix("rtmps://")) { return "Must start with rtmp:// or rtmps://" }
        if URL(string: u)?.host == nil { return "That URL has no server name." }
        return nil
    }
    static func keyError(_ key: String) -> String? {
        let k = key.trimmingCharacters(in: .whitespaces)
        if k.isEmpty { return "Stream key is required." }
        if k.contains(" ") { return "Stream keys don't contain spaces." }
        return nil
    }

    /// The first thing stopping a save, in the order the form shows it.
    var firstProblem: String? {
        if let e = nameError ?? titleError ?? destinationsError { return e }
        for d in allDestinations {
            let name = d.platform.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { return "A destination needs a platform." }
            if let e = Self.urlError(d.rtmpURL) ?? Self.keyError(d.streamKey) { return "\(d.id == rehearsal?.id ? "Rehearsal" : name): \(e)" }
        }
        if let e = rehearsalError { return e }
        return nil
    }

    /// A copy to edit into a new client. Stream keys never carry over: two clients sharing one is how a show goes to the wrong channel.
    func duplicated() -> ClientDraft {
        var d = self
        d.isNew = true
        d.thumbnailPath = ""; d.newLogo = nil // Two clients with the same logo are easy to mix up.
        d.clientName = clientName.isEmpty ? "" : clientName + " Copy"
        d.destinations = destinations.map { var x = $0; x.id = Destination.newID(); x.streamKey = ""; return x }
        d.rehearsal?.id = Destination.newID(); d.rehearsal?.streamKey = ""
        return d
    }

    var isValid: Bool {
        nameError == nil && titleError == nil && destinationsError == nil &&
        rehearsalError == nil && allDestinations.allSatisfy { !$0.platform.trimmingCharacters(in: .whitespaces).isEmpty && Self.urlError($0.rtmpURL) == nil && Self.keyError($0.streamKey) == nil }
    }
}

struct ProfilesSheet: View {
    @ObservedObject var model: AppModel
    var onClose: () -> Void

    @StateObject private var vm = ProfilesVM()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let profileStore = ProfileStore()
    private let keyStore = StreamKeyStore()
    private let logoStore = LogoStore()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Profiles").font(.ui(.title, .semibold)).tracking(-0.3)
                Spacer()
                Button("Done") { close() }
                    .buttonStyle(StreamyButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).frame(height: 52)
            HStack(spacing: 0) {
                clientList.frame(width: 264)
                detail
            }
        }
        // A tall window gets a tall sheet, so a whole destination fits without scrolling.
        .frame(width: 820, height: min(760, max(560, model.windowHeight - 140)))
        .background(Theme.canvas)
        .foregroundStyle(Theme.textPrimary)
        .onAppear(perform: load)
        .sheet(isPresented: $model.showStopOverProfiles) { StopSheet(model: model) }
        // Attached to this sheet: an app-modal NSAlert opens behind it and makes the app look frozen.
        // No .destructive role: macOS draws it red, and red means on air here.
        .alert("Discard unsaved changes?", isPresented: $vm.confirmDiscard) {
            Button("Keep Editing", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Discard Changes") { onClose() }
        } message: {
            Text("Clients with a dot beside their name have edits that aren't saved.")
        }
        .alert("Delete \(vm.pendingDelete?.clientName ?? "client")?", isPresented: $vm.confirmDelete, presenting: vm.pendingDelete) { draft in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Delete \(draft.clientName)") { delete(draft) }
        } message: { _ in
            Text("Its profile file moves to the Trash and its stream keys are removed from this Mac.")
        }
    }

    /// Done/Esc with unsaved edits asks first instead of silently dropping them.
    private func close() {
        if model.mock == nil, vm.drafts.contains(where: isDirty) {
            vm.confirmDiscard = true
            return
        }
        onClose()
    }

    // MARK: list

    private var clientList: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(vm.drafts) { d in
                        let selected = d.id == vm.selection
                        Button { vm.selection = d.id } label: {
                            HStack(spacing: 10) {
                                ClientLogo(name: d.clientName, path: d.thumbnailPath, unsaved: d.newLogo, size: 36)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(d.clientName.isEmpty ? "New Client" : d.clientName).font(.ui(.body, .medium)).lineLimit(1)
                                    Text(d.showTitle.isEmpty ? "—" : d.showTitle).font(.ui(.caption)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                                }
                                Spacer()
                                if d.id == model.activeClientId {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                                        .help("Loaded in OBS").accessibilityLabel("Loaded")
                                }
                                if isDirty(d) { Circle().fill(Theme.textSecondary).frame(width: 6, height: 6).help("Unsaved changes").accessibilityLabel("Unsaved changes") }
                            }
                            .padding(.horizontal, 8).frame(height: 52)
                        }
                        .buttonStyle(SoftButtonStyle(selected: selected))
                    }
                }
                .padding(8)
            }
            HStack(spacing: 4) {
                Button { addClient() } label: { Image(systemName: "plus") }
                    .buttonStyle(SoftButtonStyle(square: 28)).help("Add client")
                Button { deleteSelected() } label: { Image(systemName: "minus") }
                    .buttonStyle(SoftButtonStyle(square: 28)).help("Delete client (moves its file to the Trash)")
                    .disabled(vm.selection == nil || isLockedSelection)
                    .accessibilityLabel("Delete client")
                Button { duplicateSelected() } label: { Image(systemName: "plus.square.on.square") }
                    .buttonStyle(SoftButtonStyle(square: 28)).help("Duplicate client, without its stream keys")
                    .accessibilityLabel("Duplicate client")
                    .disabled(vm.selection == nil)
                Spacer()
            }
            .padding(.horizontal, 8).frame(height: 44)
        }
        .background(Theme.card)
    }

    // MARK: detail

    private var isLockedSelection: Bool {
        vm.selection != nil && vm.selection == model.activeClientId && model.isLocked
    }

    @ViewBuilder
    private var detail: some View {
        if let idx = vm.drafts.firstIndex(where: { $0.id == vm.selection }) {
            let locked = isLockedSelection
            VStack(spacing: 0) {
                ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if locked {
                            HStack(spacing: 8) {
                                Image(systemName: "lock.fill").foregroundStyle(Theme.textSecondary)
                                Text("This client is on air. Stop the stream to edit it.").font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                            }
                        }
                        LogoEditor(draft: $vm.drafts[idx]).id(vm.drafts[idx].id)
                        // A new client's empty fields aren't mistakes yet. The line by Save says what's still needed.
                        let quiet = vm.drafts[idx].isNew
                        field("Client Name", text: $vm.drafts[idx].clientName, error: quiet ? nil : vm.drafts[idx].nameError, prompt: "e.g. Hillside Church", autofocus: quiet)
                            .id(vm.drafts[idx].id)
                        field("Show Title", text: $vm.drafts[idx].showTitle, error: quiet ? nil : vm.drafts[idx].titleError, prompt: "e.g. Sunday Evening Service")

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Destinations").font(.ui(.heading, .semibold))
                                Spacer()
                                Button {
                                    let new = ClientDraft.Dest(id: Destination.newID(), platform: "", aspect: .landscape, rtmpURL: "", streamKey: "")
                                    addStream(new.id) { vm.drafts[idx].destinations.append(new) }
                                } label: {
                                    Label("Add Destination", systemImage: "plus").font(.ui(.caption, .medium))
                                }
                                .buttonStyle(SoftButtonStyle(padding: 6))
                            }
                            if let e = vm.drafts[idx].destinationsError { errorText(e) }
                            if vm.drafts[idx].destinations.filter({ $0.aspect == .landscape }).count > 1 {
                                Text("Go Live streams to every 16:9 destination at once. Each one is a separate upload, so \(vm.drafts[idx].destinations.filter { $0.aspect == .landscape }.count) of them need that many times the bitrate.")
                                    .font(.ui(.caption)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                            }
                            ForEach($vm.drafts[idx].destinations) { $dest in
                                DestinationEditor(dest: $dest, quiet: quiet || vm.justAdded == dest.id) {
                                    vm.drafts[idx].destinations.removeAll { $0.id == dest.id }
                                }
                                .id(dest.id).transition(cardTransition)
                            }
                        }

                        rehearsalSection($vm.drafts[idx], quiet: quiet)

                        Toggle(isOn: $vm.drafts[idx].recordShows) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Record every show").font(.ui(.heading, .semibold))
                                Text("OBS saves a copy on this Mac, so a lost connection doesn't lose the show.")
                                    .font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch).controlSize(.small)

                        VStack(alignment: .leading, spacing: 6) {
                            label("Notes (optional)")
                            NotesField(text: $vm.drafts[idx].notes)
                        }
                    }
                    .padding(20)
                    .disabled(locked)
                }
                // What was just added is where the work is, so bring all of it into view.
                .onChange(of: vm.justAdded) { _, id in
                    guard let id else { return }
                    withAnimation(reduceMotion ? nil : Theme.easeOut(0.25)) { scroll.scrollTo(id, anchor: .center) }
                }
                }
                // Content fades out under the buttons instead of being cut off.
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [Theme.canvas.opacity(0), Theme.canvas], startPoint: .top, endPoint: .bottom)
                        .frame(height: 20).allowsHitTesting(false)
                }
                HStack(spacing: 8) {
                    if let saveError = vm.saveError { Text(saveError).font(.ui(.caption)).foregroundStyle(Theme.warning).lineLimit(2) }
                    else if !locked, isDirty(vm.drafts[idx]), let p = vm.drafts[idx].firstProblem {
                        Text("Can't save yet. \(p)").font(.ui(.caption)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    } else if vm.drafts[idx].isNew, !isDirty(vm.drafts[idx]) {
                        Text("Stream keys stay on this Mac and are never shown on the main screen.").font(.ui(.caption)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    }
                    Spacer()
                    Button("Revert") { revert(idx) }
                        .buttonStyle(StreamyButtonStyle())
                        .disabled(!isDirty(vm.drafts[idx]) || vm.drafts[idx].isNew || locked)
                    Button("Save") { save(idx) }
                        .buttonStyle(StreamyButtonStyle(fill: Theme.textPrimary, text: Theme.canvas))
                        .disabled(!vm.drafts[idx].isValid || !isDirty(vm.drafts[idx]) || locked)
                        .keyboardShortcut("s", modifiers: .command)
                }
                .padding(.horizontal, 16).frame(height: 52)
            }
        } else {
            VStack(spacing: 12) {
                Text("No client selected").font(.ui(.body)).foregroundStyle(Theme.textSecondary)
                Button("Add Client") { addClient() }.buttonStyle(StreamyButtonStyle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// A new card settles in where it was asked for. Removing one is instant on purpose: a card that is still
    /// fading out would be bound to a stream that's no longer in the list.
    private var cardTransition: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .top)), removal: .identity)
    }

    private func addStream(_ id: String, _ add: () -> Void) {
        // Marked as new before it appears, or its empty fields flash as mistakes.
        withAnimation(reduceMotion ? nil : Theme.easeOut(0.25)) { vm.justAdded = id; add() }
    }

    private func rehearsalSection(_ draft: Binding<ClientDraft>, quiet: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Rehearsal").font(.ui(.heading, .semibold))
                Spacer()
                if draft.wrappedValue.rehearsal == nil {
                    Button {
                        let new = ClientDraft.newYouTube()
                        addStream(new.id) { draft.wrappedValue.rehearsal = new }
                    } label: {
                        Label("Add Rehearsal Stream", systemImage: "plus").font(.ui(.caption, .medium))
                    }
                    .buttonStyle(SoftButtonStyle(padding: 6))
                }
            }
            Text("A separate stream to practise on. Set it to private or unlisted on the platform: Streamy can't check that for you.")
                .font(.ui(.caption)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let dest = Binding(draft.rehearsal) {
                DestinationEditor(dest: dest, quiet: quiet || vm.justAdded == dest.wrappedValue.id, showsAspect: false) { draft.wrappedValue.rehearsal = nil }
                    .id(dest.wrappedValue.id).transition(cardTransition)
                if let e = draft.wrappedValue.rehearsalError { errorText(e) }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
    }

    private func errorText(_ text: String) -> some View {
        Text(text).font(.ui(.caption)).foregroundStyle(Theme.warning)
    }

    private func field(_ title: String, text: Binding<String>, error: String?, prompt: String, autofocus: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            label(title)
            StreamyField(prompt: prompt, text: text, invalid: error != nil, label: title, autofocus: autofocus)
            if let error { errorText(error) }
        }
    }

    // MARK: data

    /// A new client nobody has typed into isn't unsaved work, so closing doesn't ask about it.
    private func isDirty(_ d: ClientDraft) -> Bool {
        (d.isNew ? vm.blank[d.id] : vm.original.first(where: { $0.id == d.id })) != d
    }

    private func load() {
        let profiles = model.mock != nil ? model.clients : profileStore.list()
        let keyFor: (String) -> String = model.mock != nil ? { _ in "live_8842_mock_key" } : { keyStore.key(for: $0) ?? "" }
        vm.drafts = profiles.map { ClientDraft(profile: $0, keys: keyFor) }
        vm.original = vm.drafts
        vm.selection = vm.selection ?? model.activeClientId ?? vm.drafts.first?.id
        // First run, or "Add Client" on the main screen: open straight onto the form.
        if model.startNewClient || vm.drafts.isEmpty { addClient() }
        model.startNewClient = false
    }

    private func addClient() {
        var d = ClientDraft(newWith: Set(vm.drafts.map(\.id)))
        d.id = "new-" + UUID().uuidString.prefix(6).lowercased()
        vm.blank[d.id] = d
        vm.drafts.append(d)
        vm.selection = d.id
    }

    private func duplicateSelected() {
        guard let source = vm.drafts.first(where: { $0.id == vm.selection }) else { return }
        var d = source.duplicated()
        d.id = "new-" + UUID().uuidString.prefix(6).lowercased()
        vm.drafts.append(d)
        vm.selection = d.id
    }

    private func revert(_ idx: Int) {
        if let o = vm.original.first(where: { $0.id == vm.drafts[idx].id }) { vm.drafts[idx] = o }
    }

    private func deleteSelected() {
        guard let id = vm.selection, let draft = vm.drafts.first(where: { $0.id == id }) else { return }
        if draft.isNew || model.mock != nil { remove(draft); return }
        vm.pendingDelete = draft
        vm.confirmDelete = true
    }

    /// Every destination id still in a saved profile. Never drop a key another client is using.
    private func idsInUse() -> Set<String> { Set(profileStore.list().flatMap(\.allDestinations).map(\.id)) }

    private func delete(_ draft: ClientDraft) {
        // The stream can start from the Stream Deck or an AI agent while the prompt is open.
        guard !(draft.id == model.activeClientId && model.isLocked) else {
            vm.saveError = "\(draft.clientName) is on air. Stop the stream to delete it."
            return
        }
        do {
            try profileStore.delete(draft.id)
            let saved = vm.original.first { $0.id == draft.id }?.allDestinations.map(\.id) ?? []
            try keyStore.removeKeys(except: idsInUse(), among: draft.allDestinations.map(\.id) + saved)
            logoStore.remove(vm.original.first { $0.id == draft.id }?.thumbnailPath ?? "")
        } catch { vm.saveError = error.localizedDescription; return }
        remove(draft)
    }

    private func remove(_ draft: ClientDraft) {
        vm.drafts.removeAll { $0.id == draft.id }
        vm.original.removeAll { $0.id == draft.id }
        vm.selection = vm.drafts.first?.id
        model.profilesChanged(activeEdited: false)
    }

    private func save(_ idx: Int) {
        vm.saveError = nil
        var draft = vm.drafts[idx]
        if draft.isNew {
            var base = ClientProfile.slug(from: draft.clientName)
            let taken = Set(vm.drafts.filter { $0.id != draft.id }.map(\.id))
            if taken.contains(base) { base += "-" + UUID().uuidString.prefix(4).lowercased() }
            draft.id = base
        }
        guard model.mock == nil else { return }
        do {
            let previousDestIDs = vm.original.first(where: { $0.id == draft.id })?.allDestinations.map(\.id) ?? []
            // Keys first: if they can't be saved, the profile must not point at a destination without one.
            for d in draft.allDestinations { try keyStore.setKey(d.streamKey, for: d.id) }
            let oldLogo = vm.original.first(where: { $0.id == draft.id })?.thumbnailPath ?? ""
            if let logo = draft.newLogo { draft.thumbnailPath = try logoStore.save(logo, for: draft.id); draft.newLogo = nil }
            try profileStore.save(draft.profile)
            if oldLogo != draft.thumbnailPath { logoStore.remove(oldLogo) }
            try keyStore.removeKeys(except: idsInUse(), among: previousDestIDs)
        } catch {
            vm.saveError = error.localizedDescription
            return
        }
        let wasActive = draft.id == model.activeClientId
        draft.isNew = false
        let oldID = vm.drafts[idx].id
        vm.drafts[idx] = draft
        vm.original.removeAll { $0.id == oldID || $0.id == draft.id }
        vm.original.append(draft)
        vm.selection = draft.id
        model.profilesChanged(activeEdited: wasActive)
    }
}

struct DestinationEditor: View {
    @Binding var dest: ClientDraft.Dest
    /// In a client that hasn't been saved yet, an empty field is just not filled in yet.
    var quiet = false
    /// A rehearsal is always 16:9, like OBS's own output.
    var showsAspect = true
    var onRemove: () -> Void
    @StateObject private var ui = EditorUI()

    private func problem(_ text: String, _ check: (String) -> String?) -> String? {
        quiet && text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : check(text)
    }

    private static let platforms = ["YouTube", "Facebook", "Instagram", "Twitch", "TikTok", "LinkedIn", "Vimeo", "Restream", "Custom RTMP"]

    /// Platforms whose server address is the same for everyone. The others issue one per event.
    private static let oldYouTube = "rtmp://a.rtmp.youtube.com/live2"

    /// Encrypted wherever the platform offers it, because the stream key travels with the video.
    static let servers = [
        "YouTube": "rtmps://a.rtmps.youtube.com:443/live2",
        "Facebook": "rtmps://live-api-s.facebook.com:443/rtmp/",
        "Instagram": "rtmps://live-upload.instagram.com:443/rtmp/",
        "Twitch": "rtmp://live.twitch.tv/app",
        "Restream": "rtmp://live.restream.io/live",
    ]

    /// Fills in the server, but never replaces an address someone typed.
    private func choose(_ platform: String) {
        dest.platform = platform
        let url = dest.rtmpURL.trimmingCharacters(in: .whitespaces)
        if url.isEmpty || Self.servers.values.contains(url) || url == Self.oldYouTube { dest.rtmpURL = Self.servers[platform] ?? "" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StreamyField(prompt: "Platform", text: $dest.platform, label: "Platform").frame(maxWidth: 180)
                Menu {
                    ForEach(Self.platforms, id: \.self) { p in Button(p) { choose(p) } }
                } label: { Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)) }
                .menuStyle(.button).buttonStyle(SoftButtonStyle(square: 28)).menuIndicator(.hidden).fixedSize()
                .help("Choose a platform").accessibilityLabel("Choose a platform")
                if showsAspect { AspectSwitch(aspect: $dest.aspect) }
                Spacer()
                Button(role: .destructive) { onRemove() } label: { Image(systemName: "trash").font(.system(size: 12)) }
                    .buttonStyle(SoftButtonStyle(square: 28)).foregroundStyle(Theme.textSecondary).help("Remove destination").accessibilityLabel("Remove destination")
            }
            if !quiet, dest.platform.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Platform is required.").font(.ui(.caption)).foregroundStyle(Theme.warning)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Server").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                let urlProblem = problem(dest.rtmpURL, ClientDraft.urlError)
                StreamyField(prompt: "rtmp://server/app", text: $dest.rtmpURL, invalid: urlProblem != nil, mono: true, label: "Server address")
                if let e = urlProblem { Text(e).font(.ui(.caption)).foregroundStyle(Theme.warning) }
                else if dest.rtmpURL.trimmingCharacters(in: .whitespaces) == Self.oldYouTube {
                    HStack(spacing: 8) {
                        Text("This address sends your stream key unencrypted.").font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                        Button("Use the Encrypted One") { dest.rtmpURL = Self.servers["YouTube"]! }.buttonStyle(SoftButtonStyle(padding: 6)).font(.ui(.caption, .medium))
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Stream key").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                let keyProblem = problem(dest.streamKey, ClientDraft.keyError)
                HStack(spacing: 4) {
                    StreamyField(prompt: "Paste the key from the platform", text: $dest.streamKey, invalid: keyProblem != nil, mono: true, secure: !ui.reveal, label: "Stream key")
                    Button { ui.reveal.toggle() } label: { Image(systemName: ui.reveal ? "eye.slash" : "eye").symbolSwap(value: ui.reveal) }
                        .buttonStyle(SoftButtonStyle(square: 28)).help(ui.reveal ? "Hide stream key" : "Reveal stream key")
                        .accessibilityLabel(ui.reveal ? "Hide stream key" : "Reveal stream key")
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(dest.streamKey, forType: .string)
                        // Clipboard managers skip items marked this way, and the key doesn't linger after it's pasted.
                        NSPasteboard.general.setString("", forType: .init("org.nspasteboard.ConcealedType"))
                        let copy = NSPasteboard.general.changeCount
                        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
                            if NSPasteboard.general.changeCount == copy { NSPasteboard.general.clearContents() }
                        }
                        ui.copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { ui.copied = false }
                    } label: { Image(systemName: ui.copied ? "checkmark" : "doc.on.doc").symbolSwap(value: ui.copied) }
                        .buttonStyle(SoftButtonStyle(square: 28)).help("Copy stream key").disabled(dest.streamKey.isEmpty)
                        .accessibilityLabel("Copy stream key")
                }
                if let e = keyProblem { Text(e).font(.ui(.caption)).foregroundStyle(Theme.warning) }
            }
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

private struct NotesField: View {
    @Binding var text: String
    @FocusState private var focused: Bool
    var body: some View {
        TextEditor(text: $text)
            .font(.ui(.body)).scrollContentBackground(.hidden).scrollIndicators(.never).focused($focused)
            .padding(6).frame(height: 64)
            .modifier(FieldSurface(focused: focused))
            .accessibilityLabel("Notes")
    }
}

final class ProfilesVM: ObservableObject {
    @Published var drafts: [ClientDraft] = []
    @Published var original: [ClientDraft] = []
    @Published var selection: String?
    @Published var saveError: String?
    @Published var confirmDiscard = false
    @Published var confirmDelete = false
    @Published var pendingDelete: ClientDraft?
    /// The stream just added to the form: it's scrolled to, and its empty fields aren't mistakes yet.
    @Published var justAdded: String?
    /// Each new client as it was created, to tell "untouched" from "being filled in".
    var blank: [String: ClientDraft] = [:]
}

final class EditorUI: ObservableObject {
    @Published var reveal = false
    @Published var copied = false
}
