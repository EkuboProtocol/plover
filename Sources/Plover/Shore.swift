import SwiftUI

extension Color {
    static let ink = Color(red: 0.052, green: 0.154, blue: 0.17)
    static let ember = Color(red: 0.91, green: 0.31, blue: 0.15)
    static let coral = Color(red: 1, green: 0.45, blue: 0.26)
    static let paper = Color(nsColor: .textBackgroundColor)
    static let mist = Color.primary.opacity(0.045)
}

/// All artwork is drawn locally. Coordinates in a 400x640 coastal print.
struct Shore: View {
    var compact = false
    var icon = false
    var body: some View {
        Canvas { c, size in
            let scale = max(size.width / 400, size.height / 640)
            c.translateBy(x: (size.width - 400 * scale) / 2, y: size.height * (compact ? 0.49 : 0.50) - scale * 320)
            c.scaleBy(x: scale, y: scale)
            func fill(_ rect: CGRect, _ color: Color) { c.fill(Path(rect), with: .color(color)) }
            let sky = Gradient(colors: [Color(red: 0.96, green: 0.92, blue: 0.82),
                                        Color(red: 0.99, green: 0.84, blue: 0.7),
                                        Color(red: 0.98, green: 0.68, blue: 0.48)])
            c.fill(Path(CGRect(x: 0, y: 0, width: 400, height: 640)),
                   with: .linearGradient(sky, startPoint: .zero, endPoint: CGPoint(x: 60, y: 450)))
            let sun = icon ? CGRect(x: 55, y: 165, width: 290, height: 290)
                           : CGRect(x: 93, y: 196, width: 220, height: 220)
            c.fill(Path(ellipseIn: sun), with: .linearGradient(Gradient(colors: [.coral, .ember]),
                   startPoint: CGPoint(x: 130, y: 185), endPoint: CGPoint(x: 200, y: 390)))
            func ridge(_ base: CGFloat, _ amplitude: CGFloat, _ offset: Double, _ color: Color) {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: 650))
                for x in 0...400 {
                    let t = Double(x) * 0.012 + offset
                    let y = base + amplitude * (sin(t) + 0.21 * sin(4*t) + 0.07 * sin(9*t) + 0.023 * cos(24*t))
                    path.addLine(to: CGPoint(x: CGFloat(x), y: y))
                }
                path.addLine(to: CGPoint(x: 400, y: 650))
                c.fill(path, with: .color(color))
            }
            ridge(359, 31, -0.8, Color(red: 0.72, green: 0.48, blue: 0.38))
            ridge(383, 40, -2.15, Color(red: 0.51, green: 0.45, blue: 0.39))
            ridge(398, 32, -0.25, Color(red: 0.23, green: 0.35, blue: 0.35))
            let water = Gradient(colors: [Color(red: 0.87, green: 0.72, blue: 0.55),
                                          Color(red: 0.37, green: 0.51, blue: 0.49), .ink])
            c.fill(Path(CGRect(x: 0, y: 406, width: 400, height: 250)), with: .linearGradient(water,
                        startPoint: CGPoint(x: 0, y: 406), endPoint: CGPoint(x: 0, y: 640)))
            for i in 0..<210 {
                let t = Double(i)
                let y = 407 + t * 0.68
                let x = 196 + 194 * sin(t * 5.7) * cos(3 * t)
                let highlight = abs(x - 186) < 33
                let len = (highlight ? 24.0 : 12.0) + 11.0 * cos(t)
                fill(CGRect(x: x, y: y, width: len, height: 1 + cos(1.7*t)*0.55),
                     highlight ? Color(red: 1, green: 0.82, blue: 0.61).opacity(0.77) : .ink.opacity(0.21))
            }
            ridge(505, 55, -1.3, Color(red: 0.11, green: 0.26, blue: 0.28))
            ridge(556, 66, 0.2, .ink)
            func bird(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat, _ rotation: Double) {
                var ctx = c
                ctx.translateBy(x: x, y: y)
                ctx.rotate(by: .degrees(rotation))
                ctx.scaleBy(x: s, y: s)
                var wing = Path()
                wing.move(to: CGPoint(x: -97, y: 20))
                wing.addQuadCurve(to: CGPoint(x: -30, y: -4), control: CGPoint(x: -61, y: 15))
                wing.addQuadCurve(to: CGPoint(x: -88, y: -72), control: CGPoint(x: -39, y: -34))
                wing.addCurve(to: CGPoint(x: 10, y: -16), control1: CGPoint(x: -25, y: -60), control2: CGPoint(x: -19, y: -32))
                wing.addQuadCurve(to: CGPoint(x: 89, y: -51), control: CGPoint(x: 38, y: -48))
                wing.addQuadCurve(to: CGPoint(x: 34, y: -11), control: CGPoint(x: 51, y: -35))
                wing.addLine(to: CGPoint(x: 50, y: -14))
                wing.addQuadCurve(to: CGPoint(x: 75, y: -10), control: CGPoint(x: 67, y: -24))
                wing.addLine(to: CGPoint(x: 98, y: -6))
                wing.addLine(to: CGPoint(x: 74, y: -4))
                wing.addCurve(to: CGPoint(x: -45, y: 14), control1: CGPoint(x: 44, y: 21), control2: CGPoint(x: 3, y: 19))
                wing.closeSubpath()
                ctx.fill(wing, with: .color(.ink))
                if s > 0.6 {
                    var belly = Path()
                    belly.move(to: CGPoint(x: -36, y: 10))
                    belly.addQuadCurve(to: CGPoint(x: 69, y: -3), control: CGPoint(x: 21, y: 11))
                    belly.addQuadCurve(to: CGPoint(x: -36, y: 10), control: CGPoint(x: 24, y: 31))
                    ctx.fill(belly, with: .color(Color(red: 1, green: 0.93, blue: 0.81)))
                    ctx.fill(Path(ellipseIn: CGRect(x: 62, y: -12, width: 3, height: 3)), with: .color(.white))
                }
            }
            bird(199, icon ? 319 : 297, icon ? 1.67 : 1.15, -9)
            if !icon && !compact {
                bird(65, 220, 0.19, -4)
                bird(109, 195, 0.115, -14)
                bird(298, 145, 0.13, -8)
            }
        }
        .accessibilityHidden(true)
    }
}
