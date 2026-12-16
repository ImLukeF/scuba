import AppKit
import Testing
@testable import scuba

/// A 1920x1080 camera picture with some writing in it.
private func picture(_ lines: [String], size: CGFloat = 44) -> CIImage {
  let context = CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.45, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
  NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
  for (row, line) in lines.enumerated() {
    (line as NSString).draw(at: CGPoint(x: 600, y: 700 - CGFloat(row) * size * 1.4),
      withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.white])
  }
  NSGraphicsContext.current = nil
  return CIImage(cgImage: context.makeImage()!)
}

@Suite struct ReadingTests {
  // Published test numbers, not real cards.
  @Test(arguments: [true, false]) func findsCards(carefully: Bool) {
    for card in [["4242 4242 4242 4242"], ["EXAMPLE BANK", "3782 822463 10005", "12/29"], ["5555555555554444"], ["4000", "0566", "5566", "5556"]] {
      let found = cardNumbers(in: picture(card), carefully: carefully)
      #expect(!found.isEmpty, "\(card)")
      #expect(cardNumbers(in: picture(card).blurring(found), carefully: true).isEmpty, "\(card) can still be read")
    }
  }

  @Test(arguments: [true, false]) func leavesOtherNumbers(carefully: Bool) {
    let page = ["Flour 250 g, bake 180 for 45 min", "Order 1234567890123456", "Call 0400 000 000", "2024 2025 2026", "Total $1,249.50"]
    #expect(cardNumbers(in: picture(page), carefully: carefully).isEmpty)
  }

  @Test func findsWholeWords() {
    let line = "Add  Object  Shade Smooth"
    #expect(place(of: "object", in: line).map { String(line[$0]) } == "Object")
    #expect(place(of: "Shade Smooth", in: line) != nil)
    #expect(place(of: "Shad", in: line) == nil)
    #expect(place(of: "A", in: line) == nil)
  }
}
