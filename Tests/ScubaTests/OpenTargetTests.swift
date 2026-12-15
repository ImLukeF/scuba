import Foundation
import Testing
@testable import scuba

struct OpenTargetTests {
  @Test func applicationTargetsNeverSelectADirectory() throws {
    let targets = [try OpenTarget.resolve("Finder"), OpenTarget.application(URL(fileURLWithPath: "/Example/Random.app"))]
    for target in targets {
      guard case .application(let url) = target else { Issue.record("Expected an application"); return }
      let decision = target.decision
      #expect(decision.actions.count == 1)
      #expect(decision.actions.first?["type"] as? String == "focus_app")
      #expect(decision.actions.first?["app"] as? String == url.path)
      #expect(decision.actions.first?["path"] == nil)
    }
  }

  @Test func applicationsResolvesToAFolderByNameAndPath() throws {
    let apps = try OpenTarget.resolve("/Applications", folderOnly: true)
    #expect(OpenTarget.named("Applications") == apps)
    #expect(try OpenTarget.resolve("Applications") == apps)
    #expect(apps.decision.actions.first?["type"] as? String == "open_folder")
    #expect(apps.decision.actions.first?["path"] as? String == "/Applications")
  }

  @Test func shorterAppNamesMustBeUnambiguous() {
    let one = URL(fileURLWithPath: "/Applications/Example Reader.app")
    let other = URL(fileURLWithPath: "/Applications/Other Reader.app")
    #expect(OpenTarget.uniqueSuffix("Reader", in: [one]) == one)
    #expect(OpenTarget.uniqueSuffix("read", in: [one]) == nil)
    #expect(OpenTarget.uniqueSuffix("Reader", in: [one, other]) == nil)
  }

  @Test func invalidLaunchTargetsFailClosed() {
    #expect(throws: Failure.self) { try OpenTarget.resolve("/System/Applications/Notes.app", folderOnly: true) }
    #expect(throws: Failure.self) { try OpenTarget.resolve("/etc/hosts") }
    #expect(throws: Failure.self) { try OpenTarget.resolve("Finder and run another command") }
  }

  @Test func readingAndActingAreSeparate() throws {
    let action = try parseDecision(#"{"actions":[{"type":"open_folder","path":"/Applications"}],"done":true,"result":"Opened","isAnswer":false}"#)
    #expect(action.actions.first?["type"] as? String == "open_folder" && action.isAnswer == false)
    let answer = try parseDecision(#"{"done":true,"result":"Your answer","isAnswer":true}"#)
    #expect(answer.actions.isEmpty && answer.isAnswer == true)
    #expect(!action.completion(acted: true, steps: 1, seconds: 0).isAnswer)
    #expect(answer.completion(acted: true, steps: 2, seconds: 0).isAnswer)
    #expect(try parseDecision(#"{"done":true,"result":"Which one?","isAnswer":false}"#)
      .completion(acted: false, steps: 1, seconds: 0).isAnswer)
  }
}
