import Foundation
import Testing
@testable import scuba

struct ReplyTests {
  /// Feeds a reply a few characters at a time, the way engines stream it.
  private func stream(_ reply: String, every size: Int = 3) -> [(String?, Int)] {
    var reader = ReplyReader()
    var seen: [(String?, Int)] = []
    var index = reply.startIndex
    while index < reply.endIndex {
      let end = reply.index(index, offsetBy: size, limitedBy: reply.endIndex) ?? reply.endIndex
      reader.add(String(reply[index..<end]))
      seen.append((reader.say, reader.actions.count))
      index = end
    }
    return seen
  }

  @Test func actionsArriveOneAtATimeBeforeTheReplyEnds() {
    let reply = #"{"say":"Opening \"Apps\"","actions":[{"type":"open","target":"/Applications"},{"type":"key","combo":"cmd+2"}],"done":true,"result":"Opened"}"#
    let seen = stream(reply)
    let firstSay = seen.firstIndex { $0.0 != nil }!
    let firstAction = seen.firstIndex { $0.1 == 1 }!
    let secondAction = seen.firstIndex { $0.1 == 2 }!
    #expect(seen[firstSay].0 == #"Opening "Apps""#)
    #expect(firstSay < firstAction && firstAction < secondAction && secondAction < seen.count - 1)
  }

  @Test func bracesInsideTextAndNestedValuesDontConfuseIt() {
    var reader = ReplyReader()
    reader.add(#"{"say":"a } ] { [","actions":[{"type":"type","text":"if (x) { y[0] }"},{"type":"applescript","script":"say \"}\""}],"cards":[{"text":"x","x":1,"y":2}]}"#)
    #expect(reader.say == "a } ] { [")
    #expect(reader.actions.count == 2)
    #expect(reader.actions[0]["text"] as? String == "if (x) { y[0] }")
    #expect(reader.actions[1]["script"] as? String == #"say "}""#)
  }

  @Test func onlyTheActionsListCounts() {
    var reader = ReplyReader()
    reader.add(#"{"say":"","cards":[{"text":"x","x":1,"y":2}],"actions":[]}"#)
    #expect(reader.actions.isEmpty)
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
