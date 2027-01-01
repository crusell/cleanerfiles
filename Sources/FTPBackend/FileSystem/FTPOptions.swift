import Foundation
import VFS

extension FTPOptions.Encoding {
    var encoding: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .windows1252: .windowsCP1252
        case .latin1: .isoLatin1
        case .windows1251: .windowsCP1251
        case .shiftJIS: .shiftJIS
        // Foundation has no names for these. The numbers are those of Core Foundation with the highest bit set.
        case .cp437: String.Encoding(rawValue: 0x8000_0400)
        // Code page 936. Linux does not know the number of GBK itself.
        case .gbk: String.Encoding(rawValue: 0x8000_0421)
        case .big5: String.Encoding(rawValue: 0x8000_0A03)
        case .eucKR: String.Encoding(rawValue: 0x8000_0940)
        }
    }
}
