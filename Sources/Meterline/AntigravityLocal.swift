// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum AntigravityLocal {
    static let cliPaths = ["~/.local/bin/agy", "~/.gemini/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
    static let databasePaths = [
        "~/Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb",
        "~/Library/Application Support/Antigravity/User/globalStorage/state.vscdb"
    ]

    static func fetch(_ account: SourceAccount) async throws -> MonitorSnapshot {
        let files = FileManager.default
        let customPath = NSString(string: account.credentialPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
        if !customPath.isEmpty {
            if URL(fileURLWithPath: customPath).pathExtension.lowercased() == "vscdb" {
                return try await fetchIDE(account, path: customPath)
            }
            guard files.isExecutableFile(atPath: customPath) else {
                throw MonitorError.message(L("Choose the agy executable or the Antigravity IDE state.vscdb file"))
            }
            return try await fetchCLI(account, path: customPath)
        }

        let database = databasePaths.map { NSString(string: $0).expandingTildeInPath }.first(where: files.fileExists(atPath:))
        guard let executable = cliPaths.map({ NSString(string: $0).expandingTildeInPath }).first(where: files.isExecutableFile(atPath:)) else {
            return try await fetchIDE(account, path: database)
        }
        do {
            return try await fetchCLI(account, path: executable)
        } catch {
            try Task.checkCancellation()
            guard let database else { throw error }
            return try await fetchIDE(account, path: database)
        }
    }

    private static func fetchCLI(_ account: SourceAccount, path: String) async throws -> MonitorSnapshot {
        let output = try await MonitorCommand.output(executable: path, arguments: ["-p", "/usage"])
        var result = try ToolProviders.snapshot(account, metrics: cliMetrics(output))
        result.coverage = L("Model group quotas from the signed-in agy CLI")
        return result
    }

    static func cliMetrics(_ output: String) -> [MonitorMetric] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard columns.count == 4, !columns[0].isEmpty, columns[2].hasSuffix("%"),
                  let remaining = Int(columns[2].dropLast()), (0...100).contains(remaining) else { return nil }

            let duration: Int
            switch columns[1] {
            case "Five Hour Limit Remaining": duration = 300
            case "Weekly Limit Remaining": duration = 10_080
            default: return nil
            }
            // agy prints the Unix epoch when there is no reset time.
            let reset = JSONField.date(columns[3]).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
            let group = columns[0]
            return NativeMetrics.percent(id: "agy.\(group).\(duration)", title: group + " · " + DetailRowBuilder.windowTitle(duration),
                                         used: Decimal(100 - remaining), reset: reset, duration: duration)
        }
    }

    private static func fetchIDE(_ account: SourceAccount, path: String?) async throws -> MonitorSnapshot {
        try await Task.detached(priority: .utility) {
            guard let path, let record = try ReadOnlySQLite.text(path: path, key: "antigravityUnifiedStateSync.userStatus") else {
                throw MonitorError.message(L("Sign in to agy or open Antigravity IDE to sync its model quotas"))
            }
            var result = try ToolProviders.snapshot(account, metrics: ideMetrics(record))
            let modificationDates = [path, path + "-wal"].compactMap {
                try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            result.fetchedAt = modificationDates.max() ?? .distantPast
            result.coverage = L("Cached quotas from Antigravity IDE. They may be out of date.")
            return result
        }.value
    }

    static func ideMetrics(_ record: String) throws -> [MonitorMetric] {
        // The IDE's sync entry wraps a Base64 UserStatus message. Field 33 is its model config.
        guard let cache = Data(base64Encoded: record),
              let encodedStatus = try ProtoFields.decode(cache).message(1)?.message(2)?.data(1),
              let status = Data(base64Encoded: encodedStatus),
              let config = try ProtoFields.decode(status).message(33),
              let models = config.bytes[1] else { throw MonitorError.invalidResponse }

        return try models.compactMap { data in
            let model = try ProtoFields.decode(data)
            guard let label = model.data(1), let title = String(data: label, encoding: .utf8), !title.isEmpty,
                  let quota = try model.message(15), let bits = quota.fixed32[1] else { return nil }
            let fraction = Float(bitPattern: bits)
            guard (0...1).contains(fraction) else { return nil }
            let resetSeconds = try quota.message(2)?.numbers[1]
            let reset = resetSeconds.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
            let modelNumber = try model.message(2)?.numbers[1]
            let modelID = modelNumber.map { String($0) } ?? title
            let remaining = Int((Double(fraction) * 100).rounded())
            return NativeMetrics.percent(id: "ide.\(modelID)", title: title, used: Decimal(100 - remaining), reset: reset)
        }
    }
}
