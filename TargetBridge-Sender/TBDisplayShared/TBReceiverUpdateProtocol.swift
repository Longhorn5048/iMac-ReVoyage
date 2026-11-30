import CryptoKit
import Foundation

/// Sender half of the update trial. While the iMac reports a picture, the
/// Sender rewrites a heartbeat file holding that iMac's address. The Sender
/// installer reads it to decide whether to run a trial, where to reconnect,
/// and whether the new Sender got the picture back.
enum TBSenderUpdateTrial {
    static var supportDirectory: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true))
            .appendingPathComponent("TargetBridge", isDirectory: true)
    }
    static var heartbeatURL: URL { supportDirectory.appendingPathComponent("picture-heartbeat") }

    /// File content: "<iMac address> <1-based session number>".
    static func notePicture(receiver: String, session: Int, at url: URL = heartbeatURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("\(receiver) \(session)".utf8).write(to: url, options: .atomic)
    }

    /// Unpacks the distribution ZIP and starts its Sender installer, which
    /// quits this app, installs the new one and watches the trial.
    /// `trialTarget` ("<address> <session>") pins the trial to the iMac that was
    /// just updated instead of whichever session wrote the heartbeat last.
    static func launchInstaller(package: URL, trialTarget: String? = nil) throws {
        let files = FileManager.default
        let updates = supportDirectory.appendingPathComponent("Updates", isDirectory: true)
        try? files.removeItem(at: updates)
        let work = updates.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", package.path, work.path]
        try unpack.run()
        unpack.waitUntilExit()
        let sender = work.appendingPathComponent("Sender", isDirectory: true)
        let script = sender.appendingPathComponent("安装 Sender.command")
        guard unpack.terminationStatus == 0, files.isReadableFile(atPath: script.path),
              files.fileExists(atPath: sender.appendingPathComponent("iMac ReVoyage Sender.app").path) else {
            throw TBReceiverUpdateProtocol.Failure.invalidPackage
        }
        let logs = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs", isDirectory: true)
        try? files.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logs.appendingPathComponent("iMac ReVoyage Sender-install.log")
        files.createFile(atPath: log.path, contents: nil)
        let installer = Process()
        installer.executableURL = URL(fileURLWithPath: "/bin/zsh")
        installer.arguments = [script.path]
        installer.standardInput = FileHandle.nullDevice
        if let trialTarget {
            var environment = ProcessInfo.processInfo.environment
            environment["REVOYAGE_SENDER_TRIAL_TARGET"] = trialTarget
            installer.environment = environment
        }
        if let output = FileHandle(forWritingAtPath: log.path) {
            installer.standardOutput = output
            installer.standardError = output
        }
        try installer.run()
    }
}

enum TBReceiverUpdateProtocol {
    static let port: UInt16 = 54324
    static let maximumPackageBytes = 96 * 1024 * 1024
    enum Failure: Error { case invalidPackage, invalidResponse, unavailable, transferFailed, resultUnknown }

    struct Package: Sendable {
        let url: URL
        let size: Int
        let sha256: String
        static func prepare(_ url: URL) throws -> Package {
            // URL resource values may cache an earlier size if the file changed.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard url.pathExtension.lowercased() == "zip", attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue, size > 0,
                  size <= maximumPackageBytes else { throw Failure.invalidPackage }
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var hash = SHA256()
            var read = 0
            while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                read += data.count
                guard read <= size else { throw Failure.invalidPackage }
                hash.update(data: data)
            }
            guard read == size else { throw Failure.invalidPackage }
            return Package(url: url, size: size, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
        }
        /// `trial`: this Sender was showing a picture on that iMac, so the iMac
        /// keeps the new version only if the picture comes back.
        func header(host: String, requestID: UUID, trial: Bool = false) -> Data {
            Data("POST /update HTTP/1.1\r\nHost: \(host)\r\nContent-Length: \(size)\r\nX-ReVoyage-SHA256: \(sha256)\r\nX-ReVoyage-Request-ID: \(requestID.uuidString)\r\n\(trial ? "X-ReVoyage-Trial: 1\r\n" : "")Connection: close\r\n\r\n".utf8)
        }
    }

    struct Status: Decodable, Sendable, Equatable {
        let `protocol`: Int
        let phase: String
        let requestID: String?
        let progress: Double
        let error: String
        let receiverBuild: String?
        let receiverID: String?
        var isValid: Bool {
            self.protocol == 1 && ["idle", "receiving", "validating", "installing", "verifying", "completed", "failed"].contains(phase)
                && progress.isFinite && (0...1).contains(progress)
                && (phase == "idle" || requestID.flatMap(UUID.init(uuidString:)) != nil)
        }
        func matches(requestID: String) -> Bool {
            isValid && self.requestID?.lowercased() == requestID.lowercased()
        }
    }

    struct ResponseDecoder {
        private var buffer = Data()
        mutating func receive(_ data: Data) throws -> (code: Int, body: Data)? {
            buffer.append(data)
            guard buffer.count <= 32 * 1024 else { throw Failure.invalidResponse }
            guard let split = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                guard buffer.count <= 8192 else { throw Failure.invalidResponse }
                return nil
            }
            guard split.lowerBound <= 8192, let header = String(data: buffer[..<split.lowerBound], encoding: .ascii) else { throw Failure.invalidResponse }
            let lines = header.components(separatedBy: "\r\n")
            let status = lines[0].split(separator: " ")
            guard status.count >= 2, status[0] == "HTTP/1.1", let code = Int(status[1]) else { throw Failure.invalidResponse }
            var fields: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { throw Failure.invalidResponse }
                let key = line[..<colon].lowercased()
                guard fields[key] == nil else { throw Failure.invalidResponse }
                fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard fields["transfer-encoding"] == nil, let value = fields["content-length"],
                  !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let length = Int(value), (0...16384).contains(length) else { throw Failure.invalidResponse }
            let start = split.upperBound
            guard buffer.count >= start + length else { return nil }
            guard buffer.count == start + length else { throw Failure.invalidResponse }
            return (code, buffer.subdata(in: start..<(start + length)))
        }
    }
}
