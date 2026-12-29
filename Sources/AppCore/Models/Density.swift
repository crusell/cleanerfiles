/// How tightly the rows of a file list are packed (design-spec.md section 8.4).
public enum Density: String, Codable, Sendable, CaseIterable {
    case compact, regular, comfortable
}
