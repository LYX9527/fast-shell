import CoreFoundation
import Foundation
import SwiftUI
import WorkbenchConnectors

struct APIAssertion: Codable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case statusEquals, headerEquals, headerContains, jsonEquals, jsonExists, elapsedAtMost

        fileprivate var title: LocalizedStringResource {
            switch self {
            case .statusEquals: "状态码等于"
            case .headerEquals: "响应头等于"
            case .headerContains: "响应头包含"
            case .jsonEquals: "JSON 路径等于"
            case .jsonExists: "JSON 路径存在"
            case .elapsedAtMost: "耗时不超过"
            }
        }

        fileprivate var isHeader: Bool { self == .headerEquals || self == .headerContains }
        fileprivate var isJSON: Bool { self == .jsonEquals || self == .jsonExists }
    }

    var kind: Kind = .statusEquals
    /// Header name or dot path. Not used for status and elapsed rules.
    var subject = ""
    /// Status code, header text, JSON value, or duration in milliseconds.
    var expected = "200"
}

struct APIExtraction: Codable, Equatable, Sendable {
    var path = ""
    var variable = ""
}

struct APIVerdict: Equatable, Sendable {
    let label: LocalizedStringResource
    let passed: Bool
}

/// Evaluates fixed operations on a response without running code or retaining response values in verdicts.
enum APIAssertions {
    static let maximumRules = 32 // Per assertion or extraction list.
    private static let maximumJSONBytes = 2 * 1024 * 1024
    private static let maximumExpectedBytes = 8 * 1024
    private static let maximumPathBytes = 512
    private static let maximumDepth = 24
    private static let maximumComparedNodes = 4096
    private static let maximumVariableBytes = 64
    private static let maximumValueBytes = 64 * 1024

    /// `elapsed` is in seconds; the rule's threshold is in milliseconds.
    static func evaluate(_ rules: [APIAssertion], status: Int, headers: [(String, String)],
                         body: Data, elapsed: Double) -> [APIVerdict] {
        guard rules.count <= maximumRules else {
            return [.init(label: "断言不能超过 \(maximumRules) 条", passed: false)]
        }
        let json = rules.contains(where: { $0.kind.isJSON }) ? parseJSON(body) : nil
        return rules.enumerated().map { index, rule in
            let label: LocalizedStringResource = "\(index + 1). \(rule.kind.title)"
            guard rule.kind == .jsonExists || rule.expected.utf8.count <= maximumExpectedBytes else {
                return .init(label: label, passed: false)
            }
            let passed: Bool
            switch rule.kind {
            case .statusEquals:
                let code = Int(rule.expected.trimmingCharacters(in: .whitespacesAndNewlines))
                passed = code.map { (100...599).contains($0) && status == $0 } ?? false
            case .headerEquals, .headerContains:
                passed = matchesHeader(rule, headers: headers)
            case .jsonEquals:
                passed = json.flatMap { resolve(rule.subject, in: $0) }
                    .map { matchesJSON($0, expected: rule.expected) } ?? false
            case .jsonExists:
                passed = json.flatMap { resolve(rule.subject, in: $0) } != nil
            case .elapsedAtMost:
                let milliseconds = Double(rule.expected.trimmingCharacters(in: .whitespacesAndNewlines))
                passed = milliseconds.map { $0.isFinite && $0 >= 0 && elapsed.isFinite && elapsed >= 0
                    && elapsed <= $0 / 1000 } ?? false
            }
            return .init(label: label, passed: passed)
        }
    }

    /// Missing paths, non-scalars and duplicate destinations fail the whole extraction.
    static func extract(_ rules: [APIExtraction], body: Data) throws -> [String: String] {
        guard !rules.isEmpty else { return [:] }
        guard rules.count <= maximumRules else { throw APIProblem(localized: "提取规则不能超过 \(maximumRules) 条") }
        guard body.count <= maximumJSONBytes else { throw APIProblem(localized: "响应正文过大，无法提取 JSON 变量") }
        guard let json = parseJSON(body) else { throw APIProblem(localized: "响应正文不是有效的 JSON，无法提取变量") }
        var result: [String: String] = [:]
        for (index, rule) in rules.enumerated() {
            guard isVariableName(rule.variable) else {
                throw APIProblem(localized: "提取规则 \(index + 1)：变量名无效")
            }
            guard result[rule.variable] == nil else { throw APIProblem(localized: "提取规则 \(index + 1)：变量名重复") }
            guard let value = resolve(rule.path, in: json) else {
                throw APIProblem(localized: "提取规则 \(index + 1)：JSON 路径无效或不存在")
            }
            guard let text = scalarText(value) else { throw APIProblem(localized: "提取规则 \(index + 1)：JSON 路径必须指向标量") }
            guard text.utf8.count <= maximumValueBytes else { throw APIProblem(localized: "提取规则 \(index + 1)：提取的值过长") }
            result[rule.variable] = text
        }
        return result
    }

    private static func matchesHeader(_ rule: APIAssertion, headers: [(String, String)]) -> Bool {
        guard rule.subject.utf8.count <= maximumPathBytes else { return false }
        let name = rule.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        return headers.contains { key, value in
            guard key.caseInsensitiveCompare(name) == .orderedSame else { return false }
            if rule.kind == .headerEquals { return value == rule.expected }
            return !rule.expected.isEmpty && value.contains(rule.expected)
        }
    }

    private static func parseJSON(_ data: Data) -> Any? {
        guard data.count <= maximumJSONBytes else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// Dot-separated dictionary keys and zero-based array indices; `$` denotes the whole document.
    private static func resolve(_ path: String, in root: Any) -> Any? {
        guard path.utf8.count <= maximumPathBytes else { return nil }
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "$" { return root }
        let keyPath = path.hasPrefix("$.") ? path.dropFirst(2) : path[...]
        let components = keyPath.split(separator: ".", maxSplits: maximumDepth, omittingEmptySubsequences: false)
        guard !components.isEmpty, components.count <= maximumDepth else { return nil }
        var value = root
        for component in components {
            guard !component.isEmpty else { return nil }
            if let object = value as? [String: Any], let child = object[String(component)] {
                value = child
            } else if let array = value as? [Any], component.utf8.allSatisfy({ (48...57).contains($0) }),
                      let index = Int(component), array.indices.contains(index) {
                value = array[index]
            } else {
                return nil
            }
        }
        return value
    }

    private static func matchesJSON(_ actual: Any, expected: String) -> Bool {
        // JSON literals keep their type; bare text is a convenience for ordinary JSON strings.
        let target = parseJSON(Data(expected.utf8)) ?? expected
        var nodes = maximumComparedNodes
        return jsonEqual(actual, target, depth: 0, nodes: &nodes)
    }

    private static func jsonEqual(_ actual: Any, _ expected: Any, depth: Int, nodes: inout Int) -> Bool {
        guard depth <= maximumDepth, nodes > 0 else { return false }
        nodes -= 1
        if actual is NSNull { return expected is NSNull }
        if let actual = actual as? String { return actual == (expected as? String) }
        if let actual = actual as? NSNumber, let expected = expected as? NSNumber {
            // Foundation's NSNumber equality alone considers true and 1 equal.
            return isBoolean(actual) == isBoolean(expected) && actual.compare(expected) == .orderedSame
        }
        if let actual = actual as? [Any], let expected = expected as? [Any] {
            guard actual.count == expected.count, actual.count <= nodes else { return false }
            for (left, right) in zip(actual, expected) {
                guard jsonEqual(left, right, depth: depth + 1, nodes: &nodes) else { return false }
            }
            return true
        }
        if let actual = actual as? [String: Any], let expected = expected as? [String: Any] {
            guard actual.count == expected.count, actual.count <= nodes else { return false }
            for (key, value) in actual {
                guard let other = expected[key], jsonEqual(value, other, depth: depth + 1, nodes: &nodes) else {
                    return false
                }
            }
            return true
        }
        return false
    }

    private static func isBoolean(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }

    private static func scalarText(_ value: Any) -> String? {
        if value is NSNull { return "null" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if isBoolean(number) { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        return nil
    }

    private static func isVariableName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard bytes.count <= maximumVariableBytes, let first = bytes.first, isNameStart(first) else { return false }
        return bytes.dropFirst().allSatisfy { isNameStart($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    private static func isNameStart(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
    }
}

struct APIRulesEditor: View {
    @APIViewLocalization private var localized
    @Binding var assertions: [APIAssertion]
    @Binding var extractions: [APIExtraction]
    @Binding var crossStackAssertions: [APICrossStackAssertion]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionHeader("响应断言", count: assertions.count) { assertions.append(.init()) }
            ForEach(assertions.indices.prefix(APIAssertions.maximumRules), id: \.self) { index in
                assertionRow($assertions[index]) { assertions.remove(at: index) }
            }
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            sectionHeader("提取运行变量", count: extractions.count) { extractions.append(.init()) }
            ForEach(extractions.indices.prefix(APIAssertions.maximumRules), id: \.self) { index in
                extractionRow($extractions[index]) { extractions.remove(at: index) }
            }
            if assertions.contains(where: { $0.kind.isJSON }) || !extractions.isEmpty {
                Text("用点分隔 JSON 键和从 0 开始的数组下标，例如 users.0.id。$ 表示整个正文。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            APICrossStackRulesSection(rules: $crossStackAssertions)
        }
    }

    private func sectionHeader(_ title: LocalizedStringResource, count: Int, add: @escaping @MainActor () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                .accessibilityAddTraits(.isHeader)
            if count > APIAssertions.maximumRules {
                Text("超出上限").font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
            }
            Spacer(minLength: 4)
            WorkbenchAction("添加", compact: true, action: add)
                .disabled(count >= APIAssertions.maximumRules)
                .accessibilityLabel("添加\(title)")
                .help("最多 \(APIAssertions.maximumRules) 条")
        }
    }

    private func assertionRow(_ rule: Binding<APIAssertion>, remove: @escaping @MainActor () -> Void) -> some View {
        let kind = rule.wrappedValue.kind
        let selection = Binding(get: { rule.wrappedValue.kind }, set: { selection in
            let previous = rule.wrappedValue
            let subject = previous.kind.isHeader && selection.isHeader || previous.kind.isJSON && selection.isJSON
                ? previous.subject : ""
            let expected = switch selection {
            case .statusEquals: "200"
            case .elapsedAtMost: "1000"
            case .headerEquals, .headerContains: previous.kind.isHeader ? previous.expected : ""
            case .jsonEquals, .jsonExists: previous.kind.isJSON ? previous.expected : ""
            }
            rule.wrappedValue = .init(kind: selection, subject: subject, expected: expected)
        })
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                kindPicker(selection).frame(width: 125)
                assertionFields(rule, kind: kind)
                removeAction("删除断言", remove: remove)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    kindPicker(selection)
                    removeAction("删除断言", remove: remove)
                }
                assertionFields(rule, kind: kind)
            }
        }
    }

    private func kindPicker(_ kind: Binding<APIAssertion.Kind>) -> some View {
        WorkbenchDropdown(localized("断言类型"), selection: kind, choices: APIAssertion.Kind.allCases.map { ($0, localized($0.title)) })
    }

    @ViewBuilder
    private func assertionFields(_ rule: Binding<APIAssertion>, kind: APIAssertion.Kind) -> some View {
        if kind.isHeader {
            WorkbenchField(label: localized("响应头名称"), text: rule.subject, placeholder: "Content-Type").frame(minWidth: 90)
        } else if kind.isJSON {
            WorkbenchField(label: localized("JSON 路径"), text: rule.subject, placeholder: "users.0.id").frame(minWidth: 90)
        }
        switch kind {
        case .statusEquals:
            WorkbenchField(label: localized("预期状态码"), text: rule.expected, placeholder: "200").frame(minWidth: 70)
        case .elapsedAtMost:
            HStack(spacing: 5) {
                WorkbenchField(label: localized("耗时上限 (ms)"), text: rule.expected, placeholder: "1000").frame(minWidth: 70)
                Text("ms").font(.system(size: 11)).foregroundStyle(PanelPalette.muted).accessibilityHidden(true)
            }
        case .headerEquals, .headerContains:
            WorkbenchField(label: localized("预期响应头值"), text: rule.expected, placeholder: "application/json").frame(minWidth: 100)
        case .jsonEquals:
            WorkbenchField(label: localized("预期 JSON 值"), text: rule.expected, placeholder: localized("预期值")).frame(minWidth: 80)
                .help("数字、布尔值、null 等按 JSON 类型比较。用双引号指定字符串，例如 \"true\"。")
        case .jsonExists: EmptyView()
        }
    }

    private func extractionRow(_ rule: Binding<APIExtraction>, remove: @escaping @MainActor () -> Void) -> some View {
        HStack(spacing: 6) {
            WorkbenchField(label: localized("JSON 路径"), text: rule.path, placeholder: "users.0.id")
            Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                .accessibilityHidden(true)
            WorkbenchField(label: localized("变量名"), text: rule.variable, placeholder: "userId")
                .help("JSON 字符串、数字、布尔值和 null 可以提取为文本。")
            removeAction("删除提取规则", remove: remove)
        }
    }

    private func removeAction(_ label: LocalizedStringResource, remove: @escaping @MainActor () -> Void) -> some View {
        WorkbenchAction("删除", compact: true, action: remove).accessibilityLabel(Text(label))
    }
}
