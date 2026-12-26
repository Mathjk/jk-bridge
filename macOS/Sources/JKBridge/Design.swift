import SwiftUI
import BridgeKit

extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255, opacity: 1)
    }
    static let brand = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.61, green: 0.65, blue: 1, alpha: 1)
        : NSColor(srgbRed: 0.30, green: 0.34, blue: 0.83, alpha: 1)
    })
    static let emerald = Color(rgb: 0x19b087)
}

struct Card<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(scheme == .dark ? Color.white.opacity(0.045) : .white)
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color.secondary.opacity(0.19), lineWidth: 1))
            .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.025), radius: 4, y: 2)
    }
}

struct ActionStyle: ButtonStyle {
    var primary = true
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).lineLimit(1)
            .foregroundStyle(primary ? .white : Color.brand)
            .padding(.horizontal, 15).frame(height: 34)
            .background(primary ? Color(rgb: 0x515add) : Color.brand.opacity(0.095), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle()).opacity(!enabled ? 0.42 : configuration.isPressed ? 0.68 : 1)
    }
}

struct HoverStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label.background(.primary.opacity(configuration.isPressed ? 0.11 : hovered ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 9))
            .onHover { hovered = $0 }
    }
}

struct StatusDot: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .background(Circle().fill(color.opacity(0.13)).frame(width: 13, height: 13))
    }
}

extension Service {
    var symbol: String {
        if name.localizedCaseInsensitiveContains("overleaf") { return "leaf.fill" }
        switch icon {
        case "Document": return "doc.text.fill"
        case "Gauge": return "cpu"
        case "Newspaper": return "newspaper.fill"
        case "Terminal": return "terminal.fill"
        case "Chart": return "chart.bar.fill"
        case "Code": return "chevron.left.forwardslash.chevron.right"
        case "Database": return "externaldrive.fill"
        default: return "globe"
        }
    }
    var tint: Color {
        switch icon {
        case "Document": return .init(rgb: 0x269668)
        case "Gauge": return .init(rgb: 0x8858df)
        case "Newspaper": return .init(rgb: 0xd97b27)
        case "Terminal": return .secondary
        case "Code": return .teal
        case "Chart": return .pink
        default: return .blue
        }
    }
}

struct ServiceIcon: View {
    let service: Service
    var body: some View {
        Image(systemName: service.symbol).font(.system(size: 20, weight: .medium))
            .foregroundStyle(service.tint).frame(width: 42, height: 42)
            .background(service.tint.opacity(0.115), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A vector illustration of the loopback route. Coordinates use a 300 x 144 artboard.
struct BridgeDrawing: View {
    let active: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 300, y: size.height / 144)
            func line(_ points: [CGPoint], _ tone: Color, _ width: CGFloat) {
                var path = Path()
                path.addLines(points)
                context.stroke(path, with: .color(tone), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            func poly(_ points: [CGPoint], _ c1: UInt32, _ c2: UInt32) {
                var path = Path()
                path.addLines(points)
                path.closeSubpath()
                let b = path.boundingRect
                context.fill(path, with: .linearGradient(Gradient(colors: [Color(rgb: c1), Color(rgb: c2)]),
                                                         startPoint: .init(x: b.minX, y: b.minY), endPoint: .init(x: b.maxX, y: b.maxY)))
            }
            func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ tone: Color) {
                context.fill(Path(ellipseIn: CGRect(x: x-r, y: y-r, width: r*2, height: r*2)), with: .color(tone))
            }
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            for col in 0...22 {
                for row in 0...10 {
                    let x = CGFloat(col * 13 + 7), y = CGFloat(row * 13 + 7)
                    dot(x, y, 0.88, .brand.opacity(0.13 * min(1, CGFloat(col)/6)))
                }
            }
            for (x,y) in [(36,34),(132,99),(263,24),(281,79),(162,124)] {
                let a = CGFloat(x), b = CGFloat(y)
                line([p(a-2.6,b),p(a+2.6,b)], .brand.opacity(0.45), 1.3)
                line([p(a,b-2.6),p(a,b+2.6)], .brand.opacity(0.45), 1.3)
            }
            for x in [76,227] {
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: 8))
                    layer.fill(Path(ellipseIn: CGRect(x: x-39, y: 104, width: 82, height: 15)), with: .color(Color(rgb: 0x4251cb).opacity(0.3)))
                }
            }
            var link = Path()
            link.move(to: p(85,66))
            link.addCurve(to: p(224,66), control1: p(121,5), control2: p(179,5))
            context.stroke(link, with: .linearGradient(Gradient(colors: [.brand, .emerald]), startPoint: p(85,66), endPoint: p(224,66)),
                           style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: active ? [] : [3,5]))
            dot(151,21,15, .white.opacity(0.85))
            dot(151,21,12, active ? .emerald : Color(rgb: 0x6268e9))
            context.draw(Text(Image(systemName: active ? "checkmark" : "lock.fill"))
                .font(.system(size: 11, weight: .semibold)).foregroundColor(.white), at: p(151,21))

            // Three server blades. Narrow highlights separate the metal faces.
            for index in (0...2).reversed() {
                let y = CGFloat(27 + index*21)
                poly([p(188,y+18),p(230,y),p(268,y+15),p(225,y+34)],0xf5f7ff,0xa9b9ff)
                poly([p(188,y+18),p(225,y+34),p(225,y+53),p(188,y+37)],0x958cff,0x6364db)
                poly([p(225,y+34),p(268,y+15),p(268,y+34),p(225,y+53)],0x5959cd,0x333781)
                line([p(188,y+18),p(225,y+34),p(268,y+15)], .white.opacity(0.55), 1.1)
                line([p(195,y+30),p(207,y+35)], Color(rgb: 0x424aab), 2.7)
                dot(217,y+40,2.1,Color(rgb: 0x74ffe4))
                for i in 0...4 {
                    let a = CGFloat(i * 4)
                    line([p(239+a,y+34-a*0.44), p(239+a,y+40-a*0.44)],.white.opacity(0.32),1.3)
                }
            }
            // MacBook with a raised screen and a recessed keyboard.
            poly([p(21,95),p(69,75),p(132,95),p(132,99),p(83,123),p(21,100)],0xacedf3,0x626cbe)
            poly([p(21,95),p(70,71),p(132,95),p(83,119)],0xffffff,0xb6c9ff)
            poly([p(47,87),p(71,76),p(122,95),p(99,106)],0x8c9fde,0x6577be)
            for i in 0...2 {
                let a = CGFloat(i * 5)
                line([p(56+a,87-a*0.45),p(98+a,103-a*0.45)], .white.opacity(0.6),1.3)
            }
            poly([p(48,102),p(61,96),p(78,103),p(66,109)],0x9cafe6,0xe6edff)
            poly([p(70,76),p(61,21),p(65,19),p(125,41),p(132,95),p(129,96)],0x99a5f3,0x39479c)
            poly([p(70,76),p(61,21),p(121,43),p(129,96)],0x293372,0x181e54)
            poly([p(73,72),p(66,28),p(117,47),p(124,89)],0x6477fb,0x8686f6)
            line([p(75,42),p(93,49)],.white.opacity(0.90),2.8)
            line([p(76,50),p(107,61)],.white.opacity(0.46),2.8)
            line([p(77,58),p(87,62)],Color(rgb: 0x83ffde),2.8)
            dot(118,80,12,.white)
            dot(118,80,10,Color(rgb: 0x22b99e))
            line([p(114,80),p(117,83),p(122,77)],.white,2)
        }
        .aspectRatio(300.0/144, contentMode: .fit)
        .accessibilityHidden(true)
    }
}
