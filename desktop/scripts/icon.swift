import AppKit
import CoreGraphics
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let space = CGColorSpaceCreateDeviceRGB()
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let pixels = size * scale
        guard
            let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { exit(1) }
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let shape = CGPath(
            roundedRect: CGRect(x: 98, y: 98, width: 828, height: 828),
            cornerWidth: 186, cornerHeight: 186, transform: nil)
        context.setFillColor(CGColor(red: 0.025, green: 0.203, blue: 0.235, alpha: 1))
        context.addPath(shape)
        context.fillPath()
        context.translateBy(x: 512, y: 512)
        context.rotate(by: 0.66)
        context.setStrokeColor(CGColor(red: 0.34, green: 0.77, blue: 0.74, alpha: 0.65))
        context.setLineWidth(34)
        context.strokeEllipse(in: CGRect(x: -245, y: -245, width: 490, height: 490))
        context.setStrokeColor(CGColor(red: 0.84, green: 1, blue: 0.96, alpha: 1))
        context.setLineWidth(44)
        context.strokeEllipse(in: CGRect(x: -354, y: -152, width: 708, height: 304))
        context.setFillColor(CGColor(red: 0.51, green: 0.98, blue: 0.87, alpha: 1))
        context.fillEllipse(in: CGRect(x: -76, y: -76, width: 152, height: 152))
        context.fillEllipse(in: CGRect(x: 296, y: -58, width: 116, height: 116))
        guard let image = context.makeImage(),
            let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { exit(1) }
        let name = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
        try data.write(to: folder.appendingPathComponent(name))
    }
}
