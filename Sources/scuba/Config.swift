// Settings: which engine to use and each engine's model, kept in a small JSON file. The Gemini key lives in the
// login Keychain (or GEMINI_API_KEY).
import Foundation
import Security

struct Config: Codable {
  var engine: String = EngineName.claude.rawValue
  var models: [String: String] = [:]
  var codexEffort: String = "low"
  var claudeEffort: String = "low"

  init() {}

  /// Settings saved by an older Scuba keep their values; anything new takes its default.
  init(from decoder: Decoder) throws {
    let saved = try decoder.container(keyedBy: CodingKeys.self)
    engine = try saved.decodeIfPresent(String.self, forKey: .engine) ?? engine
    models = try saved.decodeIfPresent([String: String].self, forKey: .models) ?? models
    codexEffort = try saved.decodeIfPresent(String.self, forKey: .codexEffort) ?? codexEffort
    claudeEffort = try saved.decodeIfPresent(String.self, forKey: .claudeEffort) ?? claudeEffort
  }

  static let defaults: [EngineName: String] = [
    .gemini: "gemini-4-hydrogen",
    .claude: "sonnet",
    .codex: "gpt-6.1-terra",
    .agy: "gemini-4-hydrogen",
  ]

  static var folder: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let folder = base.appendingPathComponent("Scuba", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  static var file: URL { folder.appendingPathComponent("config.json") }

  static func load() -> Config {
    guard let data = try? Data(contentsOf: file), let config = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
    return config
  }

  func save() {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? encoder.encode(self).write(to: Config.file, options: .atomic)
  }

  var engineName: EngineName { EngineName(rawValue: engine) ?? .claude }

  func model(for engine: EngineName) -> String { models[engine.rawValue] ?? Config.defaults[engine] ?? "" }

  // MARK: Gemini key

  private static let service = "Scuba"
  private static let account = "gemini"

  static func geminiKey() -> String? {
    let env = ProcessInfo.processInfo.environment
    if let key = env["GEMINI_API_KEY"] ?? env["GOOGLE_API_KEY"], !key.isEmpty { return key }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: account, kSecReturnData as String: true,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func setGeminiKey(_ key: String) -> Bool {
    let match: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
    ]
    SecItemDelete(match as CFDictionary)
    var add = match
    add[kSecValueData as String] = Data(key.utf8)
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
  }
}
