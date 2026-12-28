import Darwin
import Foundation

/// Low-level OS process metadata helpers usable by the HAL layer without depending on `Core/`.
package enum HALProcessUtility {
    /// Queries the POSIX parent PID (PPID) of `pid` using macOS `proc_pidinfo(PROC_PIDTBSDINFO)`.
    package static func liveParentPID(of pid: pid_t) -> pid_t? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
