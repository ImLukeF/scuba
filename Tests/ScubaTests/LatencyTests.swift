import Foundation
import Testing
@testable import scuba

struct LatencyTests {
  @Test func partialCanOnlyBeUsedForTheMatchingFinalOnce() async throws {
    let plan = Prediction { _ in true }
    plan.update("Open Notes")
    try await Task.sleep(for: .milliseconds(160))
    #expect(plan.take("Open Notes and write") == nil)
    plan.update("Open Notes.")
    #expect(plan.take("Open Notes.") == "Notes")
    #expect(plan.take("Open Notes") == nil)
  }

  @Test func correctionAndCancellationDiscardOldInference() async throws {
    let plan = Prediction { _ in
      try? await Task.sleep(for: .milliseconds(100))
      return true
    }
    plan.update("Open Calendar")
    try await Task.sleep(for: .milliseconds(90))
    plan.update("Open Calculator")
    try await Task.sleep(for: .milliseconds(250))
    #expect(plan.take("Open Calendar") == nil)
    #expect(plan.take("Open Calculator") == "Calculator")
    plan.update("Open Calendar")
    plan.cancel()
    try await Task.sleep(for: .milliseconds(190))
    #expect(plan.take("Open Calendar") == nil)
  }

  @Test func localPreparationNeverBlocksForInference() {
    let plan = Prediction { _ in
      try? await Task.sleep(for: .seconds(2))
      return true
    }
    plan.update("Open Notes")
    #expect(plan.take("Open Notes") == nil)
    #expect(Prediction.candidate("Open Google Chrome.") == "Google Chrome")
    #expect(Prediction.candidate("Don't open Safari") == nil)
    #expect(Prediction.candidate("Open Safari?") == nil)
    #expect(Prediction.candidate("Open /tmp/Foo") == nil)
    #expect(Prediction.candidate("Open a.b") == nil)
    #expect(Prediction.candidate("Open") == nil)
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

  @Test func windowIndexRejectsChangesAndStaleReads() {
    #expect(WindowIndex.usable(sameWindow: true, sameBounds: true, changed: false, age: 0.25))
    #expect(!WindowIndex.usable(sameWindow: false, sameBounds: true, changed: false, age: 0.01))
    #expect(!WindowIndex.usable(sameWindow: true, sameBounds: false, changed: false, age: 0.01))
    #expect(!WindowIndex.usable(sameWindow: true, sameBounds: true, changed: true, age: 0.01))
    #expect(!WindowIndex.usable(sameWindow: true, sameBounds: true, changed: false, age: 0.36))
  }
}
