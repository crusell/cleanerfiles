import Foundation

/// The program `cfm-askpass`, which `ssh` runs with a question as its argument (security.md section 5.6).
public enum AskpassTool {
    /// Prints the engine's answer. The result is the exit status: 1 when there is no answer.
    public static func run() -> Int32 {
        // The C strings, because Swift's would replace what is not UTF-8.
        guard let socketPath = getenv("CFM_ASKPASS_SOCKET"), let token = getenv("CFM_ASKPASS_TOKEN"),
            CommandLine.argc > 1, let text = CommandLine.unsafeArgv[1]
        else { return 1 }
        let prompt = AskpassPrompt(text: bytes(text), hint: getenv("SSH_ASKPASS_PROMPT").map(bytes))
        guard let answer = ask(prompt, socketPath: String(cString: socketPath), token: bytes(token)) else { return 1 }
        // One write: ssh reads the answer up to the newline.
        return (answer + [UInt8(ascii: "\n")]).withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            == answer.count + 1 ? 0 : 1
    }

    private static func ask(_ prompt: AskpassPrompt, socketPath: String, token: Data) -> Data? {
        // A shorter prompt could be taken for another question, so a long one is not cut but refused.
        let request = AskpassWire.request(token: token, prompt: prompt)
        guard request.count <= AskpassWire.longestRequest, let socket = AskpassSocket.make(),
            AskpassSocket.withAddress(socketPath, { connect(socket.descriptor, $0, $1) }) == 0,
            request.withUnsafeBytes(socket.send)
        else { return nil }
        return socket.receive(atMost: AskpassWire.longestReply)
    }

    private static func bytes(_ string: UnsafeMutablePointer<CChar>) -> Data {
        Data(bytes: string, count: strlen(string))
    }
}
