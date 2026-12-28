import AppKit
import Testing
@testable import scuba

struct RulesTests {
  private func rules(allowed: [String] = []) throws -> Rules {
    try Rules(["blockedApps": ["Mots de passe", "keychain access"], "blockedPatterns": ["pass(?:word|wd)"], "allowedApps": allowed])
  }

  @Test func blocksByAnyOfAnAppsNames() throws {
    let rules = try rules()
    #expect(rules.verdict(["1Password.app", "com.1password.1password"]) == .blocked)
    #expect(rules.verdict(["Trousseau", "Keychain Access.app"]) == .blocked)
    #expect(rules.verdict(["MOTS DE\u{00AD} PASSE"]) == .blocked)
    #expect(rules.verdict(["Notes", "com.apple.Notes"]) == .fine)
  }

  @Test func anAllowedListRulesOutEverythingElseAndNeverUnblocks() throws {
    let rules = try rules(allowed: ["com.apple.Notes", "1Password"])
    #expect(rules.verdict(["Notes", "com.apple.Notes"]) == .fine)
    #expect(rules.verdict(["Safari", "com.apple.Safari"]) == .notAllowed)
    #expect(rules.verdict(["1Password"]) == .blocked)
    #expect(rules.verdict([]) == .notAllowed)
  }

  @Test func aJobWithIncompleteRulesIsRefused() {
    #expect(throws: (any Error).self) { try Rules(nil) }
    #expect(throws: (any Error).self) { try Rules(["blockedApps": [String](), "allowedApps": [String]()]) }
    #expect(throws: (any Error).self) { try Rules(["blockedApps": [String](), "blockedPatterns": ["("], "allowedApps": [String]()]) }
  }

  @Test func opensAreCheckedByTheAppThatWouldOpenThem() {
    #expect(appToOpen(["target": "Calculator"])?.lastPathComponent == "Calculator.app")
    #expect(appToOpen(["target": "/System/Applications/Notes.app"])?.lastPathComponent == "Notes.app")
    #expect(appToOpen(["target": "youtube.com/results"]) == URL(string: "https://youtube.com").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) })
    #expect(appToOpen(["target": "https://example.com", "app": "Safari"])?.lastPathComponent == "Safari.app")
  }
}
