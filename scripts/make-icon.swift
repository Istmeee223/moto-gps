import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Headless-safe icon generation (no NSImage lockFocus / window server).
let size = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: size, height: size,
                          bitsPerComponent: 8, bytesPerRow: 0,
                          space: colorSpace,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fputs("icon: could not create context\n", stderr); exit(1)
}
// Black background
ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
// Orange twisty road: thick S-curve (CG origin is bottom-left, same as before)
ctx.setLineCap(.round)
ctx.setLineWidth(110)
ctx.setStrokeColor(CGColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 1))
ctx.move(to: CGPoint(x: 220, y: 120))
ctx.addCurve(to: CGPoint(x: 800, y: 420),
             control1: CGPoint(x: 820, y: 160),
             control2: CGPoint(x: 200, y: 380))
ctx.addCurve(to: CGPoint(x: 260, y: 900),
             control1: CGPoint(x: 820, y: 520),
             control2: CGPoint(x: 240, y: 640))
ctx.strokePath()
// White dashed centre line
ctx.setLineWidth(26)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
ctx.setLineDash(phase: 0, lengths: [46, 40])
ctx.move(to: CGPoint(x: 220, y: 120))
ctx.addCurve(to: CGPoint(x: 800, y: 420),
             control1: CGPoint(x: 820, y: 160),
             control2: CGPoint(x: 200, y: 380))
ctx.addCurve(to: CGPoint(x: 260, y: 900),
             control1: CGPoint(x: 820, y: 520),
             control2: CGPoint(x: 240, y: 640))
ctx.strokePath()

guard let image = ctx.makeImage() else {
    fputs("icon: could not make image\n", stderr); exit(1)
}
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon60x60@3x.png"
let url = URL(fileURLWithPath: out)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("icon: could not create destination\n", stderr); exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else {
    fputs("icon: could not write png\n", stderr); exit(1)
}
print("wrote \(out)")
