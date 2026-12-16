import CoreGraphics
import Testing
@testable import scuba

@Suite struct WatchTests {
  private func frame(_ width: Int, _ height: Int, paint: CGRect? = nil) -> Frame {
    var pixels = [UInt8](repeating: 60, count: width * height * 4)
    if let paint {
      for y in Int(paint.minY)..<Int(paint.maxY) {
        for x in Int(paint.minX)..<Int(paint.maxX) { pixels[(y * width + x) * 4 + 1] = 220 }
      }
    }
    return Frame(pixels: pixels, width: width, height: height, at: 0)
  }

  @Test func seesAPartOfTheScreenChange() {
    #expect(changed(frame(100, 80), frame(100, 80, paint: CGRect(x: 40, y: 20, width: 12, height: 12))))
  }

  @Test func ignoresFramesThatLookTheSame() {
    #expect(!changed(frame(100, 80), frame(100, 80)))
    #expect(!changed(frame(100, 80), frame(100, 80, paint: CGRect(x: 10, y: 10, width: 1, height: 1))))
  }
}
