import Foundation
import MachO
import SwiftUI
import UIKit

/// Launch-time tamper checks aimed at the decrypted-IPA pipeline
/// (`ipadecrypt`, `ipa-decrypter`, `bagbak`, `frida-ios-dump`, ...).
///
/// Those tools do two different things and need two different answers:
///
/// * Offline FairPlay decryption (ipadecrypt / ipa-decrypter) happens on a
///   computer with an account credential. Nothing inside the app can stop the
///   bytes from being decrypted; the only in-app countermeasure is to make the
///   *result* refuse to run: a repackaged App Store binary has
///   `LC_ENCRYPTION_INFO.cryptid == 0`, while a genuine App Store or TestFlight
///   binary on disk keeps `cryptid == 1`.
/// * On-device dumping (frida-ios-dump, bagbak, TrollStore installs) needs a
///   debugger or injected libraries, which the same scan catches.
///
/// The scan is advisory on purpose: only the strong signals (decrypted or
/// instrumented binary) disable the relay. Jailbreak artefacts are recorded but
/// never block, so a jailbroken customer with a genuine App Store build is not
/// locked out.
enum IntegrityGuard {

    struct Report {
        let decryptedBinary: Bool
        let debuggerAttached: Bool
        let injectedLibraries: [String]
        let jailbreakArtefacts: [String]

        var isTampered: Bool {
            decryptedBinary || debuggerAttached || !injectedLibraries.isEmpty
        }

        var summary: String {
            var parts: [String] = []
            if decryptedBinary { parts.append("decrypted-binary") }
            if debuggerAttached { parts.append("debugger") }
            if !injectedLibraries.isEmpty {
                parts.append("injected:" + injectedLibraries.joined(separator: ","))
            }
            if !jailbreakArtefacts.isEmpty {
                parts.append("jb:" + jailbreakArtefacts.joined(separator: ","))
            }
            return parts.isEmpty ? "clean" : parts.joined(separator: " ")
        }
    }

    static let report: Report = {
        let result = scan()
        if result.isTampered {
            NSLog("integrity: %@", result.summary)
        }
        return result
    }()

    /// Release builds refuse to talk to the relay when the binary is decrypted
    /// or instrumented. Debug builds stay usable for development and research.
    static var isBlocked: Bool {
        #if DEBUG
            return false
        #elseif targetEnvironment(simulator)
            return false
        #else
            // Lab escape hatch for signed research builds; a normal install
            // never has this variable set.
            if ProcessInfo.processInfo.environment["RM_ALLOW_RESEARCH_BUILD"]
                == "1" {
                return false
            }
            return report.isTampered
        #endif
    }

    /// Refuse debugger attachment at the kernel level. Attach-based dumpers
    /// (bagbak, frida-ios-dump, lldb, Cycript) then fail with EPERM instead of
    /// getting a task port. This does nothing against offline FairPlay
    /// decryptors, which never touch the running process.
    static func denyDebuggerAttach() {
        #if !DEBUG && !targetEnvironment(simulator)
            guard ProcessInfo.processInfo.environment[
                "RM_ALLOW_RESEARCH_BUILD"
            ] != "1" else { return }
            // The SDK does not surface <sys/ptrace.h> to Swift on iOS, so bind
            // the public C symbol directly. PT_DENY_ATTACH == 31.
            _ = rmd_ptrace(31, 0, nil, nil)
        #endif
    }

    // MARK: - Scan

    private static func scan() -> Report {
        #if targetEnvironment(simulator)
            return Report(
                decryptedBinary: false, debuggerAttached: false,
                injectedLibraries: [], jailbreakArtefacts: []
            )
        #else
            return Report(
                decryptedBinary: isBinaryDecrypted(),
                debuggerAttached: isDebuggerAttached(),
                injectedLibraries: injectedImages(),
                jailbreakArtefacts: jailbreakArtefacts()
            )
        #endif
    }

    /// `cryptid` from the executable on disk. Genuine App Store and TestFlight
    /// installs are FairPlay-encrypted (1). A decrypted, repackaged IPA is 0.
    private static func isBinaryDecrypted() -> Bool {
        guard let cryptid = readCryptid() else { return false }
        return cryptid == 0
    }

    private static func readCryptid() -> UInt32? {
        guard let path = Bundle.main.executablePath,
              let handle = FileHandle(forReadingAtPath: path) else {
            return nil
        }
        defer { try? handle.close() }

        // mach_header / mach_header_64
        guard let header = try? handle.read(upToCount: 32),
              header.count == 32 else { return nil }
        let magic = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let is64 = magic == MH_MAGIC_64 || magic == MH_CIGAM_64
        guard is64 else { return nil }
        let ncmds: UInt32 = header.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
        }
        let sizeofcmds: UInt32 = header.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
        }
        guard ncmds > 0, ncmds < 20_000, sizeofcmds > 0,
              sizeofcmds < 8 * 1024 * 1024 else { return nil }

        guard let commands = try? handle.read(upToCount: Int(sizeofcmds)),
              commands.count == Int(sizeofcmds) else { return nil }

        var offset = 0
        for _ in 0..<Int(ncmds) {
            guard offset + 8 <= commands.count else { break }
            let cmd: UInt32 = commands.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            }
            let size: UInt32 = commands.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
            }
            guard size >= 8, offset + Int(size) <= commands.count else {
                break
            }
            // LC_ENCRYPTION_INFO_64 / LC_ENCRYPTION_INFO: cryptid is at +12.
            if cmd == 0x2C || cmd == 0x21, offset + 16 <= commands.count {
                return commands.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self)
                }
            }
            offset += Int(size)
        }
        return nil
    }

    /// P_TRACED on our own process. Covers lldb, frida-server attaches and the
    /// on-device half of the dumpers.
    private static func isDebuggerAttached() -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = mib.withUnsafeMutableBufferPointer { pointer in
            sysctl(pointer.baseAddress, 4, &info, &size, nil, 0)
        }
        guard result == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    private static let injectionTokens = [
        "frida", "cycript", "substrate", "ellekit", "libhooker",
        "sslkillswitch", "reveal", "flexloader", "tweakinjector",
    ]

    private static func injectedImages() -> [String] {
        if let dyld = ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"],
           !dyld.isEmpty {
            return ["DYLD_INSERT_LIBRARIES"]
        }
        var found: [String] = []
        for index in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(index) else { continue }
            let lower = String(cString: name).lowercased()
            if injectionTokens.contains(where: { lower.contains($0) }) {
                found.append((lower as NSString).lastPathComponent)
            }
        }
        return found
    }

    private static let jailbreakPaths = [
        "/var/jb", "/Applications/Cydia.app", "/Applications/Sileo.app",
        "/Applications/Zebra.app", "/usr/sbin/sshd", "/etc/apt",
        "/var/lib/dpkg/status", "/usr/lib/libhooker.dylib",
        "/usr/lib/libsubstrate.dylib", "/usr/bin/frida-server",
        "/var/run/frida-server",
    ]

    private static func jailbreakArtefacts() -> [String] {
        jailbreakPaths.filter { FileManager.default.fileExists(atPath: $0) }
    }
}

/// Shown instead of the app when a Release build detects a decrypted or
/// instrumented binary. No bypass, no network: a repackaged IPA is inert.
struct IntegrityBlockedView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.shield")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(RM.error)
            Text("このビルドは使用できません")
                .font(.headline)
            Text("アプリが改変されているか、App Store 以外からインストールされています。App Store からインストールし直してください。")
                .font(.footnote)
                .foregroundStyle(RM.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RM.background)
    }
}


#if !DEBUG && !targetEnvironment(simulator)
/// `int ptrace(int request, pid_t pid, caddr_t addr, int data);`
@_silgen_name("ptrace")
private func rmd_ptrace(
    _ request: CInt,
    _ pid: Int32,
    _ addr: UnsafeMutableRawPointer?,
    _ data: UnsafeMutableRawPointer?
) -> CInt
#endif
