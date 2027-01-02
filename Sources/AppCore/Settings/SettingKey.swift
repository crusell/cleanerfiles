import Foundation

/// The name of a setting in `UserDefaults`, its default, and how it is stored. What is stored can have been written by
/// another version or by hand, so a value that does not fit counts as not set.
struct SettingKey<Value: Sendable>: Sendable {
    let name: String
    let standard: Value
    fileprivate let read: @Sendable (Any) -> Value?
    fileprivate let write: @Sendable (Value) -> Any
}

extension SettingKey where Value == Bool {
    init(_ name: String, _ standard: Bool) {
        self.init(name: name, standard: standard, read: { $0 as? Bool }, write: { $0 })
    }
}

extension SettingKey where Value == Int {
    init(_ name: String, _ standard: Int, in range: ClosedRange<Int>) {
        self.init(
            name: name, standard: standard, read: { ($0 as? Int).flatMap { range.contains($0) ? $0 : nil } },
            write: { $0 })
    }
}

extension SettingKey where Value == Int? {
    /// Without a value 0 is stored, so the range has to begin above it.
    init(_ name: String, _ standard: Int?, in range: ClosedRange<Int>) {
        self.init(
            name: name, standard: standard,
            read: {
                guard let number = $0 as? Int else { return nil }
                return number == 0 ? .some(nil) : range.contains(number) ? number : nil
            }, write: { $0 ?? 0 })
    }
}

extension SettingKey where Value: RawRepresentable, Value.RawValue == String {
    init(_ name: String, _ standard: Value, among values: [Value]) {
        let values = values.map(\.rawValue)
        self.init(
            name: name, standard: standard,
            read: { ($0 as? String).flatMap { values.contains($0) ? Value(rawValue: $0) : nil } },
            write: { $0.rawValue })
    }
}

extension SettingKey where Value == EditorApp? {
    /// No app is stored as an empty dictionary.
    init(_ name: String) {
        self.init(
            name: name, standard: nil,
            read: {
                guard let stored = $0 as? [String: String], let id = stored["bundleID"], !id.isEmpty else { return nil }
                return EditorApp(bundleID: id, name: stored["name"] ?? id)
            },
            write: { app in app.map { ["bundleID": $0.bundleID, "name": $0.name] } ?? [:] })
    }
}

extension UserDefaults {
    func value<Value>(_ key: SettingKey<Value>) -> Value {
        object(forKey: key.name).flatMap(key.read) ?? key.standard
    }

    func set<Value>(_ value: Value, _ key: SettingKey<Value>) { set(key.write(value), forKey: key.name) }
}
