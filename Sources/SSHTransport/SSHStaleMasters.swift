import Diagnostics
import Foundation
import VFS

private let log = Log(.sshTransport)

/// A master ends with the engine that started it, unless another channel is still open (protocols.md section 3.2).
public enum SSHStaleMasters {
    /// Asks every ControlMaster with a control socket in the runtime directory of an earlier run to exit
    /// (`ssh -O exit`). It deletes nothing.
    public static func end(in runtimeDirectory: String) async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runtimeDirectory)) ?? []
        let sockets = names.filter { $0.hasPrefix(SSHRuntimePaths.controlPrefix) }
            .map { "\(runtimeDirectory)/\($0)" }
            .filter { path in
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                return attributes?[.type] as? FileAttributeType == .typeSocket
            }
        await withTaskGroup { group in
            for socket in sockets {
                group.addTask { await askToExit(socket, home: runtimeDirectory) }
            }
        }
    }

    /// A master that does not answer within 2 s is left alone.
    private static func askToExit(_ controlPath: String, home: String) async {
        do throws(VFSError) {
            let child = try ChildProcess(
                SSHInvocation.control("exit", controlPath: controlPath),
                environment: ["HOME": home, "PATH": "/usr/bin:/bin", "LC_ALL": "C"], input: .null, output: .null)
            let timer = Task {
                try await Task.sleep(for: .seconds(2))
                child.terminate()
            }
            defer { timer.cancel() }
            let exit = await child.waitForExit()
            if exit.status != 0 {
                log.warning("A control master of an earlier run did not exit: status \(.public(String(exit.status)))")
            }
        } catch {
            log.warning("Could not start ssh to end a control master of an earlier run")
        }
    }
}
