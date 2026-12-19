// flatten-png.swift — rewrite PNGs in place as opaque RGB (no alpha channel).
//
// App Store Connect rejects screenshots that contain an alpha channel, and
// `simctl io screenshot` writes RGBA PNGs. Usage: swift scripts/flatten-png.swift <png>...

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

var failed = false
for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let source = CGImageSourceCreateWithURL(url, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        FileHandle.standardError.write("✗ can't read \(path)\n".data(using: .utf8)!)
        failed = true
        continue
    }
    // Composite onto opaque black (the app is shot in dark appearance; screenshots are opaque anyway).
    let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(rect)
    context.draw(image, in: rect)
    guard let flat = context.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else {
        failed = true
        continue
    }
    CGImageDestinationAddImage(dest, flat, nil)
    if !CGImageDestinationFinalize(dest) { failed = true }
}
exit(failed ? 1 : 0)
