import CoreImage
import SwiftUI

enum Palette {
    static let ink = Color(red: 0.016, green: 0.027, blue: 0.059)
    static let navy = Color(red: 0.094, green: 0.161, blue: 0.271)
    static let mint = Color(red: 0.33, green: 0.97, blue: 0.80)
    static let teal = Color(red: 0.08, green: 0.74, blue: 0.72)
    static let sky = Color(red: 0.22, green: 0.67, blue: 1.0)
    static let blue = Color(red: 0.16, green: 0.38, blue: 0.94)
}

// The icon's D with its pointer, on the same 1024-point grid as make-icon.py.
struct MarkShape: Shape {
    var extra: CGFloat = 0
    var animatableData: CGFloat { get { extra } set { extra = newValue } }
    func path(in rect: CGRect) -> Path {
        let l: CGFloat = 228, t: CGFloat = 252, b: CGFloat = 772, r: CGFloat = 260, k: CGFloat = 72
        let bowl = l + 136 + extra
        var p = Path()
        p.move(to: CGPoint(x: l + k, y: t))
        p.addLine(to: CGPoint(x: bowl, y: t))
        p.addArc(center: CGPoint(x: bowl, y: 512), radius: r, startAngle: .degrees(-90),
                 endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: l + k, y: b))
        p.addArc(center: CGPoint(x: l + k, y: b - k), radius: k, startAngle: .degrees(90),
                 endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: l, y: t + k))
        p.addArc(center: CGPoint(x: l + k, y: t + k), radius: k, startAngle: .degrees(180),
                 endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        p.addLines([(0, 0), (0, 258), (59, 203), (98, 292), (145, 271), (106, 184), (187, 184)]
            .map { CGPoint(x: 336 + $0.0, y: 372 + $0.1) })
        p.closeSubpath()
        // Fit the mark's own 572-point width, not the icon's margins.
        let s = min(rect.width, rect.height) / 572
        return p.applying(CGAffineTransform(translationX: -512, y: -512)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: rect.midX, y: rect.midY)))
    }
}

struct Mark: View {
    var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func layers(_ near: CGFloat, _ far: CGFloat) -> some View {
        ZStack {
            MarkShape(extra: far).fill(LinearGradient(colors: [Palette.sky, Palette.blue],
                startPoint: .top, endPoint: .bottom), style: FillStyle(eoFill: true))
            MarkShape(extra: near).fill(LinearGradient(colors: [Palette.mint, Palette.teal],
                startPoint: .top, endPoint: .bottom), style: FillStyle(eoFill: true))
            MarkShape().fill(.white, style: FillStyle(eoFill: true))
        }
    }
    var body: some View {
        if pulsing && !reduceMotion {
            layers(0, 0).hidden().overlay {
                PhaseAnimator([0, 1, 2]) { phase in
                    layers(phase > 0 ? 86 : 0, phase > 0 ? (phase > 1 ? 172 : 86) : 0)
                } animation: { $0 == 0 ? .easeInOut(duration: 0.55) : .spring(duration: 0.5, bounce: 0.25) }
            }
        } else { layers(86, 172) }
    }
}

// The white capsule is the one main action on a screen; everything else is glass.
struct PillStyle: ButtonStyle {
    var prominent = false
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        let big = size == .large || size == .extraLarge
        configuration.label
            .font(.system(size: big ? 14 : 12, weight: .semibold))
            .foregroundStyle(prominent ? Palette.ink : .white)
            .frame(minHeight: big ? 18 : 15)
            .padding(.horizontal, big ? 24 : 13).padding(.vertical, big ? 10 : 6)
            .background(.white.opacity(prominent ? (hovering ? 1 : 0.93) : (hovering ? 0.22 : 0.12)), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(prominent ? 0 : 0.14)) }
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(enabled ? 1 : 0.5)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.15), value: hovering)
            .onHover { hovering = $0 }
    }
}

struct RoundStyle: ButtonStyle {
    var diameter: CGFloat = 30
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: diameter * 0.43, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .frame(width: diameter, height: diameter)
            .background(.white.opacity(hovering || configuration.isPressed ? 0.22 : 0.12), in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(0.14)) }
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.15), value: hovering)
            .onHover { hovering = $0 }
    }
}

// The last thing seen on a machine. The sharp picture stays in memory. Only a
// 48-pixel blur, too small to read anything from, is kept on disk so the
// machine still has its own colors the next time the app opens.
struct Glimpse {
    var picture: CGImage?
    var glow: CGImage

    init?(_ picture: CGImage) {
        let input = CIImage(cgImage: picture), width = 48.0
        let scale = width / input.extent.width
        let small = input.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale])
        let extent = CGRect(x: 0, y: 0, width: width, height: (input.extent.height * scale).rounded(.down))
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: 7)
        guard let glow = CIContext().createCGImage(soft, from: extent) else { return nil }
        self.picture = picture
        self.glow = glow
    }
    private static func file(_ id: UUID) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.dankrelay/glow-\(id.uuidString).png")
    }
    init?(saved id: UUID) {
        guard let source = CGImageSourceCreateWithURL(Self.file(id) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        glow = image
    }
    func save(_ id: UUID) {
        let file = Self.file(id)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? NSBitmapImageRep(cgImage: glow).representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
    }
    static func forget(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }
    var aspect: CGFloat { CGFloat(glow.width) / CGFloat(glow.height) }
}

// A room lit by the machine's own screen.
struct Backdrop: View {
    let glimpse: Glimpse?
    var body: some View {
        Palette.ink
            .overlay {
                if let glow = glimpse?.glow {
                    Image(decorative: glow, scale: 1).resizable().interpolation(.high)
                        .aspectRatio(contentMode: .fill).saturation(1.7).brightness(-0.06).opacity(0.6)
                } else {
                    ZStack {
                        LinearGradient(colors: [Color(red: 0.07, green: 0.12, blue: 0.23), Palette.ink],
                                       startPoint: .top, endPoint: .bottom)
                        RadialGradient(colors: [Palette.blue.opacity(0.34), .clear], center: .init(x: 0.5, y: 0.36),
                                       startRadius: 0, endRadius: 460)
                    }
                }
            }
            .overlay {
                LinearGradient(stops: [.init(color: Palette.ink.opacity(0.35), location: 0),
                                       .init(color: Palette.ink.opacity(0.30), location: 0.4),
                                       .init(color: Palette.ink.opacity(0.86), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .clipped()
    }
}

// A machine drawn as the display you are about to sit down at.
struct MiniDisplay: View {
    let glimpse: Glimpse?
    var lit = true
    var bezel: CGFloat = 6
    var body: some View {
        let outer = RoundedRectangle(cornerRadius: bezel * 2.4, style: .continuous)
        let inner = RoundedRectangle(cornerRadius: bezel * 1.5, style: .continuous)
        Color.black
            .overlay {
                if let picture = glimpse?.picture {
                    Image(decorative: picture, scale: 1).resizable().interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        if let glow = glimpse?.glow {
                            Image(decorative: glow, scale: 1).resizable().interpolation(.high)
                                .aspectRatio(contentMode: .fill)
                        } else {
                            LinearGradient(colors: [Palette.navy, Color(red: 0.05, green: 0.10, blue: 0.24), Palette.ink],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                            RadialGradient(colors: [Palette.sky.opacity(0.42), .clear], center: .init(x: 0.82, y: 0.1),
                                           startRadius: 0, endRadius: 420)
                            RadialGradient(colors: [Palette.teal.opacity(0.28), .clear], center: .init(x: 0.12, y: 1.05),
                                           startRadius: 0, endRadius: 340)
                        }
                        GeometryReader { g in
                            Mark().frame(width: g.size.height * 0.3, height: g.size.height * 0.3)
                                .position(x: g.size.width / 2, y: g.size.height / 2)
                                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                        }
                    }
                }
            }
            .saturation(lit ? 1 : 0.25).opacity(lit ? 1 : 0.5)
            .clipShape(inner)
            .overlay { inner.strokeBorder(.white.opacity(0.07)) }
            .padding(bezel)
            .background(Color(white: 0.025), in: outer)
            .overlay {
                outer.strokeBorder(LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0.10)],
                                                  startPoint: .top, endPoint: .bottom))
            }
    }
}
