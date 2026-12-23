import Darwin
import Foundation

/// What the tests of real child processes ask the system about a process: who is in its
/// group, who its parent is, and which files it has open. Read through `libproc`, which
/// answers for the user's own processes, so no test starts `ps` or `lsof`.

/// One open file of a process.
enum OpenFile: Hashable, Sendable {
    /// A pipe, named by the kernel's own handle for it: the same at both ends' holders.
    case pipe(UInt64)
    /// A file, by path.
    case file(String)
    case other
}

/// The processes in this process group, in no order. Empty when the group has gone.
func processGroupMembers(_ group: pid_t) -> [pid_t] {
    var identifiers = [pid_t](repeating: 0, count: 512)
    let count = proc_listpgrppids(group, &identifiers, Int32(identifiers.count * MemoryLayout<pid_t>.size))
    return identifiers.prefix(Int(max(count, 0))).filter { $0 > 0 }
}

/// The process's parent, or `nil` when the process has gone.
func parentProcess(of identifier: pid_t) -> pid_t? {
    var information = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(identifier, PROC_PIDTBSDINFO, 0, &information, size) == size else { return nil }
    return pid_t(information.pbi_ppid)
}

/// Every file the process has open, by descriptor. Empty when the process has gone.
func openFiles(of identifier: pid_t) -> [Int32: OpenFile] {
    let stride = MemoryLayout<proc_fdinfo>.stride
    // Room for more than it has, in case it opens one between asking how many and asking which.
    var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
    let used = proc_pidinfo(identifier, PROC_PIDLISTFDS, 0, &entries, Int32(entries.count * stride))
    var files: [Int32: OpenFile] = [:]
    for entry in entries.prefix(Int(max(used, 0)) / stride) {
        switch Int32(entry.proc_fdtype) {
        case PROX_FDTYPE_PIPE:
            var pipe = pipe_fdinfo()
            let size = Int32(MemoryLayout<pipe_fdinfo>.size)
            let read = proc_pidfdinfo(identifier, entry.proc_fd, PROC_PIDFDPIPEINFO, &pipe, size)
            files[entry.proc_fd] = read == size ? .pipe(pipe.pipeinfo.pipe_handle) : .other
        case PROX_FDTYPE_VNODE:
            var vnode = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            let read = proc_pidfdinfo(identifier, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size)
            let path = withUnsafeBytes(of: &vnode.pvip.vip_path) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            files[entry.proc_fd] = read == size ? .file(path) : .other
        default:
            files[entry.proc_fd] = .other
        }
    }
    return files
}
