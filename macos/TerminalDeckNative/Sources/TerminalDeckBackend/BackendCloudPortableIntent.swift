import Foundation

/// Only the source home prefix is portable. Device identifiers and paths outside it stay literal.
public enum BackendCloudPortableIntent {
    public static func export(_ value: String, home: String) -> String {
        value == home ? "${TD_HOME}" : value.replacingOccurrences(of: home + "/", with: "${TD_HOME}/")
    }
    public static func place(_ value: String, home: String) -> String {
        value == "${TD_HOME}" ? home : value.replacingOccurrences(of: "${TD_HOME}/", with: home + "/")
    }
}
