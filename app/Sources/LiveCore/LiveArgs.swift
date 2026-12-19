/// Pure logic for the always-listening `opendive live` child's arguments.
///
/// The child's own mode flags depend on the app's mode: only a mode that
/// acts (`background`, `drive`) starts the child with `--live --mode …`.
/// In `dry-run` or `guide` the same child runs as an observing live session,
/// so a stale mode can never post input.
///
/// In private mode the child gets `--privacy-app` and `--privacy-box` as a
/// complete, valid pair. The CLI refuses a private session missing either
/// half, and a child spawned without them would treat the whole screen as
/// its target, so a bad box means no private flags at all (the caller must
/// not spawn a private live child in that case).
public enum LiveArgs {
    /// The `opendive live` arguments for the always-listening child in `mode`.
    public static func arguments(
        provider: String,
        mode: String,
        privateApp: String = "",
        privateBox: [Int]? = nil
    ) -> [String] {
        var args = ["live", "--provider", provider]
        if mode == "background" || mode == "drive" {
            args += ["--live", "--mode", mode]
        }
        args += ["--fps", "4", "--audio", "--seconds", "3600"]
        // The app pushes frames from its ScreenCaptureKit stream over stdin
        // (4-byte length + JPEG): no `screencapture` subprocess per frame.
        args += ["--frames-stdin"]
        if let flags = privateFlags(privateApp: privateApp, privateBox: privateBox) {
            args += flags
        }
        return args
    }

    /// `--privacy-app` + `--privacy-box X0,Y0,X1,Y1` only for a valid pair:
    /// a non-empty bundle id and a box with four non-negative integers,
    /// X1 > X0 and Y1 > Y0 (the CLI's validation rules).
    public static func privateFlags(privateApp: String, privateBox: [Int]?) -> [String]? {
        let app = privateApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty, let box = privateBox, box.count == 4,
            box[0] >= 0, box[1] >= 0, box[2] > box[0], box[3] > box[1]
        else { return nil }
        let formatted = box.map(String.init).joined(separator: ",")
        return ["--privacy-app", app, "--privacy-box", formatted]
    }
}
