// SPDX-License-Identifier: Apache-2.0
import Foundation
import HomespunCore

extension BackupStore {
    func discardLegacyChecks(origin: BackupAPI.Origin) throws {
        try mutateState { connection in
            _ = try connection.execute("DELETE FROM legacy_checks WHERE origin = ?", [.blob(try Self.encode(origin))])
        }
    }

    func discardLegacyChecks(exceptScope: String? = nil) throws {
        let needed = try readState { connection in
            if let exceptScope {
                return try !connection.rows("SELECT 1 FROM legacy_checks WHERE scope != ? LIMIT 1", [.text(exceptScope)]).isEmpty
            }
            return try !connection.rows("SELECT 1 FROM legacy_checks LIMIT 1").isEmpty
        }
        guard needed else { return }
        try mutateState { connection in
            if let exceptScope {
                _ = try connection.execute("DELETE FROM legacy_checks WHERE scope != ?", [.text(exceptScope)])
            } else {
                _ = try connection.execute("DELETE FROM legacy_checks")
            }
        }
    }

    func recordLegacyChecks(_ records: [LegacyCheck.Record], scope: String, namespace: String,
                            current: @MainActor @Sendable () -> Bool = { true },
                            authorized: @Sendable () -> Bool = { true }) async throws {
        guard await current() else { throw CancellationError() }
        try Task.checkCancellation()
        guard authorized() else { throw CancellationError() }
        try mutateState { connection in
            try Task.checkCancellation()
            guard authorized() else { throw CancellationError() }
            for record in records {
                let candidate = record.candidate
                guard record.scope == scope else { throw Failure.invalidReceipt }
                // A mapping may have been replaced or adopted while the lookup was in flight.
                if let compact = candidate.compact {
                    guard let row = try connection.rows("""
                        SELECT m.body FROM mappings m JOIN lineages l ON l.current_mapping = m.id
                        WHERE l.namespace = ? AND l.item = ?
                        """, [.text(namespace), .text(candidate.item)]).first else { continue }
                    let mapping = try Self.decode(SavedMapping.self, row.blob("body"))
                    guard mapping.origin == nil, mapping.entry.serverAssetID?.lowercased() == candidate.asset,
                          mapping.entry.originalBytes == candidate.bytes, mapping.entry.compactIdentifier == compact else { continue }
                } else {
                    guard let row = try connection.rows("SELECT body FROM legacy_backed_up WHERE namespace = ? AND original = ?",
                                                       [.text(namespace), .text(candidate.item)]).first else { continue }
                    let entry = try Self.decode(CompactLedger.BackedUp.self, row.blob("body"))
                    guard entry.origin == nil, entry.serverAssetID.lowercased() == candidate.asset,
                          entry.originalBytes == candidate.bytes else { continue }
                }
                try connection.execute("""
                    INSERT INTO legacy_checks(namespace,item,scope,origin,asset,verified,bytes,role,compact,checked_at)
                    VALUES(?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(namespace,item) DO UPDATE SET scope=excluded.scope,origin=excluded.origin,
                    asset=excluded.asset,verified=excluded.verified,bytes=excluded.bytes,role=excluded.role,
                    compact=excluded.compact,checked_at=excluded.checked_at
                    """, [.text(namespace), .text(candidate.item), .text(scope),
                           try record.origin.map { .blob(try Self.encode($0)) } ?? .null,
                           .text(candidate.asset), .integer(record.verified ? 1 : 0),
                           .integer(Int64(candidate.bytes)), .text(candidate.role.rawValue),
                           candidate.compact.map { .text($0) } ?? .null, .real(record.checkedAt.timeIntervalSinceReferenceDate)])
            }
        }
    }

    static func legacyChecks(namespace: String, _ connection: BackupDatabase.Connection,
                             decoder: JSONDecoder = JSONDecoder()) throws -> [String: LegacyCheck.Record] {
        var origins: [Data: BackupAPI.Origin] = [:]
        let records: [(String, LegacyCheck.Record)] = try connection.mapRows("""
            SELECT item,scope,origin,asset,verified,bytes,role,compact,checked_at FROM legacy_checks WHERE namespace = ?
            """, [.text(namespace)]) { row -> (String, LegacyCheck.Record)? in
            guard let role = ServerAPI.ResourceRole(rawValue: try row.text(6)),
                  case .real(let checkedAt) = row.values[8] else { return nil }
            let item = try row.text(0)
            let compact: String? = if case .text(let value) = row.values[7] { value } else { nil }
            let origin: BackupAPI.Origin?
            if case .blob(let data) = row.values[2] {
                if let cached = origins[data] { origin = cached }
                else {
                    let decoded = try decoder.decode(BackupAPI.Origin.self, from: data)
                    origins[data] = decoded
                    origin = decoded
                }
            } else { origin = nil }
            return (item, .init(candidate: .init(item: item, asset: try row.text(3),
                bytes: Int(try row.integer(5)), role: role, compact: compact), scope: try row.text(1),
                origin: origin,
                verified: try row.integer(4) == 1,
                checkedAt: Date(timeIntervalSinceReferenceDate: checkedAt)))
        }.compactMap { $0 }
        return Dictionary(records, uniquingKeysWith: { _, last in last })
    }
}
