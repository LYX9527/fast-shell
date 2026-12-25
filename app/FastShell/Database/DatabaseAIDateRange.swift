import Foundation

/// A model-selected range over a verified date/time column. No user-text matching or model SQL.
struct DatabaseAIDateRange: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable { case rolling, calendar, absolute }
    enum Unit: String, Decodable, Sendable { case minute, hour, day, week, month, quarter, year
        var isSubday: Bool { self == .minute || self == .hour }
    }

    let kind: Kind
    let unit: Unit?
    let count: Int?
    let offset: Int?
    let from: String?
    let until: String?

    func predicate(_ column: String, type: String?, dialect: DatabaseSQLDialect) throws -> String {
        guard dialect != .sqlite, let type, ["date", "datetime", "timestamp", "timestamptz"].contains(type) else {
            throw DatabaseAIRejection.dateFilter
        }
        let bounds: (String, String)
        switch kind {
        case .rolling:
            guard let unit, let count, (1...9_999).contains(count), offset == nil, from == nil, until == nil,
                  !(unit.isSubday && type == "date") else { throw DatabaseAIRejection.dateFilter }
            let anchor = unit.isSubday ? "CURRENT_TIMESTAMP" : "CURRENT_DATE"
            bounds = (Self.shift(anchor, by: -count, unit: unit, dialect: dialect),
                      unit.isSubday ? anchor : Self.shift(anchor, by: 1, unit: .day, dialect: dialect))
        case .calendar:
            guard let unit, !unit.isSubday, let offset, (-999...999).contains(offset), count == nil,
                  from == nil, until == nil else { throw DatabaseAIRejection.dateFilter }
            let period = Self.periodStart(unit, dialect: dialect)
            bounds = (Self.shift(period, by: offset, unit: unit, dialect: dialect),
                      Self.shift(period, by: offset + 1, unit: unit, dialect: dialect))
        case .absolute:
            guard let from, let until, unit == nil, count == nil, offset == nil,
                  Self.isISODate(from), Self.isISODate(until), from < until else { throw DatabaseAIRejection.dateFilter }
            bounds = ("DATE '\(from)'", "DATE '\(until)'")
        }
        return "(\(column) >= \(bounds.0) AND \(column) < \(bounds.1))"
    }

    private static func shift(_ expression: String, by amount: Int, unit: Unit, dialect: DatabaseSQLDialect) -> String {
        if amount == 0 { return expression }
        let effectiveUnit = unit == .quarter ? Unit.month : unit
        let magnitude = abs(amount) * (unit == .quarter ? 3 : 1)
        let signed = (amount > 0 ? 1 : -1) * magnitude
        switch dialect {
        case .sqlServer:
            return "DATEADD(\(effectiveUnit.rawValue), \(signed), \(expression))"
        case .oracle, .dm:
            if effectiveUnit == .month {
                return "ADD_MONTHS(\(expression), \(signed))"
            } else if effectiveUnit == .year {
                return "ADD_MONTHS(\(expression), \(signed * 12))"
            } else if effectiveUnit == .week {
                return "(\(expression) \(amount > 0 ? "+" : "-") \(magnitude * 7))"
            } else {
                return "(\(expression) \(amount > 0 ? "+" : "-") INTERVAL '\(magnitude)' \(effectiveUnit.rawValue.uppercased()))"
            }
        default:
            let interval = dialect.usesMySQLSyntax
                ? "INTERVAL \(magnitude) \(effectiveUnit.rawValue.uppercased())"
                : "INTERVAL '\(magnitude) \(effectiveUnit.rawValue)'"
            return "\(expression) \(amount > 0 ? "+" : "-") \(interval)"
        }
    }

    private static func periodStart(_ unit: Unit, dialect: DatabaseSQLDialect) -> String {
        switch dialect {
        case .sqlServer:
            return "DATETRUNC(\(unit.rawValue), CAST(GETDATE() AS date))"
        case .oracle, .dm:
            let fmt: String = switch unit {
            case .week: "IW"
            case .month: "MM"
            case .quarter: "Q"
            case .year: "YYYY"
            default: "DD"
            }
            return "TRUNC(CURRENT_DATE, '\(fmt)')"
        case .clickHouse:
            return "date_trunc('\(unit.rawValue)', today())"
        default:
            if !dialect.usesMySQLSyntax { return "DATE_TRUNC('\(unit.rawValue)', CAST(CURRENT_DATE AS timestamp))" }
            let month = "DATE_SUB(CURRENT_DATE, INTERVAL (DAYOFMONTH(CURRENT_DATE) - 1) DAY)"
            switch unit {
            case .week: return "DATE_SUB(CURRENT_DATE, INTERVAL WEEKDAY(CURRENT_DATE) DAY)"
            case .month: return month
            case .quarter: return "DATE_SUB(\(month), INTERVAL MOD(MONTH(CURRENT_DATE) - 1, 3) MONTH)"
            case .year: return "MAKEDATE(YEAR(CURRENT_DATE), 1)"
            default: return "CURRENT_DATE"
            }
        }
    }

    private static func isISODate(_ value: String) -> Bool {
        guard let match = value.wholeMatch(of: #/([0-9]{4})-([0-9]{2})-([0-9]{2})/#),
              let year = Int(match.1), (1000...9999).contains(year), let month = Int(match.2), let day = Int(match.3) else { return false }
        return DateComponents(year: year, month: month, day: day).isValidDate(in: Calendar(identifier: .gregorian))
    }
}
