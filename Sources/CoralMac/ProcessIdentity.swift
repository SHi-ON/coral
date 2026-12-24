import CoralCore
import Darwin
import Foundation

/// How processes are looked up: start time, path and whether a pid is gone. The real table uses
/// sysctl and libproc; tests fake it.
public protocol ProcessTable: Sendable {
    /// The start time from `KERN_PROC_PID`, for equality. Nil when there is no such process.
    func identity(pid: Int32) -> ProcessIdentity?
    /// `ri_proc_start_abstime` in mach ticks, comparable with `mach_absolute_time()`. Nil when
    /// macOS does not give it, as for another user's process.
    func startAbstime(pid: Int32) -> UInt64?
    /// The executable path as the kernel reports it.
    func path(pid: Int32) -> String?
    /// True only when `kill(pid, 0)` says `ESRCH`; anything else, zombies included, is alive.
    func hasExited(pid: Int32) -> Bool
}

/// The system process table.
public struct SystemProcessTable: ProcessTable {
    public init() {}

    public func identity(pid: Int32) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
            size >= MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_starttime.tv_sec > 0
        else { return nil }
        return ProcessIdentity(
            pid: pid,
            startSeconds: UInt64(info.kp_proc.p_starttime.tv_sec),
            startMicroseconds: UInt64(info.kp_proc.p_starttime.tv_usec))
    }

    public func startAbstime(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var usage = rusage_info_v4()
        // `proc_pid_rusage` is imported as taking a pointer to a `rusage_info_t`, but the kernel
        // writes the struct at that address, so the struct's own storage is passed.
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            proc_pid_rusage(
                pid, RUSAGE_INFO_V4,
                UnsafeMutableRawPointer(pointer).bindMemory(to: rusage_info_t?.self, capacity: 1))
        }
        guard result == 0 else { return nil }
        return usage.ri_proc_start_abstime
    }

    public func path(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    public func hasExited(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }
}
