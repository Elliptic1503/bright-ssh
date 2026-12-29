// ssh runs this helper whenever it wants to ask something, if the server has a saved password.
// It passes the question to the app, which decides. The helper never decides anything itself:
// unless the app hands over a password, it asks in the terminal pane, as ssh would have done.
import Darwin

func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) {
    var offset = 0
    while offset < bytes.count {
        let count = bytes[offset...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return }
        offset += count
    }
}

func readAll(_ descriptor: Int32, limit: Int) -> [UInt8] {
    var bytes: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 4096)
    while bytes.count < limit {
        let count = read(descriptor, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { break }
        bytes += buffer[..<count]
    }
    return bytes
}

/// The password, or nil if the app says to ask.
func askApp(_ prompt: String) -> [UInt8]? {
    guard let path = getenv("BRIGHT_SSH_ASKPASS_SOCKET") else { return nil }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    guard strlen(path) < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyMemory(from: UnsafeRawBufferPointer(start: path, count: strlen(path))) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return nil }
    writeAll(descriptor, Array(prompt.utf8))
    shutdown(descriptor, SHUT_WR)
    let answer = readAll(descriptor, limit: 4096)
    return answer.first == UInt8(ascii: "P") ? Array(answer.dropFirst()) : nil
}

/// Asks in the pane. Only ssh's own host key question shows what's typed.
func askInTerminal(_ prompt: String, echo: Bool) -> [UInt8]? {
    // A login in the background has nobody to ask, even if the app was started from a terminal.
    guard getenv("BRIGHT_SSH_ASKPASS_ONLY") == nil else { return nil }
    let terminal = open("/dev/tty", O_RDWR | O_CLOEXEC)
    guard terminal >= 0 else { return nil }
    defer { close(terminal) }
    var original = termios()
    guard tcgetattr(terminal, &original) == 0 else { return nil }
    var quiet = original
    if !echo { quiet.c_lflag &= ~tcflag_t(ECHO | ECHOE | ECHOK | ECHONL) }
    tcsetattr(terminal, TCSAFLUSH, &quiet)
    defer { tcsetattr(terminal, TCSAFLUSH, &original) }

    writeAll(terminal, Array(prompt.utf8))
    var line: [UInt8] = [], byte: UInt8 = 0
    while true {
        let count = read(terminal, &byte, 1)
        if count < 0, errno == EINTR { return nil }
        if count == 0, line.isEmpty { return nil }
        guard count == 1, byte != 10, byte != 13 else { break }
        if line.count < 1023 { line.append(byte) }
    }
    if !echo { writeAll(terminal, [13, 10]) }
    return line
}

// Leave the terminal as it was if someone presses Control-C at the prompt.
for number in [SIGINT, SIGTERM, SIGHUP] {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = { _ in }
    sigaction(number, &action, nil)
}
var noCoreFile = rlimit(rlim_cur: 0, rlim_max: 0)
setrlimit(RLIMIT_CORE, &noCoreFile)

let prompt = CommandLine.arguments.dropFirst().first ?? ""
let kind = getenv("SSH_ASKPASS_PROMPT").map { String(cString: $0) } ?? ""

switch kind {
case "none":
    // Only a notice, such as "touch your security key". ssh stops the helper when it's done.
    let terminal = open("/dev/tty", O_WRONLY)
    if terminal >= 0 { writeAll(terminal, Array(prompt.utf8) + [13, 10]) }
    pause()
    exit(0)
case "confirm":
    let answer = askInTerminal(prompt + " (yes/no) ", echo: true)
    exit(answer == Array("yes".utf8) ? 0 : 1)
default:
    let isHostKeyQuestion = prompt.hasPrefix("The authenticity of host ") || prompt.hasPrefix("Please type 'yes', 'no' or the fingerprint")
    guard let answer = askApp(prompt) ?? askInTerminal(prompt, echo: isHostKeyQuestion) else { exit(1) }
    writeAll(STDOUT_FILENO, answer + [10])
    exit(0)
}
