// Draws Scuba's app icon from the indicator's own mark (Sources/scuba/Mark.swift) and writes it as an .icns.
// scripts/build.sh compiles and runs it: swiftc -parse-as-library Sources/scuba/Mark.swift scripts/icon.swift
import AppKit
import SwiftUI

@main
struct Icon {
  @MainActor static func main() throws {
    let out = URL(fileURLWithPath: CommandLine.arguments[1])
    let set = FileManager.default.temporaryDirectory.appendingPathComponent("Scuba-\(UUID().uuidString).iconset")
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: set) }
    for points in [16, 32, 128, 256, 512] {
      for scale in [1, 2] {
        // macOS icons sit on an 824-point tile in a 1024 canvas, leaving room for the shadow.
        let tile = ScubaMark(active: false, corner: 0.225)
          .frame(width: 824, height: 824)
          .shadow(color: .black.opacity(0.28), radius: 18, y: 10)
          .frame(width: 1024, height: 1024)
        let renderer = ImageRenderer(content: tile)
        renderer.scale = Double(points * scale) / 1024
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
          throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: set.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
      }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", set.path, "-o", out.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    if iconutil.terminationStatus != 0 { throw CocoaError(.fileWriteUnknown) }
  }
}
