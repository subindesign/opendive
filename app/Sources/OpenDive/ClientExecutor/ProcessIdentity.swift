import Darwin
import Foundation

/// A process instance: pid plus kernel start time. A pid alone can be reused
/// by an unrelated app after the target exits; the start time cannot.
public struct ProcessIdentity: Hashable, Sendable {
    public var pid: Int32
    public var startSec: Int
    public var startUsec: Int

    public init(pid: Int32, startSec: Int, startUsec: Int) {
        self.pid = pid
        self.startSec = startSec
        self.startUsec = startUsec
    }

    /// Frames may be emitted only while the bound process is the one running
    /// under that pid. `current` is nil once the pid has exited.
    public static func stillBound(_ bound: ProcessIdentity, current: ProcessIdentity?) -> Bool {
        current == bound
    }

    /// The running process under `pid` (pid + kernel start time), or nil if
    /// no process has that pid.
    public static func of(_ pid: pid_t) -> ProcessIdentity? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let t = info.kp_proc.p_starttime
        return ProcessIdentity(pid: pid, startSec: Int(t.tv_sec), startUsec: Int(t.tv_usec))
    }
}
