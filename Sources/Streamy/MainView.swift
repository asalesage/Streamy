import SwiftUI
import StreamyCore

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model)
            GeometryReader { geo in
                // The rail stays readable and stops growing at 400; the preview gets the rest.
                let rail = min(400, max(340, geo.size.width * 0.27))
                HStack(alignment: .top, spacing: Theme.cardGap) {
                    PreviewColumn(model: model)
                    ActionRail(model: model).frame(width: rail)
                }
                .padding([.horizontal, .bottom], Theme.windowPadding)
                .padding(.top, 4)
                .onAppear { model.windowHeight = geo.size.height + 56 }
                .onChange(of: geo.size.height) { model.windowHeight = $1 + 56 }
            }
        }
        // The bar is the title bar: one strip with the window buttons in it, not a second row under them.
        .ignoresSafeArea(.container, edges: .top)
        .background(Theme.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.textPrimary)
        .frame(minWidth: 960, minHeight: 640)
    }
}

// MARK: - Top bar

struct TopBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            ClientPicker(model: model)
            Spacer(minLength: 16)
            HealthPill(label: "OBS", style: obsStyle, detail: obsDetail, offerOBS: model.serviceReachable && model.snapshot?.obsConnected == false)
            HealthPill(label: "ATEM", style: atemStyle, detail: atemDetail)
            Button("Profiles…") { model.showProfiles = true }
                .buttonStyle(StreamyButtonStyle())
                .fixedSize()
                .keyboardShortcut(",", modifiers: .command)
        }
        .padding(.trailing, Theme.windowPadding)
        // Clear of the close, minimise and zoom buttons, which full screen hides.
        .padding(.leading, model.isFullScreen ? Theme.windowPadding : 84)
        .frame(height: 52)
    }

    private var obsDetail: String {
        guard model.serviceReachable else { return "The Streamy service isn't running, so OBS can't be checked." }
        guard let s = model.snapshot else { return "Checking…" }
        return s.obsConnected ? "Connected and responding." : (s.obsDetail ?? "OBS isn't connected.")
    }

    private var atemDetail: String {
        guard model.serviceReachable else { return "The Streamy service isn't running, so the ATEM can't be checked." }
        guard let s = model.snapshot else { return "Checking…" }
        guard s.atem.signal else { return s.atem.detail ?? "No ATEM signal." }
        let via = s.atem.connection.map { " over \($0)" } ?? ""
        return "Video is arriving\(via) and is in the program scene. The light can't tell program from multiview, so check the preview."
    }

    private var obsStyle: DotStyle {
        guard model.serviceReachable, let s = model.snapshot else { return .idle }
        return s.obsConnected ? .healthy : .warning
    }

    private var atemStyle: DotStyle {
        guard model.serviceReachable, let s = model.snapshot, s.obsConnected else { return .idle }
        return s.atem.signal ? .healthy : .warning
    }
}

struct ClientPicker: View {
    @ObservedObject var model: AppModel
    @StateObject private var open = Flag()

    var body: some View {
        let locked = model.isLocked
        if locked {
            label(locked: true)
                .help("Locked while on air")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Client: \(model.snapshot?.activeClientName ?? "none"), locked while on air")
        } else {
            menu
        }
    }

    private var menu: some View {
        Button { open.on.toggle() } label: { label(locked: false) }
            .buttonStyle(SoftButtonStyle(padding: 6))
            .padding(.leading, -6) // The logo stays on the window's left margin.
            .disabled(!model.serviceReachable || model.busy)
            .help("Switch client")
            .accessibilityLabel("Client: \(model.snapshot?.activeClientName ?? "none"). Switch client")
            .popover(isPresented: $open.on, arrowEdge: .bottom) { ClientList(model: model) { open.on = false } }
    }

    private var name: String {
        if case .switching(let name) = model.progress { return "Loading \(name)…" }
        return model.snapshot?.activeClientName ?? "No client loaded"
    }

    /// Small on purpose: the rail shows who is loaded, this is where you change it.
    private func label(locked: Bool) -> some View {
        HStack(spacing: 10) {
            if let c = model.activeClient { ClientLogo(client: c, size: 28) }
            // The old name goes at once, so two names are never read on top of each other.
            ZStack(alignment: .leading) {
                Text(name).font(.ui(.heading, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    .id(name).transition(.replacing)
            }
            .animation(Theme.easeOut(0.2), value: name)
            Image(systemName: locked ? "lock.fill" : "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
        }
        .contentShape(Rectangle())
    }
}

/// Logos at a size you can recognise across the desk; a system menu only allows tiny icons.
struct ClientList: View {
    @ObservedObject var model: AppModel
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.clients.isEmpty {
                Text("No clients yet").font(.ui(.body)).foregroundStyle(Theme.textSecondary).padding(12)
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.clients) { client in
                        let current = client.id == model.snapshot?.activeClientId
                        Button {
                            close()
                            model.switchClient(client.id)
                        } label: {
                            HStack(spacing: 12) {
                                ClientLogo(client: client, size: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(client.clientName).font(.ui(.heading, .semibold)).lineLimit(1)
                                    Text(client.showTitle).font(.ui(.caption)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if current { Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)) }
                            }
                        }
                        .buttonStyle(SoftButtonStyle(selected: current, padding: 8))
                        .accessibilityLabel("\(client.clientName), \(client.showTitle)\(current ? ", loaded" : "")")
                    }
                }
            }
            .frame(height: min(CGFloat(model.clients.count) * 62, 434))
            Button { close(); model.showProfiles = true } label: {
                Text("Edit Profiles…").font(.ui(.body, .medium)).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(SoftButtonStyle(padding: 8))
        }
        .padding(8).frame(width: 360)
        .foregroundStyle(Theme.textPrimary)
        .presentationBackground(Theme.card)
    }
}

/// Click for the full story and the fix. The dot alone can't say what to do.
struct HealthPill: View {
    var label: String
    var style: DotStyle
    var detail: String
    var offerOBS = false
    @StateObject private var open = Flag()

    var body: some View {
        Button { open.on.toggle() } label: {
            HStack(spacing: 6) {
                StatusDot(style: style)
                Text(label).font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
        }
        .buttonStyle(SoftButtonStyle(capsule: true))
        .fixedSize()
        .help(detail)
        .accessibilityLabel("\(label): \(style == .healthy ? "healthy" : detail)")
        .popover(isPresented: $open.on, arrowEdge: .bottom) {
            HealthDetail(label: label, style: style, detail: detail, offerOBS: offerOBS) { open.on = false }
        }
    }
}

/// Opens OBS, or brings it to the front when it's already running.
@MainActor func openOBS() {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") else { return }
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
}

struct HealthDetail: View {
    var label: String
    var style: DotStyle
    var detail: String
    var offerOBS: Bool
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(style: style)
                Text(label).font(.ui(.body, .semibold))
            }
            Text(detail).font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if offerOBS {
                Button("Open OBS") { openOBS(); close() }
                .buttonStyle(StreamyButtonStyle())
            }
        }
        .padding(16).frame(width: 280, alignment: .leading)
        .foregroundStyle(Theme.textPrimary)
        .presentationBackground(Theme.card) // The default see-through popover makes grey text unreadable.
    }
}

// MARK: - Preview + telemetry

/// The only view that redraws when a new picture arrives.
struct ProgramPicture: View {
    @ObservedObject var feed: PreviewFeed
    var message: String

    var body: some View {
        ZStack {
            Color.black
            if let img = feed.image {
                Image(nsImage: img).resizable().aspectRatio(16 / 9, contentMode: .fit)
                    .opacity(feed.frozen ? 0.35 : 1)
                if feed.frozen {
                    VStack(spacing: 6) {
                        Image(systemName: "pause.circle").font(.system(size: 24))
                        Text("Preview stopped updating").font(.ui(.body, .semibold))
                        Text("This is an old picture.").font(.ui(.caption))
                    }
                    .foregroundStyle(Theme.warningOnVideo)
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "video.slash").font(.system(size: 22))
                    Text(message).font(.ui(.body)).multilineTextAlignment(.center)
                }
                .foregroundStyle(Theme.onVideo).padding(24)
            }
        }
        // Only the picture arriving, leaving or freezing. Frame to frame it's video, and is never blended.
        .animation(Theme.easeOut(0.2), value: feed.image == nil)
        .animation(Theme.easeOut(0.2), value: feed.frozen)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(feed.frozen ? "Program preview, stopped updating" : (feed.image == nil ? "Program preview: \(message)" : "Program preview"))
    }
}

struct PreviewColumn: View {
    @ObservedObject var model: AppModel
    private let frame = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)

    var body: some View {
        VStack(spacing: Theme.cardGap) {
            ZStack(alignment: .topLeading) {
                ProgramPicture(feed: model.feed, message: previewMessage)
                OnAirPill(state: model.state, mayBeLive: model.mayBeLive, rehearsal: model.isRehearsal).padding(12)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .background {
                // Two finished shadows that cross-fade, so going live never redraws a blur every frame.
                ZStack {
                    frame.fill(Color.black).shadow(color: Theme.shadow, radius: 10, y: 4)
                    frame.fill(Color.black).shadow(color: Theme.onAir.opacity(0.6), radius: 16).opacity(onAir ? 1 : 0)
                }
                .animation(Theme.easeOut(0.25), value: onAir)
            }
            .accessibilityElement(children: .contain)
            .layoutPriority(1)

            TelemetryPanel(model: model).frame(minHeight: 76, maxHeight: .infinity)
        }
    }

    /// Red is for a real show. A rehearsal never glows.
    private var onAir: Bool { model.state.isLive && !model.isRehearsal }

    private var previewMessage: String {
        if !model.serviceReachable { return "The Streamy service isn't running" }
        guard let s = model.snapshot else { return "Connecting…" }
        if !s.obsConnected { return "OBS isn't connected" }
        return s.atem.signal ? "Waiting for preview…" : (s.atem.detail ?? "No ATEM signal")
    }
}

struct OnAirPill: View {
    var state: StreamState
    var mayBeLive = false
    var rehearsal = false

    var body: some View {
        // Leading, so one label fades into the next from the same corner.
        ZStack(alignment: .leading) {
            switch state {
            case .live(let startedAt) where rehearsal:
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    pill("REHEARSAL · \(Self.clock(ctx.date.timeIntervalSince(startedAt)))", color: Theme.warningOnVideo)
                }
            case .error:
                pill("NOT STREAMING", color: Theme.warningOnVideo)
            case .standby where rehearsal:
                pill("REHEARSAL", color: Theme.warningOnVideo)
            case .live(let startedAt):
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    HStack(spacing: 6) {
                        Circle().fill(.white).frame(width: 6, height: 6)
                        Text("ON AIR · \(Self.clock(ctx.date.timeIntervalSince(startedAt)))")
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10).frame(height: 26)
                .background(Theme.onAirFill, in: Capsule())
                .accessibilityLabel("On air")
            case .connecting:
                pill("STARTING…")
            case .stopping:
                pill("ENDING…")
            case .disconnected where mayBeLive:
                pill("MAY STILL BE LIVE", color: Theme.warningOnVideo)
            case .disconnected:
                pill("OFFLINE")
            default:
                pill("STANDBY")
            }
        }
        .font(.ui(.caption, .semibold).monospacedDigit())
        .tracking(0.4)
        .animation(Theme.easeOut(0.25), value: "\(state.wire.state) \(mayBeLive) \(rehearsal)")
    }

    private func pill(_ text: String, color: Color = Color.white.opacity(0.85)) -> some View {
        Text(text)
            .foregroundStyle(color)
            .padding(.horizontal, 10).frame(height: 26)
            .background(Color(white: 0.14).opacity(0.85), in: Capsule()) // Still a tag on a black picture.
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

struct TelemetryPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let t = (model.serviceReachable ? model.snapshot?.telemetry : nil) ?? Telemetry()
        let live = model.state.isLive
        let bitrateLow = t.bitrateLow == true
        VStack(spacing: 0) {
            if !live && !model.mayBeLive {
                if model.readiness.isEmpty || model.state.isOnAir { offAir(fps: t.fps) } else { ReadyCheck(items: model.readiness, fps: t.fps, lastShow: model.snapshot?.lastShow, ended: model.streamError != nil, rehearsal: model.isRehearsal) }
            } else {
            HStack(alignment: .top, spacing: 0) {
                metric("Bitrate", live ? t.bitrateKbps.map { String(format: "%.1f", $0 / 1000) } : nil, unit: "Mbps", warn: bitrateLow)
                metric("Frame rate", t.fps.map { String(format: "%.2f", $0) }, unit: "fps", warn: (t.fps ?? 60) < 24)
                // While it's happening, show the same number as the warning; afterwards, the total for the show.
                if live, let now = t.recentDroppedPercent, now >= 1 {
                    metric("Dropped", String(format: "%.1f%%", now), unit: "now", warn: true)
                } else {
                    metric("Dropped", live ? t.droppedFrames.map { "\($0)" } : nil, unit: live ? droppedPercent(t) : "", warn: false)
                }
                SoundMetric(peakDb: t.audioPeakDb, silentSeconds: t.audioSilentSeconds)
            }
            .padding(16)
            BitrateGraph(values: live ? model.bitrateHistory : [], warn: bitrateLow, starting: live)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The checklist fades into the live numbers and back. The numbers themselves just change.
        .animation(Theme.easeOut(0.25), value: live || model.mayBeLive)
        .animation(Theme.easeOut(0.25), value: model.readiness.isEmpty || model.state.isOnAir)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .panel()
    }

    private var offAirMessage: String {
        if !model.serviceReachable { return "Nothing to show until Streamy's service is running" }
        if model.state == .stopping || model.progress == .ending { return model.isRehearsal ? "Ending the rehearsal…" : "Ending the stream…" }
        if model.state.isOnAir || model.progress == .starting { return "Connecting. Stream health shows here once it's live." }
        return "Stream health shows here once you're live"
    }

    /// Three dashes say nothing. Off air, only the frame rate is real.
    private func offAir(fps: Double?) -> some View {
        VStack(spacing: 4) {
            Text(offAirMessage).font(.ui(.body)).foregroundStyle(Theme.textSecondary)
            if let fps {
                Text("OBS is running at \(String(format: "%.2f", fps)) fps").font(.ui(.caption).monospacedDigit())
                    .foregroundStyle(fps < 24 ? Theme.warning : Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func droppedPercent(_ t: Telemetry) -> String {
        guard let n = t.droppedFrames, let total = t.totalFrames, total > 0 else { return "" }
        return String(format: "%.1f%%", Double(n) / Double(total) * 100)
    }

    private func metric(_ label: String, _ value: String?, unit: String, warn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value ?? "—").font(.ui(.metric, .semibold).monospacedDigit()).tracking(-0.5)
                    .foregroundStyle(value == nil ? Theme.textSecondary : (warn ? Theme.warning : Theme.textPrimary))
                if value != nil {
                    Text(unit).font(.ui(.caption, .medium)).foregroundStyle(warn ? Theme.warning : Theme.textSecondary)
                }
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Is sound reaching the stream? One number and a level bar, not a mixer.
struct SoundMetric: View {
    var peakDb: Double?
    var silentSeconds: Double?

    private var warn: Bool { (silentSeconds ?? 0) >= 10 }
    /// -60 dB and below is empty, 0 dB is full.
    private var fill: Double { peakDb.map { min(1, max(0, ($0 + 60) / 60)) } ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Sound").font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.ui(.metric, .semibold).monospacedDigit()).tracking(-0.5)
                    .foregroundStyle(peakDb == nil ? Theme.textSecondary : (warn ? Theme.warning : Theme.textPrimary))
                if peakDb != nil, silentSeconds == nil {
                    Text("dB").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                } else if let s = silentSeconds, warn {
                    Text("\(Int(s)) s").font(.ui(.caption, .medium)).foregroundStyle(Theme.warning)
                }
            }
            .lineLimit(1)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.control)
                    Capsule().fill(warn ? Theme.warning : Theme.healthy).frame(width: max(0, geo.size.width * fill))
                        .motion(Theme.easeOut(0.25), value: fill)
                }
            }
            .frame(width: 88, height: 4).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sound")
        .accessibilityValue(peakDb == nil ? "no levels" : (silentSeconds != nil ? "silent" : "peak \(Int(peakDb ?? 0)) decibels"))
    }

    private var value: String {
        guard let peakDb else { return "—" }
        return silentSeconds != nil ? "Silent" : String(format: "%.0f", peakDb).replacingOccurrences(of: "-", with: "−")
    }
}

/// The last minute of bitrate, so a dip can be told apart from a trend.
struct BitrateGraph: View {
    var values: [Double]
    var warn: Bool
    /// Live, but too new to draw.
    var starting = false

    var body: some View {
        GeometryReader { geo in
            if geo.size.height > 40 {
                if values.count > 1 {
                    let color = warn ? Theme.warning : Theme.textPrimary
                    ZStack(alignment: .bottomLeading) {
                        area(in: geo.size).fill(LinearGradient(colors: [color.opacity(0.16), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                        line(in: geo.size).stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        // Where "now" is, so the eye lands on the newest value.
                        if let now = points(in: geo.size).last {
                            Circle().fill(color).frame(width: 6, height: 6).position(x: now.x - 3, y: now.y)
                        }
                        Text("Bitrate, last minute").font(.ui(.caption)).foregroundStyle(Theme.textSecondary).padding(16)
                    }
                } else {
                    Text(starting ? "The bitrate graph starts in a moment" : "No numbers while the connection is down").font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// Always from zero, so a small wobble looks small. New samples enter on the right.
    private func points(in size: CGSize) -> [CGPoint] {
        let top = max(values.max() ?? 1, 1) * 1.15
        let step = size.width / 59
        return values.enumerated().map { i, v in
            CGPoint(x: size.width - CGFloat(values.count - 1 - i) * step, y: size.height * (1 - CGFloat(v / top)))
        }
    }
    private func line(in size: CGSize) -> Path { Path { $0.addLines(points(in: size)) } }
    private func area(in size: CGSize) -> Path {
        let p = points(in: size)
        return Path { path in
            path.addLines(p)
            path.addLine(to: CGPoint(x: p.last!.x, y: size.height))
            path.addLine(to: CGPoint(x: p.first!.x, y: size.height))
            path.closeSubpath()
        }
    }
}

// MARK: - Right rail

/// One full-height surface: who, where to, and the button.
struct ActionRail: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Only this part scrolls, so End Stream is always on screen however long the list gets.
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ClientSummaryView(model: model)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.trailing, -14) // The scroll bar sits in the panel's margin, clear of the labels.
            PrimaryAction(model: model).layoutPriority(1)
        }
        .motion(Theme.easeOut(0.2), value: model.snapshot?.problems?.map(\.id) ?? [])
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .panel()
    }
}

struct ClientSummaryView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Settles in from just under full size, once the list has made room for it.
    private var noteTransition: AnyTransition {
        reduceMotion ? .replacing : .intoGap(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
    }

    /// What decides the layout here. Text that only changes its wording isn't in it.
    private var layout: [String] {
        [model.snapshot?.activeClientId ?? "", "\(model.snapshot == nil)", "\(model.isRehearsal)", "\(model.isLocked)", "\(model.serviceReachable)"]
            + (model.snapshot?.destinations ?? []).map { "\($0.id) \($0.status.rawValue)" }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.snapshot?.activeClientId == nil, model.serviceReachable, model.snapshot != nil, !model.mayBeLive {
                if model.clients.isEmpty { welcome.transition(.replacing) } else { chooser.transition(.replacing) }
            } else {
                // A different client is a different page, so all of it changes together.
                loaded.id(model.snapshot?.activeClientId).transition(.replacing)
            }
        }
        .motion(Theme.easeOut(0.2), value: layout)
    }

    /// First run: say what a client is and offer the one thing to do next.
    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to Streamy").font(.ui(.title, .semibold)).tracking(-0.4)
                Text("Add a client to get started. A client is a show: its name, its logo and where it streams.")
                    .font(.ui(.body)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("Add Client…") { model.addClient() }
                .buttonStyle(StreamyButtonStyle(height: 36))
        }
    }

    /// Clients exist but none is loaded: pick one right here.
    private var chooser: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Choose a client").font(.ui(.title, .semibold)).tracking(-0.4)
                Text("Its destination is loaded into OBS. Nothing goes live until you say so.")
                    .font(.ui(.body)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 2) {
                ForEach(model.clients) { client in
                    Button { model.switchClient(client.id) } label: {
                        HStack(spacing: 12) {
                            ClientLogo(client: client, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(client.clientName).font(.ui(.heading, .medium)).lineLimit(1)
                                Text(client.showTitle).font(.ui(.caption)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(SoftButtonStyle(padding: 8))
                    .accessibilityLabel("Load \(client.clientName), \(client.showTitle)")
                }
            }
            .padding(.horizontal, -8) // Logos line up with the heading; the hover tint reaches past them.
            .disabled(model.busy)
        }
    }

    private var loaded: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 14) {
                if let c = model.activeClient { ClientLogo(client: c, size: 60) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.snapshot?.activeClientName ?? "No client loaded")
                        .font(.ui(.title, .semibold)).tracking(-0.4).lineLimit(2)
                    if let title = model.snapshot?.showTitle {
                        Text(title).font(.ui(.body)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    }
                }
            }
            // Trouble comes first: in a small window, anything lower can be scrolled out of sight.
            if let problems = model.snapshot?.problems, model.state.isOnAir, !problems.isEmpty {
                DegradedNote(problems: problems, live: model.state.isLive).transition(noteTransition)
            }
            // Nothing to choose during a real show.
            if model.isRehearsal || (model.activeClient?.rehearsal != nil && !model.isLocked) { RehearsalSwitch(model: model).transition(.intoGap()) }
            let dests = model.snapshot?.destinations ?? []
            if !dests.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Destinations").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                    ForEach(dests) { d in
                        // Without the service these are only the last known values, so don't claim "Live".
                        DestinationRow(dest: model.serviceReachable ? d : DestinationStatus(id: d.id, platform: d.platform, aspect: d.aspect, status: .unavailable, detail: "The Streamy service isn't running.", reason: .offline), rehearsal: model.isRehearsal, unknown: model.mayBeLive,
                                       explained: model.state.isOnAir && model.snapshot?.problems?.contains { $0.text == d.detail } == true)
                            .geometryGroup() // Its words and light travel with the row when the row moves.
                            .transition(.replacing)
                    }
                }
            }
            // The operator's own reminders for this show, where they'll be read: next to the button.
            if let notes = model.activeClient?.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Notes").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                    Text(notes).font(.ui(.body)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }
}

/// Which stream Go Live starts. Asks for a check because Streamy can't see a platform's privacy setting.
struct RehearsalSwitch: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { model.isRehearsal }, set: { model.setRehearsal($0) })) {
                Text("Rehearsal").font(.ui(.heading, .medium)).frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).controlSize(.small).tint(Theme.warning)
            .disabled(model.isLocked || model.busy || !model.serviceReachable)
            Text(model.isRehearsal ? "Streams only to your rehearsal destination. Check it's private on \(model.snapshot?.destinations.first?.platform ?? "the platform")." : "Off. Go Live starts the real show.")
                .font(.ui(.caption)).foregroundStyle(model.isRehearsal ? Theme.warning : Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct DestinationRow: View {
    var dest: DestinationStatus
    var rehearsal = false
    /// Contact is lost mid-show. "Offline" would read as if the stream had stopped.
    var unknown = false
    /// The warning above already says it, word for word.
    var explained = false

    /// Problems are written out. A tooltip is no use mid-show.
    private var problem: String? { !explained && (dest.status == .error || dest.status == .reconnecting) ? dest.detail : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if let problem {
                Text(problem).font(.ui(.caption)).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 18).padding(.bottom, 8)
            }
        }
        .help(dest.detail ?? label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(dest.platform) \(dest.aspect.rawValue): \(label)\(dest.detail.map { ". \($0)" } ?? "")")
    }

    private var row: some View {
        HStack(spacing: 10) {
            StatusDot(style: style)
            Text(dest.platform).font(.ui(.heading, .medium))
            Text(dest.aspect.rawValue)
                .font(.ui(.caption).monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
            Spacer()
            ZStack(alignment: .trailing) {
                Text(label).font(.ui(.caption)).foregroundStyle(labelColor).id(label).transition(.replacing)
            }
        }
        .frame(height: 36)
        .animation(Theme.easeOut(0.2), value: dest.status)
    }

    private var style: DotStyle {
        switch dest.status {
        case .ready: return .healthy
        case .live: return rehearsal ? .healthy : .onAir // Red is for a real show.
        case .reconnecting, .error: return .warning
        case .connecting, .unavailable: return .idle
        }
    }

    private var label: String {
        switch dest.status {
        case .ready: return "Ready"
        case .live: return rehearsal ? "Rehearsing" : "Live"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .error: return "Error"
        case .unavailable:
            switch dest.reason {
            case .needsPlugin: return "Needs plugin"
            case .setUpInOBS: return "Set up in OBS"
            case .relayOff: return "Relay off"
            case .notInShow: return "Not in this show"
            case .offline: return unknown ? "Unknown" : "Offline"
            case nil: return "Not set up"
            }
        }
    }

    private var labelColor: Color {
        switch dest.status {
        case .reconnecting, .error: return Theme.warning
        default: return Theme.textSecondary
        }
    }
}

struct DegradedNote: View {
    var problems: [Problem]
    var live = true
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(problems.enumerated()), id: \.element.id) { i, problem in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StatusDot(style: .warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(problem.text).font(.ui(.body, .medium)).foregroundStyle(Theme.warning)
                        // Said once, under the last problem it's the answer to.
                        if !problems[(i + 1)...].contains(where: { $0.hint == problem.hint }) {
                            Text(problem.hint).font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if live, !problems.contains(where: { ["wrong-place", "obs-hung", "reconnecting"].contains($0.id) }) {
                Text("The stream is still running.").font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}

/// Off air, the health panel answers the other question: is everything in place to go live?
/// Same shape as the live numbers, so the panel doesn't change character when the stream starts.
struct ReadyCheck: View {
    var items: [AppModel.Readiness]
    var fps: Double?
    var lastShow: ShowSummary?
    /// The last stream didn't end the way it should have, so don't sound as if all is well.
    var ended = false
    var rehearsal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            StatusDot(style: item.idle ? .idle : item.ok ? .healthy : .warning)
                            Text(item.label).font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                        }
                        Text(item.value).font(.ui(.heading, .medium)).lineLimit(3).minimumScaleFactor(0.85)
                            .foregroundStyle(item.idle ? Theme.textSecondary : item.ok ? Theme.textPrimary : Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(item.label): \(item.value)")
                }
            }
            Spacer(minLength: 8)
            if let lastShow {
                Text(Self.describe(lastShow)).font(.ui(.caption).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    .lineLimit(2).padding(.bottom, 4)
            }
            Text(footer).font(.ui(.caption).monospacedDigit())
                .foregroundStyle((fps ?? 60) < 24 ? Theme.warning : Theme.textSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static func describe(_ show: ShowSummary) -> String {
        let minutes = Int(show.duration / 60)
        let length = minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : (minutes >= 1 ? "\(minutes) min" : "\(Int(show.duration)) s")
        var parts = [(show.rehearsal == true ? "Last rehearsal: " : "Last show: ") + [show.clientName, length].compactMap { $0 }.joined(separator: ", ")]
        if let kbps = show.averageBitrateKbps { parts.append(String(format: "%.1f Mbps average", kbps / 1000)) }
        if show.totalFrames > 0 { parts.append(String(format: "%.1f%% dropped", show.droppedPercent)) }
        if show.silentSeconds >= 10 { parts.append("\(show.silentSeconds) s silent") }
        if show.recording != nil { parts.append("recorded") }
        if show.endedUnexpectedly { parts.append("ended unexpectedly") }
        return parts.joined(separator: " · ")
    }

    private var footer: String {
        if ended { return "The stream isn't running. Check what happened before you go live again." }
        let ready = items.filter(\.blocking).allSatisfy(\.ok) ? (rehearsal ? "Ready to rehearse." : "Ready to go live.") : "Not ready yet."
        guard let fps else { return ready }
        return "\(ready) OBS is running at \(String(format: "%.2f", fps)) fps."
    }
}

struct PrimaryAction: View {
    @ObservedObject var model: AppModel

    /// Which button and which lines are showing, not their wording.
    private var layout: [Bool] {
        [model.state.isOnAir, model.mayBeLive, model.serviceReachable, model.snapshot?.obsConnected == true, model.leftoverRecording,
         model.actionError != nil, model.streamError != nil, model.goLiveBlocker != nil]
    }

    private var goLiveLabel: String {
        switch model.progress {
        case .starting: return "Starting…"
        case .switching: return "Loading client…"
        default: return model.isRehearsal ? "Start Rehearsal" : "Go Live"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let err = model.actionError {
                Text(err).font(.ui(.caption)).foregroundStyle(Theme.warning).lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch model.state {
            case .live, .connecting, .stopping:
                Button { model.requestStop() } label: {
                    Text(model.state == .stopping || model.progress == .ending ? "Ending…" : model.isRehearsal ? "End Rehearsal" : "End Stream").frame(maxWidth: .infinity)
                }
                .buttonStyle(model.isRehearsal ? StreamyButtonStyle(fill: Theme.textPrimary, text: Theme.canvas, height: 52, size: .heading)
                    : StreamyButtonStyle(fill: Theme.onAirFill, text: .white, height: 52, size: .heading))
                .disabled(model.state == .stopping || model.busy)
            default:
                let blocker = model.goLiveBlocker
                if let e = model.streamError {
                    HStack(alignment: .top, spacing: 8) {
                        StatusDot(style: .warning).padding(.top, 4)
                        Text(e).font(.ui(.caption)).foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if model.leftoverRecording {
                    HStack(spacing: 8) {
                        Text("Still recording in OBS.").font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Stop Recording") { model.stopLeftoverRecording() }
                            .buttonStyle(StreamyButtonStyle()).disabled(model.busy)
                    }
                }
                if !model.serviceReachable && model.mock == nil {
                    Button(model.restartingService ? "Restarting…" : "Restart Streamy's Service") { model.restartService() }
                        .buttonStyle(StreamyButtonStyle(height: 32))
                        .disabled(model.restartingService)
                        .help("Streamy's background service talks to OBS. Restarting it never stops a stream.")
                }
                if let s = model.snapshot, !s.obsConnected, model.serviceReachable, !model.mayBeLive {
                    Button("Open OBS") { openOBS() }.buttonStyle(StreamyButtonStyle(height: 32))
                }
                // Above the button, so the button itself never moves.
                if let blocker {
                    let urgent = model.mayBeLive || (!model.serviceReachable && model.snapshot != nil)
                    HStack(alignment: .top, spacing: 8) {
                        if urgent { StatusDot(style: .warning).padding(.top, 4) }
                        Text(blocker).font(.ui(.caption)).foregroundStyle(urgent ? Theme.warning : Theme.textSecondary).lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // With a show perhaps still running, the next step is OBS, not another Go Live.
                Button { model.mayBeLive ? openOBS() : model.requestGoLive() } label: {
                    Text(model.mayBeLive ? "Open OBS" : goLiveLabel).frame(maxWidth: .infinity)
                        .contentTransition(.opacity).animation(Theme.easeOut(0.2), value: goLiveLabel)
                }
                .buttonStyle(StreamyButtonStyle(fill: Theme.textPrimary, text: Theme.canvas, height: 52, size: .heading))
                .disabled(!model.mayBeLive && (blocker != nil || model.busy))
            }
        }
        // Go Live fades into End Stream in place, and a new line pushes up without a jump.
        .motion(Theme.easeOut(0.2), value: layout)
    }
}

// MARK: - Confirmation sheets

struct GoLiveSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let name = model.goLiveClient?.name ?? "client"
        let rehearsal = model.goLiveClient?.rehearsal == true
        let dests = model.snapshot?.destinations ?? []
        let pushing = dests.filter { $0.status == .ready }
        let skipped = dests.filter { $0.status != .ready }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                if let c = model.clients.first(where: { $0.id == model.goLiveClient?.id }) { ClientLogo(client: c, size: 56) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(rehearsal ? "Rehearse \(name)?" : "Go live for \(name)?").font(.ui(.title, .semibold)).tracking(-0.4)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(model.snapshot?.showTitle ?? "").font(.ui(.body)).foregroundStyle(Theme.textSecondary)
                }
            }
            // The last look: what viewers will see and hear. Never blocks, because only a person can judge it.
            VStack(alignment: .leading, spacing: 8) {
                ProgramPicture(feed: model.feed, message: "No picture from OBS")
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                SoundLine(telemetry: model.snapshot?.telemetry ?? Telemetry())
            }
            if let notes = model.activeClient?.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                    Text(notes).font(.ui(.body)).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(notes)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(rehearsal ? "Streams to your rehearsal destination" : "Streams to").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                if pushing.isEmpty { Text("No destination is ready").font(.ui(.body)).foregroundStyle(Theme.warning) }
                ForEach(pushing) { d in
                    HStack(spacing: 10) {
                        StatusDot(style: .healthy)
                        Text(d.platform).font(.ui(.heading, .medium))
                        Text(d.aspect.rawValue).font(.ui(.caption).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
                    .frame(height: 24).accessibilityElement(children: .combine)
                }
                if !skipped.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        StatusDot(style: .warning)
                        Text("Not streaming to " + skipped.map { "\($0.platform) \($0.aspect.rawValue)" }.formatted(.list(type: .or)))
                            .font(.ui(.body)).foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { model.showGoLive = false }
                    .buttonStyle(StreamyButtonStyle(height: 32))
                    .keyboardShortcut(.cancelAction)
                Button(rehearsal ? "Start Rehearsal" : "Start \(name) Stream") { model.confirmGoLive() }
                    .buttonStyle(StreamyButtonStyle(fill: Theme.textPrimary, text: Theme.canvas, height: 32))
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(Theme.card)
        .foregroundStyle(Theme.textPrimary)
    }
}

struct SoundLine: View {
    var telemetry: Telemetry

    var body: some View {
        let silent = telemetry.audioSilentSeconds
        let arriving = telemetry.audioPeakDb != nil && silent == nil
        HStack(spacing: 8) {
            StatusDot(style: arriving ? .healthy : .warning)
            Text(arriving ? "Sound is arriving" : silent.map { "No sound for \(Int($0)) s" } ?? "OBS isn't reporting sound")
                .font(.ui(.body, .medium)).foregroundStyle(arriving ? Theme.textPrimary : Theme.warning)
            Spacer()
            if arriving, let db = telemetry.audioPeakDb {
                Text("\(Int(db)) dB").font(.ui(.caption).monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct StopSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let name = model.snapshot?.activeClientName ?? "this client"
        let live = (model.snapshot?.destinations ?? []).filter { [.live, .connecting, .reconnecting].contains($0.status) }
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                if let c = model.activeClient { ClientLogo(client: c, size: 56) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.isRehearsal ? "End the \(name) rehearsal?" : "End stream for \(name)?").font(.ui(.title, .semibold)).tracking(-0.4)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(model.isRehearsal ? "Nothing goes live. Streamy switches back to the real show, ready for its own Go Live." : live.isEmpty ? "The broadcast will end." : "Viewers on \(live.map(\.platform).formatted(.list(type: .and))) will see the broadcast end.")
                        .font(.ui(.body)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(model.isRehearsal ? "Keep Going" : "Keep Streaming") { model.cancelStop() }
                    .buttonStyle(StreamyButtonStyle(height: 32))
                    .keyboardShortcut(.cancelAction)
                Button(model.isRehearsal ? "End Rehearsal" : "End \(name) Stream") { model.confirmStop() }
                    .buttonStyle(model.isRehearsal ? StreamyButtonStyle(fill: Theme.textPrimary, text: Theme.canvas, height: 32) : StreamyButtonStyle(fill: Theme.onAirFill, text: .white, height: 32))
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(Theme.card)
        .foregroundStyle(Theme.textPrimary)
    }
}
