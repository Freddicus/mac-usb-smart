/// Which macOS versions macsmart has been tried on with a real drive.
public enum SystemSupport {
    /// A line asking for a report, on the older versions that it supports but where nobody has
    /// said yet how reading a real drive goes. Shrink the range as reports come in.
    public static func untestedNotice(macOS major: Int) -> String? {
        guard (12...14).contains(major) else { return nil }
        return "note: nobody has reported reading a real drive on macOS \(major) yet. Please tell us how it goes: "
            + "https://github.com/Freddicus/mac-usb-smart/issues/new?template=hardware-report.yml"
    }
}
