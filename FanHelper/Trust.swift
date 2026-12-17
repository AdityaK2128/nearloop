import Foundation
import Security

/// Whom the fan helper answers: the app it lives in, signed by the helper's own developer team.
enum HelperTrust {
    /// The code-signing requirement a client must meet; nil for an identifier or team that isn't plain letters,
    /// digits, dots and hyphens, so nothing can be slipped into the requirement.
    static func requirement(appIdentifier: String, team: String) -> String? {
        guard !appIdentifier.isEmpty, !team.isEmpty,
              appIdentifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }),
              team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return "identifier \"\(appIdentifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// The team that signed this program; nil for an unsigned or ad-hoc build, which then answers no one.
    static func ownTeam() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
