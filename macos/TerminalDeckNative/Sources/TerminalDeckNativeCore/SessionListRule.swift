/// The session list is a view, never a reason to delete a saved session.
public enum SessionListRule {
    public static func shows(deviceOn: Bool, readable: Bool, hoot: Bool) -> Bool {
        !hoot && (deviceOn || readable)
    }
}
