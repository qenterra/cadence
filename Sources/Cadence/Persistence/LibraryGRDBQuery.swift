import Foundation
import GRDB
#if canImport(SwiftData)
    import SwiftData
#endif

/// Translates the catalog's scalar predicates to SQLite. SwiftData can still
/// evaluate expressions involving the model graph using the saved snapshots.
struct LibraryGRDBQuery {
    /// SwiftData drops the redundant type hint when a persistent identifier decodes.
    /// Our store generates only UUID primary keys. Preserve the store, entity and
    /// full primary key; ignore only the optional serialization hint.
    static func identifierKey(_ sqlExpression: String) -> String {
        "json_remove(CAST(\(sqlExpression) AS TEXT), '$.implementation.typedPrimaryKey')"
    }

    enum TranslationError: Error {
        case unsupportedExpression
    }

    struct Fragment {
        let sql: String
        var arguments: StatementArguments = []

        func combined(with other: Self, using operation: String) -> Self {
            Self(sql: "(\(sql) \(operation) \(other.sql))", arguments: arguments + other.arguments)
        }
    }

    let fields: [AnyKeyPath: String]
    var relationships: [AnyKeyPath: String] = [:]
    var tableAlias: String?

    func condition(_ predicate: Predicate<some Any>) throws -> Fragment {
        try expression(predicate.expression)
    }

    func order(_ descriptors: [SortDescriptor<some Any>]) throws -> String {
        try descriptors.map { descriptor in
            guard let keyPath = descriptor.keyPath, let field = fields[keyPath] else {
                throw TranslationError.unsupportedExpression
            }
            return column(field) + (descriptor.order == .forward ? " ASC" : " DESC")
        }.joined(separator: ", ")
    }

    fileprivate func expression(_ value: Any) throws -> Fragment {
        guard let value = value as? any LibrarySQLExpression else {
            throw TranslationError.unsupportedExpression
        }
        return try value.translate(in: self)
    }

    func column(_ field: String) -> String {
        // Field names come from declared model key paths.
        let payload = tableAlias.map { $0 + ".payload" } ?? "payload"
        return Self.column(field, in: payload)
    }

    static func column(_ field: String, in payload: String = "payload") -> String {
        #if canImport(SwiftData)
            let key = DataStoreSnapshotCodingKey.modeledProperty(field).stringValue
        #else
            let key = field
        #endif
        return "json_extract(\(payload), '$.\"\(key)\"')"
    }
}

private protocol LibrarySQLExpression {
    func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment
}

private extension LibraryGRDBQuery {
    static func scalar(_ value: Any) throws -> (any DatabaseValueConvertible)? {
        if let optional = value as? any LibrarySQLOptional {
            return try optional.unwrappedValue.flatMap(scalar)
        }
        return switch value {
        case let value as UUID: value.uuidString
        case let value as Date: value.timeIntervalSinceReferenceDate
        case let value as Data: value.base64EncodedString()
        case let value as any DatabaseValueConvertible: value
        default: throw TranslationError.unsupportedExpression
        }
    }
}

private protocol LibrarySQLOptional {
    var unwrappedValue: Any? { get }
}

extension Optional: LibrarySQLOptional {
    fileprivate var unwrappedValue: Any? {
        map { $0 as Any }
    }
}

private protocol LibrarySQLLiteral {
    var literalValue: Any { get }
}

extension PredicateExpressions.Value: LibrarySQLExpression, LibrarySQLLiteral {
    fileprivate var literalValue: Any {
        value
    }

    fileprivate func translate(in _: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        try .init(sql: "?", arguments: StatementArguments([LibraryGRDBQuery.scalar(value)]))
    }
}

extension PredicateExpressions.KeyPath: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        guard root is PredicateExpressions.Variable<Root.Output>, let field = query.fields[keyPath] else {
            throw LibraryGRDBQuery.TranslationError.unsupportedExpression
        }
        return .init(sql: query.column(field))
    }
}

private protocol LibraryRelationshipPath {
    var relationshipKeyPath: AnyKeyPath { get }
}

extension PredicateExpressions.KeyPath: LibraryRelationshipPath {
    fileprivate var relationshipKeyPath: AnyKeyPath {
        keyPath
    }
}

extension PredicateExpressions.OptionalFlatMap: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        guard query.tableAlias == nil, let path = wrapped as? any LibraryRelationshipPath,
              let entity = query.relationships[path.relationshipKeyPath] else {
            throw LibraryGRDBQuery.TranslationError.unsupportedExpression
        }
        let foreignKey = try LibraryGRDBQuery(fields: query.fields, tableAlias: "cadence_records").expression(wrapped)
        let attribute = try LibraryGRDBQuery(fields: query.fields, tableAlias: "related").expression(transform)
        let storedKey = LibraryGRDBQuery.identifierKey("related.identifier")
        let referenceKey = LibraryGRDBQuery.identifierKey(foreignKey.sql)
        let sql = """
        (SELECT \(attribute.sql) FROM cadence_records AS related
         WHERE related.entity = ? AND \(storedKey) = \(referenceKey))
        """
        return .init(sql: sql, arguments: attribute.arguments + [entity] + foreignKey.arguments)
    }
}

extension PredicateExpressions.Equal: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        try query.expression(lhs).combined(with: query.expression(rhs), using: "IS")
    }
}

extension PredicateExpressions.NotEqual: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        try query.expression(lhs).combined(with: query.expression(rhs), using: "IS NOT")
    }
}

extension PredicateExpressions.Comparison: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        let symbol = switch op {
        case .lessThan: "<"
        case .lessThanOrEqual: "<="
        case .greaterThan: ">"
        case .greaterThanOrEqual: ">="
        @unknown default: throw LibraryGRDBQuery.TranslationError.unsupportedExpression
        }
        return try query.expression(lhs).combined(with: query.expression(rhs), using: symbol)
    }
}

extension PredicateExpressions.Conjunction: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        try query.expression(lhs).combined(with: query.expression(rhs), using: "AND")
    }
}

extension PredicateExpressions.Disjunction: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        try query.expression(lhs).combined(with: query.expression(rhs), using: "OR")
    }
}

extension PredicateExpressions.Negation: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        let value = try query.expression(wrapped)
        return .init(sql: "(NOT \(value.sql))", arguments: value.arguments)
    }
}

extension PredicateExpressions.NilLiteral: LibrarySQLExpression {
    fileprivate func translate(in _: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        .init(sql: "NULL")
    }
}

extension PredicateExpressions.NilCoalesce: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        let value = try query.expression(lhs)
        let fallback = try query.expression(rhs)
        return .init(sql: "coalesce(\(value.sql), \(fallback.sql))", arguments: value.arguments + fallback.arguments)
    }
}

extension PredicateExpressions.CollectionContainsCollection: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        let value = try query.expression(base)
        let needle = try query.expression(other)
        return .init(sql: "(instr(\(value.sql), \(needle.sql)) > 0)", arguments: value.arguments + needle.arguments)
    }
}

extension PredicateExpressions.SequenceStartsWith: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        let value = try query.expression(base)
        let needle = try query.expression(prefix)
        return .init(sql: "(instr(\(value.sql), \(needle.sql)) = 1)", arguments: value.arguments + needle.arguments)
    }
}

extension PredicateExpressions.SequenceContains: LibrarySQLExpression {
    fileprivate func translate(in query: LibraryGRDBQuery) throws -> LibraryGRDBQuery.Fragment {
        guard let literal = sequence as? any LibrarySQLLiteral, let values = literal.literalValue as? [Any] else {
            throw LibraryGRDBQuery.TranslationError.unsupportedExpression
        }
        let target = try query.expression(element)
        let scalars = try values.map { try LibraryGRDBQuery.scalar($0)?.databaseValue }
        let json = try JSONSerialization.data(withJSONObject: scalars.map { scalar in
            switch scalar?.storage {
            case let .string(value): value as Any
            case let .int64(value): value as Any
            case let .double(value): value as Any
            default: NSNull() as Any
            }
        })
        guard let encoded = String(bytes: json, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return .init(
            sql: "(\(target.sql) IN (SELECT value FROM json_each(?)))",
            arguments: target.arguments + [encoded]
        )
    }
}
