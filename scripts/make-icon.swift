// 生成 macOS app 图标（.icns）。
// 用法: swift make-icon.swift <SF符号名> <起始色HEX> <结束色HEX> <输出.icns路径> [符号缩放0-1]
//
// 视觉规格按 macOS Big Sur 之后的规范：画布 1024，图形本体约占 824（四周留白），
// 圆角约 22.4%，主体渐变 + 顶部高光 + 底部投影，符号纯白居中。
// 几个自制小工具共用这套语言，摆在一起像一家的。
import AppKit

func hex(_ s: String) -> NSColor {
    var v = UInt64(); Scanner(string: s.replacingOccurrences(of: "#", with: "")).scanHexInt64(&v)
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255,
                   green: CGFloat((v >> 8) & 0xff) / 255,
                   blue: CGFloat(v & 0xff) / 255, alpha: 1)
}

let args = CommandLine.arguments
guard args.count >= 5 else {
    print("用法: make-icon.swift <symbol> <hex1> <hex2> <out.icns> [scale]"); exit(1)
}
let symbolName = args[1], out = args[4]
let c1 = hex(args[2]), c2 = hex(args[3])
let glyphScale = CGFloat(Double(args.count > 5 ? args[5] : "0.52") ?? 0.52)

func render(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else { image.unlockFocus(); return image }
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let inset = size * 0.098                       // 四周留白
    let rect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = rect.width * 0.224                // Big Sur 的圆角比例
    let body = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    // 投影
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.012),
                  blur: size * 0.035, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    c1.setFill(); body.fill()
    ctx.restoreGState()

    // 主体渐变
    ctx.saveGState()
    body.addClip()
    NSGradient(colors: [c1, c2])?.draw(in: rect, angle: -90)
    // 顶部高光，让它有体积感而不是一块平色
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])?
        .draw(in: CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2), angle: -90)
    ctx.restoreGState()

    // 边缘细描边，深色背景上不至于糊成一团
    ctx.saveGState()
    NSColor.white.withAlphaComponent(0.18).setStroke()
    body.lineWidth = max(1, size * 0.004)
    body.stroke()
    ctx.restoreGState()

    // 符号：必须先画进一张【透明的独立图】里染色再合成。
    // 直接在已画渐变的画布上 sourceAtop 会把整个包围盒涂白（踩过）。
    let config = NSImage.SymbolConfiguration(pointSize: size * glyphScale, weight: .semibold)
    if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let glyphSize = symbol.size
        let white = NSImage(size: glyphSize)
        white.lockFocus()
        symbol.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
        NSColor.white.set()
        CGRect(origin: .zero, size: glyphSize).fill(using: .sourceAtop)
        white.unlockFocus()

        let box = CGRect(x: (size - glyphSize.width) / 2,
                         y: (size - glyphSize.height) / 2,
                         width: glyphSize.width, height: glyphSize.height)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.008),
                      blur: size * 0.022, color: NSColor.black.withAlphaComponent(0.32).cgColor)
        white.draw(in: box)
        ctx.restoreGState()
    } else {
        FileHandle.standardError.write("⚠️ 找不到符号 \(symbolName)\n".data(using: .utf8)!)
    }

    image.unlockFocus()
    return image
}

let tmp = NSTemporaryDirectory() + "padpilot-icon-\(getpid()).iconset"
try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
for (px, name) in [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"),
                   (128, "128x128"), (256, "128x128@2x"), (256, "256x256"),
                   (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")] {
    let img = render(size: CGFloat(px))
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { continue }
    try? png.write(to: URL(fileURLWithPath: "\(tmp)/icon_\(name).png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", tmp, "-o", out]
try? p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(atPath: tmp)
print(p.terminationStatus == 0 ? "✓ 生成 \(out)" : "✗ iconutil 失败")
