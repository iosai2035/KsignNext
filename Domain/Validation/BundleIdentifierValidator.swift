import Foundation

/// Bundle-identifier syntax: dot-separated labels of letters,
/// digits and hyphens; no empty label, no leading/trailing dot.
/// This is a syntax check only — coverage against a provisioning
/// profile is a separate, signing-time check.
public enum BundleIdentifierValidator {
    public static func isValid(_ bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        guard !bundleIdentifier.hasPrefix("."), !bundleIdentifier.hasSuffix(".") else { return false }
        guard !bundleIdentifier.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.")
        guard bundleIdentifier.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return bundleIdentifier.split(separator: ".").allSatisfy { !$0.isEmpty }
    }
}
