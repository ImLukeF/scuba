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
    let points = actions[4]["points"] as? [[String: Any]] ?? []
    #expect(points.count == 2 && points[0]["ref"] as? String == "e4" && points[1]["x"] as? Double == 100 && points[1]["y"] as? Double == 200)
    #expect(actions[5]["option"] as? String == "7:00pm")
    #expect(actions[6]["text"] as? String == "a b")
  }

  @Test func aDragCanNameWhatItPicksUpAndWhereItDrops() {
    let actions = read("drag \"scuba-test-a.txt\" \"Scuba test archive\"\ndrag e16 \"Done\"\ndrag \"Water the plants\" 684, 260\nlook").actions
    let points = actions.map { $0["points"] as? [[String: Any]] ?? [] }
    #expect(points[0].map { $0["name"] as? String } == ["scuba-test-a.txt", "Scuba test archive"])
    #expect(points[1][0]["ref"] as? String == "e16" && points[1][1]["name"] as? String == "Done")
    #expect(points[2][0]["name"] as? String == "Water the plants" && points[2][1]["x"] as? Double == 684 && points[2][1]["y"] as? Double == 260)
  }

  @Test func aRebuiltControlIsTheSameKindSayingTheSameInTheSamePlace() {
    let control = { (role: String, name: String, x: CGFloat) in
      Ref(element: AXUIElementCreateSystemWide(), frame: CGRect(x: x, y: 300, width: 13, height: 13), role: role, name: name)
    }
    let arrow = control(kAXDisclosureTriangleRole, "\"0\"", 170)
    #expect(arrow.isSame(as: control(kAXDisclosureTriangleRole, "\"0\"", 171)))
    #expect(!arrow.isSame(as: control(kAXDisclosureTriangleRole, "\"0\"", 190)))
    #expect(!arrow.isSame(as: control(kAXDisclosureTriangleRole, "\"1\"", 170)))
    #expect(!arrow.isSame(as: control(kAXButtonRole, "\"0\"", 170)))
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

  @Test(arguments: [1, 4, 500]) func pastedLinesArriveExactlyAsWritten(size: Int) {
    let code = "def water(ml):\n    return {\n        \"ml\": ml,\n    }\n\nlook"
    let reader = read("click e2\npaste\n\(code)\n/paste\nkey cmd+s\ndone", every: size)
    #expect(reader.actions.map { $0["type"] as? String } == ["click_ref", "paste", "key"])
    #expect(reader.actions[1]["text"] as? String == code)
    #expect(reader.commands[1] == "paste (6 lines)" && reader.ending == .done)
    let open = read("paste\na = 1\nlook", every: size)
    #expect(open.actions.first?["text"] as? String == "a = 1" && open.ending == .look)
  }

  @Test func keysAndButtonsAreHeldForTheMouse() {
    let actions = read("shift+click e5\nmiddle+drag 1 2 3 4\nshift+middle+drag 1 2 3 4 5 6\nctrl+scroll 9 9 200\nmove 5 6\nkey cmd+shift+s\nlook").actions
    #expect(actions[0]["ref"] as? String == "e5" && actions[0]["hold"] as? [String] == ["shift"])
    #expect(actions[1]["button"] as? String == "middle" && heldKeys(actions[1]).isEmpty)
    #expect(actions[2]["button"] as? String == "middle" && heldKeys(actions[2]) == .maskShift)
    #expect((actions[2]["points"] as? [[String: Any]])?.count == 3)
    #expect(heldKeys(actions[3]) == .maskControl && actions[3]["dy"] as? Int == 200)
    #expect(actions[4]["x"] as? Double == 5 && actions[4]["hold"] == nil)
    #expect(actions[5]["combo"] as? String == "cmd+shift+s")
  }

  @Test func picturesSayWhichPartAndWhere() {
    let reader = read("snap\nsnap 1 2 3 4\nsnap e7 ~/Desktop/a b.png\nsnap window \"~/Desktop/c.png\"\nrecord 3 1 2 3 4\nrecord 5\ncamera\nlook 10 20 30 40")
    let actions = reader.actions
    #expect(actions[0]["x"] == nil && actions[0]["path"] == nil)
    #expect(actions[1]["h"] as? Double == 4)
    #expect(actions[2]["ref"] as? String == "e7" && actions[2]["path"] as? String == "~/Desktop/a b.png")
    #expect(actions[3]["window"] as? Bool == true && actions[3]["path"] as? String == "~/Desktop/c.png")
    #expect(actions[4]["seconds"] as? Double == 3 && actions[4]["w"] as? Double == 3)
    #expect(actions[5]["seconds"] as? Double == 5 && actions[6]["type"] as? String == "camera")
    #expect(reader.ending == .look && reader.closer?["w"] as? Double == 30)
  }

  @Test func longWaitsAndSounds() {
    let actions = read("wait \"Export complete\" 120\nwait \"Step 3\"\nwait sound finger_snapping 60\nlook").actions
    #expect(actions[0]["text"] as? String == "Export complete" && actions[0]["seconds"] as? Double == 120)
    #expect(actions[1]["text"] as? String == "Step 3" && actions[1]["seconds"] == nil)
    #expect(actions[2]["sound"] as? String == "finger_snapping" && actions[2]["seconds"] as? Double == 60)
  }

  @Test func terminalsAreLockedUntilNamed() throws {
    let open: [String: Any] = ["type": "open", "target": "Terminal"]
    #expect(throws: Failure.self) { try guardTerminals(open, asked: ["tidy my Desktop"]) }
    #expect(throws: Failure.self) { try guardTerminals(["type": "open", "target": "ssh://example.com"], asked: ["hi"]) }
    try guardTerminals(open, asked: ["open Terminal and list my files", "now sort them"])
    try guardTerminals(["type": "open", "target": "TextEdit"], asked: ["write a note"])
    #expect(!isShell(URL(fileURLWithPath: "/System/Applications/TextEdit.app")))
  }

  @Test func savingNeverReplacesAFile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("scuba-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = try freshFile(folder.path + "/chart", ending: "png")
    try Data().write(to: first)
    #expect(first.lastPathComponent == "chart.png")
    #expect(try freshFile(folder.path + "/chart.png", ending: "png").lastPathComponent == "chart 2.png")
    #expect(throws: Failure.self) { try freshFile(folder.path + "/nowhere/chart.png", ending: "png") }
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

  @Test func aReplyToldToStopEndsWithoutCountingAsAFailure() async {
    let turn = Turn()
    #expect(turn.interrupt())
    #expect(!turn.interrupt())
    turn.finish(error: "Claude stopped with an error.", stopped: turn.interrupted)
    await #expect(throws: Interrupted.self) { try await turn.wait() }
  }

  @Test func aReplyThatHasEndedCannotBeStopped() async throws {
    let turn = Turn()
    turn.append("done")
    turn.finish()
    #expect(!turn.interrupt())
    #expect(try await turn.wait() == "done")
  }

  @Test func aReplyThatNeverStopsWhenToldIsAFailure() async {
    let turn = Turn()
    #expect(turn.interrupt())
    turn.finish(error: "The engine timed out.")
    await #expect(throws: EngineError.self) { try await turn.wait() }
  }
}
