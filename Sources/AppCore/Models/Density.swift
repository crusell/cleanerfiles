/// How tightly the rows of a file list are packed (design-spec.md section 8.4).
public enum Density: Hashable, Sendable, CaseIterable {
    case compact, regular, comfortable
}
