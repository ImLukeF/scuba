import AppKit
import Testing
@testable import scuba

struct ScreenCardsTests {
  private var shot: [String: Any] {
    ["width": 1280, "height": 720,
     "display": ["bounds": rectJSON(CGRect(x: -1920, y: -1080, width: 1920, height: 1080))]]
  }

  @Test func decisionCanPlaceNotesWithoutClicking() throws {
    var decision = ReplyReader()
    decision.add("note 640 360 First\nnote 320 180 Second\ndone")
    decision.finish()
    #expect(decision.actions.isEmpty)
    let cards = ScreenCard.resolve(decision.notes, screen: shot, region: nil)
    #expect(cards == [
      ScreenCard(text: "First", point: CGPoint(x: -960, y: -540)),
      ScreenCard(text: "Second", point: CGPoint(x: -1440, y: -810)),
    ])
    let crop = CGRect(x: 400, y: 120, width: 640, height: 360)
    let cropped = ScreenCard.resolve(decision.notes, screen: shot, region: crop)
    #expect(cropped.first?.point == CGPoint(x: 720, y: 300))
  }

  @Test func marksCoverTheirPartOfTheScreen() throws {
    let reader = {
      var reader = ReplyReader()
      reader.add("mark 320 180 640 360 blue Day 1\nmark 0 0 100 100 red\nmark 1270 710 900 900 green edge\ndone")
      reader.finish()
      return reader
    }()
    let marks = ScreenCard.resolve(reader.notes, screen: shot, region: nil)
    #expect(marks.count == 3)
    #expect(marks[0] == ScreenCard(text: "Day 1", point: CGPoint(x: -960, y: -540), size: CGSize(width: 960, height: 540), colour: "blue"))
    #expect(marks[1].text.isEmpty && marks[1].colour == "red")
    #expect(marks[2].size == CGSize(width: 15, height: 15))
    let board = NoteBoard()
    _ = board.change(adding: marks, removing: [])
    #expect(board.describe().contains(#"n1 "Day 1" (blue mark)"#))
  }

  @Test func notesStayUntilTheyreRemoved() {
    let board = NoteBoard()
    let water = ScreenCard(text: "Water", point: CGPoint(x: 10, y: 10))
    let gym = ScreenCard(text: "Gym", point: CGPoint(x: 50, y: 50))
    #expect(board.change(adding: [water], removing: []) == [water])
    #expect(board.change(adding: [gym], removing: []) == [water, gym])
    #expect(board.change(adding: [], removing: []) == [water, gym])
    #expect(board.describe().contains(#"n1 "Water"; n2 "Gym""#))
    #expect(board.change(adding: [], removing: ["n1"]) == [gym])
    #expect(board.change(adding: [], removing: ["all"]).isEmpty)
    #expect(board.describe().isEmpty)
  }

  @Test func hintsGoButNotesStay() {
    let board = NoteBoard()
    let water = ScreenCard(text: "Water", point: CGPoint(x: 10, y: 10))
    let pick = ScreenCard(text: "Work or personal?", point: CGPoint(x: 50, y: 50))
    #expect(board.change(adding: [water], removing: [], hints: [pick]) == [water, pick])
    #expect(board.clearHints())
    #expect(board.cards == [water])
    #expect(!board.clearHints())
  }

  @Test func notesComeBackAfterRestart() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("scuba-notes-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let water = ScreenCard(text: "Water", point: CGPoint(x: 10, y: 10))
    _ = NoteBoard(file: file).change(adding: [water], removing: [])
    let reopened = NoteBoard(file: file)
    #expect(reopened.cards == [water])
    let gym = ScreenCard(text: "Gym", point: CGPoint(x: 50, y: 50))
    #expect(reopened.change(adding: [gym], removing: ["n1"]) == [gym])
    #expect(reopened.describe().contains(#"n2 "Gym""#))
  }

  @Test func ignoreInvalidCoordinates() throws {
    var decision = ReplyReader()
    decision.add("note -1 7 bad\nnote 27 721 bad\nnote 30 7\nnote 200 50 valid\ndone")
    decision.finish()
    let cards = ScreenCard.resolve(decision.notes, screen: shot, region: nil)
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
