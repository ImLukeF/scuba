import Foundation
import ApplicationServices
import Testing
@testable import scuba

struct ReplyTests {
  /// Feeds a reply a few characters at a time, the way engines stream it.
  private func read(_ reply: String, every size: Int = 3, _ seen: (ReplyReader) -> Void = { _ in }) -> ReplyReader {
    var reader = ReplyReader()
    var rest = reply[...]
    while !rest.isEmpty {
      reader.add(String(rest.prefix(size)))
      rest = rest.dropFirst(size)
      seen(reader)
    }
    reader.finish()
    return reader
  }

  @Test func eachCommandIsReadyAsItsLineEnds() {
    var counts: [Int] = []
    let reader = read("open /Applications\nkey cmd+2\ndone") { counts.append($0.actions.count) }
    #expect(counts.contains(1) && counts.contains(2))
    #expect(counts.firstIndex(of: 2)! < counts.count - 1)
    #expect(reader.actions[0]["target"] as? String == "/Applications")
    #expect(reader.actions[1]["combo"] as? String == "cmd+2")
    #expect(reader.ending == .done)
  }

  @Test(arguments: [1, 3, 500]) func typingStartsBeforeItsLineEndsAndLosesNothing(size: Int) {
    let reader = read("type  if (x) {  y[0] }\\nIt's \"done\" 🎉\nenter a b\nlook", every: size)
    let typed = { (command: Int) in
      reader.actions.filter { $0["command"] as? Int == command }.compactMap { $0["text"] as? String }.joined()
    }
    #expect(typed(0) == " if (x) {  y[0] }\nIt's \"done\" 🎉")
    #expect(typed(1) == "a b")
    #expect(reader.actions.last?["submit"] as? Bool == true)
    #expect(reader.actions.filter { $0["submit"] as? Bool == true }.count == 1)
    #expect(size == 500 || reader.actions.count > 4)
  }

  @Test func targetsAreRefsSpotsOrWords() {
    let actions = read("click e12\nclick 640, 400\ndouble click \"New Folder\"\nright e3\ndrag e4 100 200\npick e50 7:00pm\nfill e5 a b\nlook").actions
    #expect(actions[0]["ref"] as? String == "e12")
    #expect(actions[1]["x"] as? Double == 640 && actions[1]["y"] as? Double == 400)
    #expect(actions[2]["text"] as? String == "New Folder" && actions[2]["count"] as? Int == 2)
    #expect(actions[3]["button"] as? String == "right")
    #expect(actions[4]["fromRef"] as? String == "e4" && actions[4]["toX"] as? Double == 100 && actions[4]["toY"] as? Double == 200)
    #expect(actions[5]["option"] as? String == "7:00pm")
    #expect(actions[6]["text"] as? String == "a b")
  }

  @Test func fieldsAndDropdownsCanGoByName() {
    let actions = read("fill \"Save As\" Budget 2027\npick \"Paper Size\" US Letter\npick \"Format\" \"PNG\"\nfill \"Notes\"\ndone").actions
    #expect(actions.map { $0["name"] as? String } == ["Save As", "Paper Size", "Format", "Notes"])
    #expect(actions[0]["text"] as? String == "Budget 2027" && actions[0]["ref"] == nil)
    #expect(actions[1]["option"] as? String == "US Letter")
    #expect(actions[2]["option"] as? String == "PNG")
    #expect(actions[3]["text"] as? String == "")
  }

  @Test func aLabelBelongsToTheFieldBesideItOrBelow() {
    func field(_ x: Double, _ y: Double, _ name: String) -> Ref {
      Ref(element: AXUIElementCreateSystemWide(), frame: CGRect(x: x, y: y, width: 100, height: 20), role: "AXTextField", name: name)
    }
    let label = CGRect(x: 10, y: 10, width: 60, height: 16)
    #expect(nearest(to: label, in: [field(250, 8, "far"), field(80, 8, "beside"), field(10, 34, "below")])?.name == "beside")
    #expect(nearest(to: label, in: [field(10, 80, "further"), field(10, 34, "below"), field(300, 34, "elsewhere")])?.name == "below")
    #expect(nearest(to: label, in: [field(300, 200, "elsewhere")]) == nil)
  }

  @Test func waitsSayWhatTheyWaitFor() {
    let actions = read("wait\nwait \"Inbox\"\nwait app Notes\nwait change\nwait change 1 2 3 4 9\nwatch 5 1 2 3 4\nlook").actions
    #expect(actions.map { $0["type"] as? String } == ["wait", "wait_for", "wait_for", "wait_for_change", "wait_for_change", "watch"])
    #expect(actions[2]["app"] as? String == "Notes")
    #expect(actions[3]["x"] == nil)
    #expect(actions[4]["h"] as? Double == 4 && actions[4]["seconds"] as? Double == 9)
    #expect(actions[5]["x"] as? Double == 1 && actions[5]["seconds"] as? Double == 5)
  }

  @Test func anAnswerRunsToTheEndAndNothingAfterAnEndingRuns() {
    #expect(read("answer Two things:\n- tea\n- click e1").ending == .answer("Two things:\n- tea\n- click e1"))
    let reader = read("click e1\nlook\nclick e2")
    #expect(reader.actions.count == 1 && reader.ending == .look)
  }

  @Test func aLineThatIsNotACommandFailsInsteadOfBeingGuessedAt() {
    #expect(read("saw the event on 17 December\nI'll click it\ndone").actions.isEmpty)
    #expect(read("answer 271 GB free\ndone").ending == .answer("271 GB free"))
    #expect(read("scroll down").actions[0]["type"] as? String == "unknown")
  }

  @Test func aPartOfAWordIsNotAMatch() {
    #expect(mentions("Light mode", "light") && mentions("Use Light", "Light") && mentions("7:00pm", "7:00 pm"))
    #expect(!mentions("Spotlight", "Light") && !mentions("127.0.0.1:8766", "7:00"))
    #expect(plain("Export...") == plain("Export…") && plain("Don't Save") == plain("Don’t Save"))
  }

  @Test func measuredSilenceIsBoundedAndRechecked() {
    #expect(SpeechEndpoint.delay(sinceTranscript: 0, sinceSound: nil) == 0.65)
    #expect(SpeechEndpoint.delay(sinceTranscript: 0, sinceSound: 0.5) == 0.35)
    #expect(SpeechEndpoint.delay(sinceTranscript: 0.35, sinceSound: 0.015) > 0.29)
    #expect(SpeechEndpoint.delay(sinceTranscript: 0.35, sinceSound: 0.65) == 0)
    #expect(SpeechEndpoint.delay(sinceTranscript: 0.66, sinceSound: nil) == 0)
    #expect(SpeechEndpoint.delay(sinceTranscript: 0.9, sinceSound: 0.02) > 0.6)
    #expect(SpeechEndpoint.delay(sinceTranscript: 1.6, sinceSound: 0.7) == 0)
  }

  @Test func readinessStopsPollingOnSuccessOrTimeout() {
    var polls = 0
    #expect(waitUntil(seconds: 0.5) { polls += 1; return polls == 1 })
    #expect(polls == 1)
    #expect(!waitUntil(seconds: 0) { false })
  }
}
