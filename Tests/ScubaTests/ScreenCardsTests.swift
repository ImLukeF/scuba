import AppKit
import Testing
@testable import scuba

struct ScreenCardsTests {
  private var shot: [String: Any] {
    ["width": 1280, "height": 720,
     "display": ["bounds": rectJSON(CGRect(x: -1920, y: -1080, width: 1920, height: 1080))]]
  }

  @Test func decisionCanPlaceCardsWithoutClicking() throws {
    let decision = try parseDecision(#"{"done":true,"cards":[{"text":"First","x":640,"y":360},{"text":"Second","x":320,"y":180}]}"#)
    #expect(decision.actions.isEmpty)
    let cards = ScreenCard.resolve(try #require(decision.cards), screen: shot, region: nil)
    #expect(cards == [
      ScreenCard(text: "First", point: CGPoint(x: -960, y: -540)),
      ScreenCard(text: "Second", point: CGPoint(x: -1440, y: -810)),
    ])
    let crop = CGRect(x: 400, y: 120, width: 640, height: 360)
    let cropped = ScreenCard.resolve(try #require(decision.cards), screen: shot, region: crop)
    #expect(cropped.first?.point == CGPoint(x: 720, y: 300))
  }

  @Test func omittedAndClearedAreDifferent() throws {
    let unchanged = try parseDecision(#"{"say":"Reading"}"#)
    let cleared = try parseDecision(#"{"cards":[]}"#)
    #expect(unchanged.cards == nil)
    #expect(cleared.cards?.isEmpty == true)
  }

  @Test func ignoreInvalidCoordinates() throws {
    let decision = try parseDecision(#"{"cards":[{"text":"bad","x":-1,"y":7},{"text":"bad","x":27,"y":721},{"text":"  ","x":30,"y":7},{"text":"valid","x":200,"y":50}]}"#)
    let cards = ScreenCard.resolve(try #require(decision.cards), screen: shot, region: nil)
    #expect(cards.map(\.text) == ["valid"])
  }

  @Test func keepVisibleAndClearOfOtherCards() {
    let visible = CGRect(x: -1920, y: 120, width: 1920, height: 1024)
    let size = CGSize(width: 215, height: 62)
    var occupied = [CGRect(x: -1020, y: 1040, width: 120, height: 104)]
    for target in [CGPoint(x: -960, y: 1100), CGPoint(x: -1920, y: 100),
                   CGPoint(x: -1920, y: 100), CGPoint(x: 0, y: 1200)] {
      let frame = ScreenCard.frame(at: target, size: size, in: visible, avoiding: occupied)
      #expect(visible.contains(frame))
      #expect(!occupied.contains(where: frame.intersects))
      occupied.append(frame)
    }
  }

  @MainActor @Test func labelsPassClicksThroughAndResize() {
    _ = NSApplication.shared
    let box = ScreenCardPanel()
    let point = CGPoint(x: 400, y: 300)
    let area = CGRect(x: 0, y: 0, width: 800, height: 600)
    func show(_ text: String) {
      box.place(ScreenCard(text: text, point: point), at: point, in: area, avoiding: [])
    }
    show("Short")
    let small = box.frame
    #expect(small.width < 150 && small.height >= 32)
    #expect(box.ignoresMouseEvents && !box.isVisible)
    #expect(abs(small.midX - point.x) <= 1 && abs(small.midY - point.y) <= 1)
    show(String(repeating: "This spans several lines of text. ", count: 3))
    #expect(box.frame.height > small.height && box.frame.width > small.width)
    #expect(area.contains(box.frame))
  }
}
