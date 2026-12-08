import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Solo consulta estado por el protocolo público de app-server. No inicia
/// turnos, no consume créditos y no lee ni copia los tokens del CLI.
struct CodexProvider: UsageProvider {
    let name = "Codex"
    let symbol = "chevron.left.forwardslash.chevron.right"

    func fetch() throws -> UsageSnapshot {
        guard let codex = Shell.find("codex") else {
            throw UsageError(message: "No encuentro el comando codex.",
                             fixTitle: "Instalar Codex en Terminal…",
                             fixCommand: "npm install -g @openai/codex")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: codex)
        process.arguments = ["app-server"]
        process.environment = Shell.environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw UsageError(message: "No se pudo iniciar codex app-server.") }

        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }

        func send(_ messages: [String]) throws {
            for message in messages {
                do { try input.fileHandleForWriting.write(contentsOf: Data((message + "\n").utf8)) }
                catch { throw UsageError(message: "Se cerró la conexión con Codex.") }
            }
        }

        var exchange = CodexAppServerExchange()
        try send([CodexAppServerExchange.initializeMessage])
        var buffer = Data()
        let reader = output.fileHandleForReading
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        // poll limita la espera incluso si otro proceso heredase stdout.
        while ProcessInfo.processInfo.systemUptime < deadline {
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remaining = max(1, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            let ready = poll(&descriptor, 1, Int32(min(remaining, 1000)))
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                throw UsageError(message: "Se interrumpió la consulta de Codex.")
            }
            var bytes = [UInt8](repeating: 0, count: 16_384)
            let count = bytes.withUnsafeMutableBytes { rawBuffer in
                read(reader.fileDescriptor, rawBuffer.baseAddress!, rawBuffer.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw UsageError(message: "No se pudo leer la respuesta de Codex.")
            }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 2 * 1024 * 1024 else {
                throw UsageError(message: "La respuesta de Codex supera el tamaño permitido.")
            }
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                switch try exchange.receive(line) {
                case .send(let messages): try send(messages)
                case .complete(let snapshot): return snapshot
                case .none: break
                }
            }
        }
        throw UsageError(message: "Codex no respondió a tiempo o cerró la conexión.")
    }
}
