import SwiftUI
import AppKit
import StreamyCore

/// The client's logo, or their initials until one is added.
struct ClientLogo: View {
    var name: String
    var path: String?
    /// A logo just chosen in Profiles and not saved yet.
    var unsaved: Data? = nil
    var size: CGFloat

    init(client: ClientProfile, size: CGFloat) {
        name = client.clientName; path = client.thumbnailPath; self.size = size
    }
    init(name: String, path: String?, unsaved: Data?, size: CGFloat) {
        self.name = name; self.path = path; self.unsaved = unsaved; self.size = size
    }

    var body: some View {
        Group {
            if let img = unsaved.flatMap(NSImage.init(data:)) ?? Self.image(path) {
                Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                // Initials until there's a logo; a picture mark until there's a name.
                Group {
                    if Self.initials(name).isEmpty {
                        Image(systemName: "photo").font(.system(size: size * 0.34)).foregroundStyle(Theme.textSecondary)
                    } else {
                        Text(Self.initials(name)).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    }
                }
                .frame(width: size, height: size)
                .background(Theme.controlHover)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .accessibilityHidden(true) // The name is always beside it.
    }

    static func initials(_ name: String) -> String {
        name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    /// Misses are cached too, so a bad path isn't looked up on every redraw. Saved logos get a new file name each time.
    @MainActor private static var cache: [String: NSImage?] = [:]
    @MainActor private static func image(_ path: String?) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        if let hit = cache[path] { return hit }
        let img = LogoStore.url(for: path).flatMap { NSImage(contentsOf: $0) }
        cache[path] = .some(img)
        return img
    }
}

/// Turns whatever artwork someone has into a square tile that reads at 36 points.
enum LogoMaker {
    static func square(from url: URL) -> Data? {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return nil }
        let ratio = image.size.width / image.size.height
        let sample = 64
        guard let probe = bitmap(sample) else { return nil }
        draw(image, in: fit(ratio, side: CGFloat(sample), scale: 1), on: probe, background: nil)

        var alpha = 0.0, light = 0.0, count = 0.0
        let area = fit(ratio, side: CGFloat(sample), scale: 1).insetBy(dx: 1, dy: 1)
        for y in 0..<sample { for x in 0..<sample where area.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
            guard let c = probe.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            count += 1; alpha += c.alphaComponent
            light += c.alphaComponent * (0.21 * c.redComponent + 0.72 * c.greenComponent + 0.07 * c.blueComponent)
        } }
        guard count > 0, alpha > 0 else { return nil }

        let side = 512
        guard let out = bitmap(side) else { return nil }
        if alpha / count > 0.99 {
            if (0.8...1.25).contains(ratio) { // Cover art: fill the tile.
                let w = ratio >= 1 ? CGFloat(side) * ratio : CGFloat(side), h = ratio >= 1 ? CGFloat(side) : CGFloat(side) / ratio
                draw(image, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h), on: out, background: nil)
            } else { // A banner: show all of it on its own background color.
                let corner = probe.colorAt(x: Int(area.minX) + 1, y: Int(area.minY) + 1)
                draw(image, in: fit(ratio, side: CGFloat(side), scale: 1), on: out, background: corner)
            }
        } else { // Transparent: a dark logo needs a light tile, and the reverse.
            let background = light / alpha < 0.5 ? NSColor.white : NSColor(srgbRed: 0.13, green: 0.13, blue: 0.13, alpha: 1)
            draw(image, in: fit(ratio, side: CGFloat(side), scale: 0.8), on: out, background: background)
        }
        return out.representation(using: .png, properties: [:])
    }

    private static func bitmap(_ side: Int) -> NSBitmapImageRep? {
        NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    }

    private static func fit(_ ratio: CGFloat, side: CGFloat, scale: CGFloat) -> CGRect {
        let w = (ratio >= 1 ? side : side * ratio) * scale, h = (ratio >= 1 ? side / ratio : side) * scale
        return CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h)
    }

    private static func draw(_ image: NSImage, in rect: CGRect, on rep: NSBitmapImageRep, background: NSColor?) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        if let background { background.setFill(); NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill() }
        image.draw(in: rect)
    }
}

/// The logo control at the top of a client's profile: click to choose, or drop an image on it.
struct LogoEditor: View {
    @Binding var draft: ClientDraft
    @StateObject private var ui = LogoUI()

    private var hasLogo: Bool { draft.newLogo != nil || !draft.thumbnailPath.isEmpty }

    var body: some View {
        HStack(spacing: 16) {
            Button { ui.choosing = true } label: {
                ClientLogo(name: draft.clientName, path: draft.thumbnailPath, unsaved: draft.newLogo, size: 72)
                    .opacity(ui.targeted ? 0.5 : 1)
                    .animation(Theme.tint, value: ui.targeted)
                    .animation(Theme.easeOut(0.2), value: hasLogo)
            }
            .buttonStyle(LogoPressStyle()).accessibilityLabel(hasLogo ? "Change logo" : "Choose logo")
            VStack(alignment: .leading, spacing: 8) {
                Text("Logo").font(.ui(.caption, .medium)).foregroundStyle(Theme.textSecondary)
                HStack(spacing: 8) {
                    Button(hasLogo ? "Change…" : "Choose…") { ui.choosing = true }.buttonStyle(StreamyButtonStyle())
                    if hasLogo {
                        Button("Remove") { draft.newLogo = nil; draft.thumbnailPath = ""; ui.failed = false }.buttonStyle(StreamyButtonStyle())
                    }
                }
                Text(ui.failed ? "That file isn't an image this Mac can open." : "Or drop an image here. Podcast cover art works well.")
                    .font(.ui(.caption)).foregroundStyle(ui.failed ? Theme.warning : Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in urls.first.map(use) != nil } isTargeted: { ui.targeted = $0 }
        .fileImporter(isPresented: $ui.choosing, allowedContentTypes: [.image, .pdf]) { result in
            if case .success(let url) = result { use(url) }
        }
    }

    private func use(_ url: URL) {
        let data = url.isFileURL ? LogoMaker.square(from: url) : nil
        ui.failed = data == nil
        if let data { draft.newLogo = data }
    }
}

private struct LogoPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1).modifier(PressScale(pressed: configuration.isPressed))
    }
}

final class LogoUI: ObservableObject {
    @Published var choosing = false
    @Published var targeted = false
    @Published var failed = false
}
