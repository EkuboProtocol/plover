import SwiftUI
import AppKit

@main struct IconMaker {
    @MainActor static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        for side in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let artwork = Shore(icon: true).frame(width: 846, height: 846)
                    .clipShape(RoundedRectangle(cornerRadius: 187, style: .continuous))
                    .shadow(color: .black.opacity(0.22), radius: 14, y: 13)
                    .frame(width: 1024, height: 1024)
                let image = ImageRenderer(content: artwork)
                image.scale = CGFloat(side * scale) / 1024
                guard let cg = image.cgImage else { throw CocoaError(.fileWriteUnknown) }
                let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
                let file = "icon_\(side)x\(side)" + (scale == 2 ? "@2x" : "") + ".png"
                try data.write(to: directory.appendingPathComponent(file))
            }
        }
    }
}
