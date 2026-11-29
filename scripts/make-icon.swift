// 绘制 Doorman 的 App 图标（1024×1024 PNG）：蓝紫渐变圆角方块 + 带门框的白色门板 + 向外扩散的信号弧。
// 用法：swift scripts/make-icon.swift <输出路径.png>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon-1024.png"

let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
else { fatalError("无法创建绘图上下文") }

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
}

// macOS 图标网格：1024 画布内 824×824 的主体，四周留出阴影空间
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x0B1050, 0.38))
ctx.addPath(bodyPath)
ctx.setFillColor(rgb(0x3550E8))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()

ctx.drawLinearGradient(
    gradient([rgb(0x5AA9FF), rgb(0x3D63F2), rgb(0x3A2CC4)], [0, 0.5, 1]),
    start: CGPoint(x: 220, y: 924), end: CGPoint(x: 804, y: 100), options: []
)
ctx.drawRadialGradient(
    gradient([rgb(0xFFFFFF, 0.30), rgb(0xFFFFFF, 0)], [0, 1]),
    startCenter: CGPoint(x: 300, y: 860), startRadius: 0,
    endCenter: CGPoint(x: 300, y: 860), endRadius: 620, options: []
)
ctx.drawRadialGradient(
    gradient([rgb(0x1A0F7A, 0.45), rgb(0x1A0F7A, 0)], [0, 1]),
    startCenter: CGPoint(x: 860, y: 120), startRadius: 0,
    endCenter: CGPoint(x: 860, y: 120), endRadius: 560, options: []
)

let door = CGRect(x: 262, y: 296, width: 232, height: 420)
let doorPath = CGPath(roundedRect: door, cornerWidth: 30, cornerHeight: 30, transform: nil)

// 半透明门框：让白色门板读得出是一扇门
let frame = door.insetBy(dx: -30, dy: -30)
ctx.addPath(CGPath(roundedRect: frame, cornerWidth: 56, cornerHeight: 56, transform: nil))
ctx.setFillColor(rgb(0xFFFFFF, 0.20))
ctx.fillPath()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -22), blur: 48, color: rgb(0x10136B, 0.45))
ctx.addPath(doorPath)
ctx.setFillColor(rgb(0xFFFFFF))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(doorPath)
ctx.clip()
ctx.drawLinearGradient(
    gradient([rgb(0xFFFFFF), rgb(0xDDE6FF)], [0, 1]),
    start: CGPoint(x: door.minX, y: door.maxY), end: CGPoint(x: door.maxX, y: door.minY), options: []
)
ctx.restoreGState()

ctx.addEllipse(in: CGRect(x: door.maxX - 62, y: door.midY - 19, width: 38, height: 38))
ctx.setFillColor(rgb(0x3D5BEE))
ctx.fillPath()

let origin = CGPoint(x: door.maxX + 34, y: door.midY)
let arcs: [(radius: CGFloat, alpha: CGFloat)] = [(92, 1.0), (166, 0.72), (240, 0.44)]
ctx.setLineCap(.round)
ctx.setLineWidth(38)
for arc in arcs {
    ctx.setStrokeColor(rgb(0xFFFFFF, arc.alpha))
    ctx.addArc(center: origin, radius: arc.radius, startAngle: -.pi / 4.4, endAngle: .pi / 4.4, clockwise: false)
    ctx.strokePath()
}
ctx.restoreGState()

// 顶部边缘的一道细高光，让轮廓在浅色背景上更清楚
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
ctx.setLineWidth(4)
ctx.replacePathWithStrokedPath()
ctx.clip()
ctx.drawLinearGradient(
    gradient([rgb(0xFFFFFF, 0.45), rgb(0xFFFFFF, 0)], [0, 1]),
    start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 560), options: []
)
ctx.restoreGState()

guard let image = ctx.makeImage(),
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: output) as CFURL, UTType.png.identifier as CFString, 1, nil)
else {
    fatalError("无法写出图片")
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("写出失败") }
print("已生成 \(output)")
