// Draws Resources/AppIcon.icns: swiftc scripts/make-icon.swift -o /tmp/make-icon && /tmp/make-icon Resources
import AppKit
import SwiftUI

func rgb(_ h: UInt32) -> Color { Color(red: Double(h >> 16 & 255) / 255, green: Double(h >> 8 & 255) / 255, blue: Double(h & 255) / 255) }

struct Road: Shape {            // perspective road, vanishing at the horizon
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.midX - r.width * 0.035, y: r.minY)); p.addLine(to: CGPoint(x: r.midX + r.width * 0.035, y: r.minY))
            p.addLine(to: CGPoint(x: r.midX + r.width * 0.46, y: r.maxY)); p.addLine(to: CGPoint(x: r.midX - r.width * 0.46, y: r.maxY)); p.closeSubpath()
        }
    }
}
struct Dashes: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            for (a, b) in [(0.10, 0.22), (0.32, 0.52), (0.66, 1.0)] {
                func w(_ t: Double) -> Double { r.width * (0.005 + 0.032 * t) }
                let y0 = r.minY + r.height * a, y1 = r.minY + r.height * b
                p.move(to: CGPoint(x: r.midX - w(a), y: y0)); p.addLine(to: CGPoint(x: r.midX + w(a), y: y0))
                p.addLine(to: CGPoint(x: r.midX + w(b), y: y1)); p.addLine(to: CGPoint(x: r.midX - w(b), y: y1)); p.closeSubpath()
            }
        }
    }
}

struct Icon: View {             // Apple's 1024 grid: an 824-point rounded tile with room for its shadow
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [rgb(0x5AC1FF), rgb(0x1467E8)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 185, style: .continuous).strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: 5))
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.3), radius: 14, y: 12)
            Circle().fill(LinearGradient(colors: [.white, rgb(0xC9D3E0)], startPoint: .top, endPoint: .bottom))
                .frame(width: 610).shadow(color: rgb(0x06276B).opacity(0.45), radius: 26, y: 18)
            Circle().fill(LinearGradient(colors: [rgb(0x11161F), rgb(0x343D4B)], startPoint: .top, endPoint: .bottom)).frame(width: 530)
            ZStack {
                LinearGradient(colors: [rgb(0x122B66), rgb(0x3E6FC4), rgb(0xFFB36B)], startPoint: .top, endPoint: .init(x: 0.5, y: 0.52))
                Rectangle().fill(LinearGradient(colors: [rgb(0x1F5A54), rgb(0x0B2B2C)], startPoint: .top, endPoint: .bottom)).frame(height: 208).offset(y: 104)
                Road().fill(LinearGradient(colors: [rgb(0x59616E), rgb(0x20252E)], startPoint: .top, endPoint: .bottom)).frame(width: 416, height: 208).offset(y: 104)
                Dashes().fill(.white).frame(width: 416, height: 208).offset(y: 104)
            }
            .frame(width: 416, height: 416).clipShape(Circle())
            .overlay(Circle().strokeBorder(.black.opacity(0.45), lineWidth: 12))
            Ellipse().fill(LinearGradient(colors: [.white.opacity(0.5), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: 290, height: 150).offset(y: -118)
            Circle().fill(LinearGradient(colors: [rgb(0xFF6A5E), rgb(0xE0241B)], startPoint: .top, endPoint: .bottom))
                .overlay(Circle().strokeBorder(.white, lineWidth: 14)).frame(width: 138)
                .shadow(color: .black.opacity(0.3), radius: 10, y: 6).offset(x: 236, y: -236)
        }
        .frame(width: 1024, height: 1024)
    }
}

MainActor.assumeIsolated {
    let out = URL(fileURLWithPath: CommandLine.arguments[1])
    let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
    try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
        let r = ImageRenderer(content: Icon())
        r.scale = CGFloat(points * scale) / 1024
        let png = NSBitmapImageRep(cgImage: r.cgImage!).representation(using: .png, properties: [:])!
        try! png.write(to: set.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    p.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
    try! p.run(); p.waitUntilExit()
    try? FileManager.default.removeItem(at: set)
    exit(p.terminationStatus)
}
