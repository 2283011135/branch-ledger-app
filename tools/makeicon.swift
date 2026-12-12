//  makeicon.swift —— 生成 App 图标源图（macOS 官方图标栅格）
//
//  用法（两种都行，不需要编译，也不需要第三方依赖）：
//      swift tools/makeicon.swift
//      ./build.sh                    # 3/6 步会先跑它，源图缺失或小于 1024 才生成
//
//  产出：
//      resources/logo.png   1024×1024 源图（build.sh 用它经 sips 缩到各档 + iconutil 打 icns）
//      resources/logo.svg   同一套参数的矢量源（给人看 / 给人改的，改完必须重新跑本脚本同步 png）
//
//  ★ 单一事实来源是下面这组常量。想改配色 / 尺寸 / 构图，只改这里，然后重跑本脚本 ——
//    千万不要手改 logo.png（CoreGraphics 画不出来，也没有别的 SVG 栅格器可用）。
//
//  栅格依据（Apple HIG, macOS icon）：
//      画布 1024 / 内容区 824（四周各留 100）/ 超椭圆 n=5
//      历史教训：原来 logo.png 只有 256×256，build.sh 却要 1024 那一档 → sips 4 倍插值放大，
//      icns 里 256@2x / 512 / 512@2x 三档全是糊的（见 AGENTS.md 第 ㉓ 轮）。
import Foundation
import CoreGraphics
import ImageIO

// ============================ 单一事实来源 ============================

let CANVAS: CGFloat = 1024            // 画布
let CONTENT: CGFloat = 824            // 内容区（可视方块）边长
let RADIUS: CGFloat = CONTENT / 2     // 超椭圆半径 412
let SQUIRCLE_N: CGFloat = 5           // 超椭圆指数：n 越大越接近方角，5 ≈ Apple macOS 图标
let CURVE_STEPS = 360                 // 超椭圆采样点数（1° 一步，与真曲线的偏差 < 0.02px）

let GRAD_TOP = (r: 78, g: 141, b: 247)   // #4E8DF7
let GRAD_BOT = (r: 27, g: 76, b: 196)    // #1B4CC4

let EDGE_W: CGFloat = 3              // 内描边宽度（1024 尺度）
let EDGE_A = (r: 255, g: 255, b: 255, a: 0.45)   // 顶部：受光
let EDGE_B = (r: 255, g: 255, b: 255, a: 0.07)   // 中段
let EDGE_C = (r: 0,   g: 0,   b: 0,   a: 0.22)   // 底部：背光

let GLYPH_FILL = (r: 247, g: 248, b: 250)   // #F7F8FA 近白（纯白在大尺寸下发死）
let CHECK_FILL = (r: 52,  g: 199, b: 89)    // #34C759 Apple 系统绿
let CHECK_W: CGFloat = 12                    // 勾线宽（原 11，换色后略加粗）

// 字形：沿用原 logo.svg 的构图（256 空间坐标系），只是换了缩放与位置
let GLYPH_SCALE: CGFloat = 3.15
let GLYPH_TX: CGFloat = 48.16
let GLYPH_TY: CGFloat = 98.56
// ★ 这组数怎么来的：原图字形高 152.5/256 = 59.6%，所以新版按 824 的 58% 反推：
//   3.15 * 152.5 = 480.4 ≈ 824 * 0.583。**别把它缩回去** ——
//   第一版按 2.82（52%）画过，16/32px 下字形糊成一个点（见 AGENTS.md 第 ㉓ 轮）。
let TRUNK_PATH = "M86 93 L86 163"
let ARM_PATH   = "M170 127 L170 150 L105 150"
let NODE_CENTERS: [(Double, Double)] = [(86, 74), (86, 182), (170, 108)]
let NODE_R: CGFloat = 19
let CHECK_PATH = "M186 190 L198 202 L222 172"

// ============================ 基础设施 ============================

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func col(_ c: (r: Int, g: Int, b: Int), _ a: Double = 1) -> CGColor {
    CGColor(colorSpace: srgb,
            components: [CGFloat(c.r) / 255, CGFloat(c.g) / 255, CGFloat(c.b) / 255, CGFloat(a)])!
}

func col(_ c: (r: Int, g: Int, b: Int, a: Double)) -> CGColor {
    CGColor(colorSpace: srgb,
            components: [CGFloat(c.r) / 255, CGFloat(c.g) / 255, CGFloat(c.b) / 255, CGFloat(c.a)])!
}

func newCtx(_ w: Int, _ h: Int) -> CGContext {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.translateBy(x: 0, y: CGFloat(h))     // 翻成 SVG 坐标系（y 向下），下面所有坐标都与 SVG 一致
    ctx.scaleBy(x: 1, y: -1)
    return ctx
}

func grad(_ colors: [CGColor], _ locs: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: locs)!
}

// 超椭圆（superellipse）：|x/a|^n + |y/b|^n = 1，n=5。比普通圆角矩形更接近 Apple 的连续曲率
func squirclePoints() -> [(CGFloat, CGFloat)] {
    var pts: [(CGFloat, CGFloat)] = []
    let e = 2 / SQUIRCLE_N
    for i in 0...CURVE_STEPS {
        let t = CGFloat(i) / CGFloat(CURVE_STEPS) * 2 * .pi
        let c = cos(t), s = sin(t)
        pts.append((CANVAS / 2 + RADIUS * (c < 0 ? -1 : 1) * pow(abs(c), e),
                    CANVAS / 2 + RADIUS * (s < 0 ? -1 : 1) * pow(abs(s), e)))
    }
    return pts
}

let SQ_PTS = squirclePoints()

func squirclePath() -> CGPath {
    let p = CGMutablePath()
    for (i, pt) in SQ_PTS.enumerated() {
        if i == 0 { p.move(to: CGPoint(x: pt.0, y: pt.1)) } else { p.addLine(to: CGPoint(x: pt.0, y: pt.1)) }
    }
    p.closeSubpath()
    return p
}

func squircleD() -> String {
    var out = ""
    for (i, pt) in SQ_PTS.enumerated() {
        out += (i == 0 ? "M" : "L") + String(format: "%.2f %.2f ", pt.0, pt.1)
    }
    return out + "Z"
}

func parseD(_ d: String) -> [(CGFloat, CGFloat)] {
    d.split(whereSeparator: { !"0123456789. -".contains($0) }).compactMap { tok in
        let v = tok.split(separator: " ").compactMap { Double($0) }
        return v.count == 2 ? (CGFloat(v[0]), CGFloat(v[1])) : nil
    }
}

// ============================ 绘制 ============================

func drawNew(_ ctx: CGContext, _ ox: CGFloat, _ oy: CGFloat, _ size: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: ox, y: oy)
    ctx.scaleBy(x: size / CANVAS, y: size / CANVAS)

    let sq = squirclePath()
    ctx.saveGState()
    ctx.addPath(sq)
    ctx.clip()
    ctx.drawLinearGradient(grad([col(GRAD_TOP), col(GRAD_BOT)], [0, 1]),
                           start: CGPoint(x: CANVAS / 2, y: CANVAS / 2 - RADIUS),
                           end:   CGPoint(x: CANVAS / 2, y: CANVAS / 2 + RADIUS), options: [])
    ctx.saveGState()
    ctx.addPath(sq)
    ctx.setLineWidth(EDGE_W)
    ctx.replacePathWithStrokedPath()      // 把路径换成「描边区域」再裁剪 → 只露内半边
    ctx.clip()
    ctx.drawLinearGradient(grad([col(EDGE_A), col(EDGE_B), col(EDGE_C)], [0, 0.55, 1]),
                           start: CGPoint(x: CANVAS / 2, y: CANVAS / 2 - RADIUS),
                           end:   CGPoint(x: CANVAS / 2, y: CANVAS / 2 + RADIUS), options: [])
    ctx.restoreGState()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.translateBy(x: GLYPH_TX, y: GLYPH_TY)
    ctx.scaleBy(x: GLYPH_SCALE, y: GLYPH_SCALE)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    let white = col(GLYPH_FILL)
    ctx.setStrokeColor(white)
    ctx.setLineWidth(16)
    ctx.beginPath()
    for (i, pt) in parseD(TRUNK_PATH).enumerated() {
        i == 0 ? ctx.move(to: CGPoint(x: pt.0, y: pt.1)) : ctx.addLine(to: CGPoint(x: pt.0, y: pt.1))
    }
    ctx.strokePath()
    ctx.beginPath()
    for (i, pt) in parseD(ARM_PATH).enumerated() {
        i == 0 ? ctx.move(to: CGPoint(x: pt.0, y: pt.1)) : ctx.addLine(to: CGPoint(x: pt.0, y: pt.1))
    }
    ctx.strokePath()
    ctx.setFillColor(white)
    for c in NODE_CENTERS {
        ctx.fillEllipse(in: CGRect(x: CGFloat(c.0) - NODE_R, y: CGFloat(c.1) - NODE_R,
                                   width: NODE_R * 2, height: NODE_R * 2))
    }
    ctx.setStrokeColor(col(CHECK_FILL))
    ctx.setLineWidth(CHECK_W)
    ctx.beginPath()
    for (i, pt) in parseD(CHECK_PATH).enumerated() {
        i == 0 ? ctx.move(to: CGPoint(x: pt.0, y: pt.1)) : ctx.addLine(to: CGPoint(x: pt.0, y: pt.1))
    }
    ctx.strokePath()
    ctx.restoreGState()
    ctx.restoreGState()
}

// ============================ 产出 ============================

let scriptPath = URL(fileURLWithPath: #file).standardizedFileURL
let root = scriptPath.deletingLastPathComponent().deletingLastPathComponent()
let pngPath = root.appendingPathComponent("resources/logo.png")
let svgPath = root.appendingPathComponent("resources/logo.svg")

let ctx = newCtx(Int(CANVAS), Int(CANVAS))
drawNew(ctx, 0, 0, CANVAS)
if let img = ctx.makeImage(),
   let dest = CGImageDestinationCreateWithURL(pngPath as CFURL, "public.png" as CFString, 1, nil) {
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { print("✗ logo.png 写入失败"); exit(1) }
} else { print("✗ logo.png 写入失败"); exit(1) }

let hex = { (c: (r: Int, g: Int, b: Int)) in String(format: "#%02X%02X%02X", c.r, c.g, c.b) }
let hexA = { (c: (r: Int, g: Int, b: Int, a: Double)) in String(format: "#%02X%02X%02X", c.r, c.g, c.b) }
let svg = """
<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="bg" gradientUnits="userSpaceOnUse" x1="512" y1="100" x2="512" y2="924">
      <stop offset="0" stop-color="\(hex(GRAD_TOP))"/><stop offset="1" stop-color="\(hex(GRAD_BOT))"/>
    </linearGradient>
    <linearGradient id="edge" gradientUnits="userSpaceOnUse" x1="512" y1="100" x2="512" y2="924">
      <stop offset="0" stop-color="\(hexA(EDGE_A))" stop-opacity="\(EDGE_A.a)"/>
      <stop offset="0.55" stop-color="\(hexA(EDGE_B))" stop-opacity="\(EDGE_B.a)"/>
      <stop offset="1" stop-color="\(hexA(EDGE_C))" stop-opacity="\(EDGE_C.a)"/>
    </linearGradient>
  </defs>
  <path d="\(squircleD())" fill="url(#bg)"/>
  <path d="\(squircleD())" fill="none" stroke="url(#edge)" stroke-width="\(String(format: "%.1f", EDGE_W))"/>
  <g transform="translate(\(String(format: "%.2f", GLYPH_TX)) \(String(format: "%.2f", GLYPH_TY))) scale(\(String(format: "%.2f", GLYPH_SCALE)))">
    <g stroke="\(hex(GLYPH_FILL))" stroke-width="16" fill="none" stroke-linecap="round" stroke-linejoin="round">
      <path d="\(TRUNK_PATH)"/>
      <path d="\(ARM_PATH)"/>
    </g>
    <g fill="\(hex(GLYPH_FILL))">
\(NODE_CENTERS.map { "      <circle cx=\"\(Int($0.0))\" cy=\"\(Int($0.1))\" r=\"\(Int(NODE_R))\"/>" }.joined(separator: "\n"))
    </g>
    <path d="\(CHECK_PATH)" fill="none" stroke="\(hex(CHECK_FILL))" stroke-width="\(Int(CHECK_W))" stroke-linecap="round" stroke-linejoin="round"/>
  </g>
</svg>
"""
do {
    try svg.write(to: svgPath, atomically: true, encoding: .utf8)
} catch {
    print("✗ logo.svg 写入失败：\(error)"); exit(1)
}

let pngSize = (try? FileManager.default.attributesOfItem(atPath: pngPath.path)[.size] as? Int) ?? 0
print("✓ resources/logo.png   1024×1024  \(pngSize) bytes")
print("✓ resources/logo.svg   \(svg.count) bytes")
