import Darwin
import Foundation

public enum ProcessUtil {
    public static func isAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    public static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    public static func name(of pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// Executable path of `pid` (`proc_pidpath`).
    public static func path(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// Command-line arguments (`argv`) of `pid` via `KERN_PROCARGS2`.
    public static func arguments(of pid: Int32) -> [String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buf.withUnsafeBytes { Int($0.load(as: Int32.self)) }
        guard argc > 0 else { return nil }
        var idx = MemoryLayout<Int32>.size
        // Skip exec_path and any trailing NUL alignment padding before argv[0].
        while idx < size && buf[idx] != 0 { idx += 1 }
        while idx < size && buf[idx] == 0 { idx += 1 }
        var out: [String] = []
        out.reserveCapacity(min(argc, 64))
        while idx < size && out.count < argc {
            let start = idx
            while idx < size && buf[idx] != 0 { idx += 1 }
            out.append(String(decoding: buf[start..<idx], as: UTF8.self))
            idx += 1
        }
        return out.isEmpty ? nil : out
    }

    public struct TCPSocket: Equatable, Sendable {
        public var state: Int32
        public var localPort: UInt16
        public var remotePort: UInt16
        public var isLocalBind: Bool
        public var isRemoteLoopback: Bool
    }

    /// All IPv4/IPv6 TCP sockets currently held by `pid` (pure `libproc`, no subprocess).
    public static func tcpSockets(of pid: Int32) -> [TCPSocket] {
        guard pid > 0 else { return [] }
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 8)
        let actual = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard actual > 0 else { return [] }
        let count = Int(actual) / stride
        var out: [TCPSocket] = []
        for i in 0..<count where fds[i].proc_fdtype == PROX_FDTYPE_SOCKET {
            var si = socket_fdinfo()
            let got = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &si, Int32(MemoryLayout<socket_fdinfo>.size))
            guard got == MemoryLayout<socket_fdinfo>.size else { continue }
            let fam = si.psi.soi_family
            guard (fam == AF_INET || fam == AF_INET6) && si.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = si.psi.soi_proto.pri_tcp
            let lport = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            let fport = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_fport))
            let isLocalBind: Bool
            let isRemoteLoopback: Bool
            if fam == AF_INET {
                let laddr = UInt32(bigEndian: tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr)
                let faddr = UInt32(bigEndian: tcp.tcpsi_ini.insi_faddr.ina_46.i46a_addr4.s_addr)
                isLocalBind = (laddr >> 24) == 127 || laddr == 0
                isRemoteLoopback = (faddr >> 24) == 127
            } else {
                isLocalBind = isIPv6LocalBind(tcp.tcpsi_ini.insi_laddr.ina_6)
                isRemoteLoopback = isIPv6Loopback(tcp.tcpsi_ini.insi_faddr.ina_6)
            }
            out.append(TCPSocket(state: tcp.tcpsi_state, localPort: lport, remotePort: fport,
                                 isLocalBind: isLocalBind, isRemoteLoopback: isRemoteLoopback))
        }
        return out
    }

    /// Sorted TCP ports on loopback/wildcard where `pid` is actively listening.
    public static func listeningLocalPorts(of pid: Int32) -> [UInt16] {
        let ports = Set(tcpSockets(of: pid).compactMap { s -> UInt16? in
            s.state == TSI_S_LISTEN && s.isLocalBind && s.localPort > 0 ? s.localPort : nil
        })
        return ports.sorted()
    }

    /// PIDs owned by the current user that hold an ESTABLISHED TCP connection to `serverPid`'s
    /// listening `ports` (used to pinpoint which browser currently has a local web UI tab open).
    public static func tcpPeerPids(connectedToServerPid serverPid: Int32, ports: Set<UInt16>) -> [Int32] {
        guard serverPid > 0, !ports.isEmpty else { return [] }
        let serverSocks = tcpSockets(of: serverPid).filter {
            $0.state == TSI_S_ESTABLISHED && ports.contains($0.localPort) && $0.remotePort > 0
        }
        let clientPorts = Set(serverSocks.map(\.remotePort))
        let serverPorts = Set(serverSocks.map(\.localPort))
        guard !clientPorts.isEmpty else { return [] }

        var matched: [Int32] = []
        var seen: Set<Int32> = []
        for pid in currentUserPids() where pid != serverPid {
            let socks = tcpSockets(of: pid)
            let connected = socks.contains {
                $0.state == TSI_S_ESTABLISHED && serverPorts.contains($0.remotePort) && clientPorts.contains($0.localPort)
            }
            if connected && seen.insert(pid).inserted {
                matched.append(pid)
            }
        }
        return matched
    }

    /// Finds a running `dsh web` server owned by the current user that is listening on a local TCP port.
    /// Fallback when `~/.dsh/yaakanban/runtime.json` is not yet written.
    public static func findListeningDshWeb() -> (pid: Int32, port: UInt16)? {
        for pid in currentUserPids() {
            guard let n = name(of: pid), n == "node" || n == "dsh" else { continue }
            guard let argv = arguments(of: pid), isDshWebCommand(argv) else { continue }
            if let port = listeningLocalPorts(of: pid).first {
                return (pid, port)
            }
        }
        return nil
    }

    static func isDshWebCommand(_ argv: [String]) -> Bool {
        let hasDsh = argv.contains { arg in
            let last = (arg as NSString).lastPathComponent
            return last == "dsh" || last == "dsh.mjs" || last == "dsh.js"
        }
        guard hasDsh else { return false }
        // Accept `dsh web ...` or `dsh --profile web ...`.
        return argv.contains("web")
    }

    private static func currentUserPids() -> [Int32] {
        let uid = getuid()
        let stride = MemoryLayout<pid_t>.stride
        let needed = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard needed > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(needed) / stride + 64)
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, &pids, Int32(pids.count * stride))
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / stride).filter { $0 > 0 }
    }

    private static func isIPv6Loopback(_ addr: in6_addr) -> Bool {
        var copy = addr
        return withUnsafeBytes(of: &copy) { b in
            guard b.count == 16 else { return false }
            let isV6Loop = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
            let isMappedV4Loop = b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xff && b[11] == 0xff && b[12] == 127
            return isV6Loop || isMappedV4Loop
        }
    }

    private static func isIPv6LocalBind(_ addr: in6_addr) -> Bool {
        var copy = addr
        let isUnspec = withUnsafeBytes(of: &copy) { b in b.count == 16 && b.allSatisfy { $0 == 0 } }
        return isUnspec || isIPv6Loopback(addr)
    }

    /// The controlling terminal of `pid` (`/dev/ttys003`), if it has one.
    public static func tty(of pid: Int32) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let dev = info.kp_eproc.e_tdev
        guard dev != -1, let name = devname(dev, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    /// Whether the terminal `tty` (`/dev/ttys003`) is back at its shell's prompt: the foreground
    /// process group is the session leader's own and that leader is a shell. False while any
    /// command runs in the foreground (an agent, tmux, ssh) or when the tty has no processes.
    public static func shellAtPrompt(tty: String) -> Bool {
        var st = stat()
        guard stat(tty, &st) == 0, (st.st_mode & S_IFMT) == S_IFCHR else { return false }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_TTY, Int32(bitPattern: UInt32(st.st_rdev))]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return false }
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 4)
        size = procs.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return false }
        return procs.prefix(size / MemoryLayout<kinfo_proc>.stride).contains { p in
            let pid = p.kp_proc.p_pid
            // A session leader's process group is its own pid.
            guard pid > 0, p.kp_eproc.e_pgid == pid, p.kp_eproc.e_tpgid == pid, (p.kp_eproc.e_flag & EPROC_SLEADER) != 0
            else { return false }
            return name(of: pid).map { shells.contains($0.hasPrefix("-") ? String($0.dropFirst()) : $0) } ?? false
        }
    }

    /// Parents of `pid`, nearest first, up to (not including) launchd.
    public static func ancestors(of pid: Int32, limit: Int = 16) -> [Int32] {
        var out: [Int32] = []
        var cur = pid
        while out.count < limit, let p = parent(of: cur), p > 1, p != cur {
            out.append(p)
            cur = p
        }
        return out
    }

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env"]

    /// The agent process that ran this hook: the first ancestor that is not a shell.
    public static func hookOwner(startingAt pid: Int32 = getppid()) -> Int32? {
        var cur = pid
        for _ in 0..<6 {
            guard let n = name(of: cur) else { return nil }
            if !shells.contains(n) { return cur }
            guard let p = parent(of: cur), p > 1 else { return nil }
            cur = p
        }
        return nil
    }
}

/// Single-quotes a string for POSIX sh.
public func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
