import AppKit
import SwiftUI
import WorkbenchUI

@MainActor
struct APICodeGeneratorSheet: View {
    @APIViewLocalization private var localized
    @Environment(\.dismiss) private var dismiss

    enum Language: String, CaseIterable, Identifiable {
        case go, python, typescript, rust, java, curl

        var id: String { rawValue }

        var title: String {
            switch self {
            case .go: "Go net/http"
            case .python: "Python requests"
            case .typescript: "TypeScript fetch"
            case .rust: "Rust reqwest"
            case .java: "Java HttpClient"
            case .curl: "cURL"
            }
        }

        var fileExtension: String {
            switch self {
            case .go: "go"
            case .python: "py"
            case .typescript: "ts"
            case .rust: "rs"
            case .java: "java"
            case .curl: "sh"
            }
        }
    }

    let request: APIRequest
    let inheritedAuth: APIAuth?
    let environmentVariables: [String: String]

    @State private var selectedLanguage: Language = .go
    @State private var includeRawHeaders = false
    @State private var copied = false

    private var generatedCode: String {
        APIMultiLanguageCodeGen.generate(
            request: request,
            inheritedAuth: inheritedAuth,
            variables: environmentVariables,
            language: selectedLanguage,
            preserveSensitiveHeaders: includeRawHeaders
        )
    }

    var body: some View {
        APISheetFrame(
            title: "多语言客户端代码生成",
            note: "根据当前 HTTP 请求的方法、查询参数、请求头与请求体生成可直接运行的多语言代码；默认对敏感请求头进行脱敏保护。",
            width: 680
        ) {
            HStack(spacing: 8) {
                WorkbenchSegmentedTabs(selection: $selectedLanguage, items: Language.allCases) { lang in
                    lang.title
                }
                Spacer()
                WorkbenchTogglePill(title: "包含原始请求头", isOn: $includeRawHeaders)
            }

            APICodeEditor(
                text: .constant(generatedCode),
                syntax: .plain,
                label: "多语言请求代码",
                readOnly: true
            )
            .frame(height: 310)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }

            if copied {
                Text("已复制代码到剪贴板。").font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }
        } actions: {
            WorkbenchAction("导出源文件…") { exportToFile() }
            WorkbenchAction("复制代码", systemImage: "doc.on.doc", primary: true) {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(generatedCode, forType: .string)
            }
            WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
        }
    }

    private func exportToFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "request.\(selectedLanguage.fileExtension)"
        if panel.runModal() == .OK, let url = panel.url {
            try? Data(generatedCode.utf8).write(to: url, options: .atomic)
        }
    }
}

enum APIMultiLanguageCodeGen {
    static func generate(
        request: APIRequest,
        inheritedAuth: APIAuth?,
        variables: [String: String],
        language: APICodeGeneratorSheet.Language,
        preserveSensitiveHeaders: Bool
    ) -> String {
        if language == .curl {
            return (try? APIInterchange.copyCurl(request, inheritedAuth: inheritedAuth, preservingHeaders: preserveSensitiveHeaders))
                ?? "curl -X \(request.method) '\(request.url)'"
        }

        let resolvedReq = (try? request.asHTTP()) ?? request
        let bodyStr = buildBodyString(request: resolvedReq, variables: variables)
        let fullURL = buildURLString(request: resolvedReq, inheritedAuth: inheritedAuth, variables: variables)
        let headers = buildHeaders(
            request: resolvedReq,
            inheritedAuth: inheritedAuth,
            variables: variables,
            preserveSensitive: preserveSensitiveHeaders,
            hasNonEmptyBody: bodyStr != nil
        )

        switch language {
        case .go:
            return generateGo(method: resolvedReq.method, url: fullURL, headers: headers, body: bodyStr)
        case .python:
            return generatePython(method: resolvedReq.method, url: fullURL, headers: headers, body: bodyStr, isJSON: resolvedReq.bodyKind == .json)
        case .typescript:
            return generateTypeScript(method: resolvedReq.method, url: fullURL, headers: headers, body: bodyStr)
        case .rust:
            return generateRust(method: resolvedReq.method, url: fullURL, headers: headers, body: bodyStr)
        case .java:
            return generateJava(method: resolvedReq.method, url: fullURL, headers: headers, body: bodyStr)
        case .curl:
            return ""
        }
    }

    private static func buildURLString(request: APIRequest, inheritedAuth: APIAuth?, variables: [String: String]) -> String {
        let splitRaw = APIQueryURLSync.splitURL(request.url.trimmingCharacters(in: .whitespacesAndNewlines))
        let baseTemplate = request.query.isEmpty ? request.url.trimmingCharacters(in: .whitespacesAndNewlines) : splitRaw.base
        let expandedBase = (try? APITransport.expandTemplate(baseTemplate, environment: variables, limit: 4096)) ?? baseTemplate
        let effAuth = request.auth.kind == .inherit ? (inheritedAuth ?? APIAuth()) : request.auth

        var pairs: [(String, String)] = []
        if request.query.isEmpty {
            let splitExp = APIQueryURLSync.splitURL(expandedBase)
            if let inlineQ = splitExp.query, !inlineQ.isEmpty {
                for seg in inlineQ.split(separator: "&", omittingEmptySubsequences: true) {
                    if let eq = seg.firstIndex(of: "=") {
                        pairs.append((
                            APIQueryURLSync.decodeQueryPartForgiving(seg[..<eq]),
                            APIQueryURLSync.decodeQueryPartForgiving(seg[seg.index(after: eq)...])
                        ))
                    } else {
                        pairs.append((APIQueryURLSync.decodeQueryPartForgiving(seg), ""))
                    }
                }
            }
        } else {
            for q in request.query where q.enabled && !q.isEmpty {
                let k = (try? APITransport.expandTemplate(q.key, environment: variables, limit: 1024)) ?? q.key
                let v = q.secret
                    ? "<YOUR_SECRET>"
                    : ((try? APITransport.expandTemplate(q.value, environment: variables, limit: 2048)) ?? q.value)
                pairs.append((k, v))
            }
        }
        if effAuth.kind == .apiKey, effAuth.inQuery, !effAuth.key.isEmpty {
            let k = (try? APITransport.expandTemplate(effAuth.key, environment: variables, limit: 1024)) ?? effAuth.key
            pairs.append((k, "<YOUR_API_KEY>"))
        }

        let cleanBase = APIQueryURLSync.splitURL(expandedBase).base
        let safeBase = cleanBase.isEmpty ? "https://example.com" : cleanBase
        guard !pairs.isEmpty else { return safeBase }

        if var comps = URLComponents(string: safeBase), !pairs.contains(where: { $0.0.contains("{{") || $0.1.contains("{{") }) {
            comps.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
            if let built = comps.url?.absoluteString {
                return built
            }
        }
        let qs = pairs.map {
            "\(APIQueryURLSync.encodeDisplayQueryPart($0.0, isKey: true))=\(APIQueryURLSync.encodeDisplayQueryPart($0.1, isKey: false))"
        }.joined(separator: "&")
        return "\(safeBase)?\(qs)"
    }

    private static func buildHeaders(
        request: APIRequest,
        inheritedAuth: APIAuth?,
        variables: [String: String],
        preserveSensitive: Bool,
        hasNonEmptyBody: Bool
    ) -> [(String, String)] {
        var out: [(String, String)] = []
        if hasNonEmptyBody,
           let ct = APITransport.bodyMediaType(for: request.bodyKind),
           !request.headers.contains(where: { $0.enabled && $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
            out.append(("Content-Type", ct))
        }
        let effAuth = request.auth.kind == .inherit ? (inheritedAuth ?? APIAuth()) : request.auth
        switch effAuth.kind {
        case .bearer:
            out.append(("Authorization", "Bearer <YOUR_TOKEN>"))
        case .basic:
            out.append(("Authorization", "Basic <BASE64_CREDENTIALS>"))
        case .apiKey where !effAuth.inQuery && !effAuth.key.isEmpty:
            out.append((effAuth.key, "<YOUR_API_KEY>"))
        default:
            break
        }
        for h in request.headers where h.enabled && !h.key.isEmpty && h.suppressesHeader != true {
            let expanded = (try? APITransport.expandTemplate(h.value, environment: variables, limit: 4096)) ?? h.value
            let redacted = (!preserveSensitive && isSensitiveHeaderKey(h.key)) ? "<REDACTED>" : expanded
            out.append((h.key, redacted))
        }
        return out
    }

    private static func isSensitiveHeaderKey(_ key: String) -> Bool {
        let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return [
            "authorization", "proxyauthorization", "cookie", "setcookie",
            "key", "apikey", "token", "accesstoken", "refreshtoken",
            "idtoken", "password", "passwd", "secret", "clientsecret", "signature"
        ].contains(normalized)
            || normalized.hasSuffix("token")
            || normalized.hasSuffix("apikey")
            || normalized.hasSuffix("secret")
    }

    private static func buildBodyString(request: APIRequest, variables: [String: String]) -> String? {
        if request.method.uppercased() == "HEAD" { return nil }
        switch request.bodyKind {
        case .none:
            return nil
        case .json:
            let expanded = (try? APITransport.expandTemplate(request.body, environment: variables, limit: 65_536)) ?? request.body
            return expanded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : expanded
        case .text, .graphQL:
            let expanded = (try? APITransport.expandTemplate(request.body, environment: variables, limit: 65_536)) ?? request.body
            return expanded.isEmpty ? nil : expanded
        case .form, .multipart:
            let active = request.form.filter { $0.enabled && !$0.isEmpty }
            guard !active.isEmpty else { return nil }
            var comps = URLComponents()
            comps.queryItems = active.map {
                URLQueryItem(name: $0.key, value: $0.value)
            }
            return comps.percentEncodedQuery
        }
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    private static func generateGo(method: String, url: String, headers: [(String, String)], body: String?) -> String {
        var lines: [String] = [
            "package main", "",
            "import (",
            "\t\"fmt\"",
            "\t\"io\"",
            "\t\"net/http\""
        ]
        if body != nil { lines.append("\t\"strings\"") }
        lines += [")", "", "func main() {"]
        if let body {
            lines.append("\tpayload := strings.NewReader(\"\(esc(body))\")")
            lines.append("\treq, err := http.NewRequest(\"\(esc(method))\", \"\(esc(url))\", payload)")
        } else {
            lines.append("\treq, err := http.NewRequest(\"\(esc(method))\", \"\(esc(url))\", nil)")
        }
        lines.append("\tif err != nil {\n\t\tpanic(err)\n\t}")
        for (k, v) in headers {
            lines.append("\treq.Header.Set(\"\(esc(k))\", \"\(esc(v))\")")
        }
        lines += [
            "\tresp, err := http.DefaultClient.Do(req)",
            "\tif err != nil {\n\t\tpanic(err)\n\t}",
            "\tdefer resp.Body.Close()",
            "\tbody, _ := io.ReadAll(resp.Body)",
            "\tfmt.Println(resp.StatusCode, string(body))",
            "}"
        ]
        return lines.joined(separator: "\n")
    }

    private static func generatePython(method: String, url: String, headers: [(String, String)], body: String?, isJSON: Bool) -> String {
        var lines: [String] = ["import requests", ""]
        lines.append("url = \"\(esc(url))\"")
        if !headers.isEmpty {
            lines.append("headers = {")
            for (k, v) in headers { lines.append("    \"\(esc(k))\": \"\(esc(v))\",") }
            lines.append("}")
        } else {
            lines.append("headers = {}")
        }
        if let body {
            lines.append("data = \"\(esc(body))\"")
            lines.append("response = requests.request(\"\(esc(method))\", url, headers=headers, data=data.encode(\"utf-8\"), timeout=30)")
        } else {
            lines.append("response = requests.request(\"\(esc(method))\", url, headers=headers, timeout=30)")
        }
        lines.append("print(response.status_code)")
        lines.append("print(response.text)")
        return lines.joined(separator: "\n")
    }

    private static func generateTypeScript(method: String, url: String, headers: [(String, String)], body: String?) -> String {
        var lines: [String] = ["const response = await fetch(\"\(esc(url))\", {", "  method: \"\(esc(method))\","]
        if !headers.isEmpty {
            lines.append("  headers: {")
            for (k, v) in headers { lines.append("    \"\(esc(k))\": \"\(esc(v))\",") }
            lines.append("  },")
        }
        if let body {
            lines.append("  body: \"\(esc(body))\",")
        }
        lines += [
            "});",
            "",
            "console.log(response.status);",
            "console.log(await response.text());"
        ]
        return lines.joined(separator: "\n")
    }

    private static func generateRust(method: String, url: String, headers: [(String, String)], body: String?) -> String {
        var lines: [String] = [
            "#[tokio::main]",
            "async fn main() -> Result<(), Box<dyn std::error::Error>> {",
            "    let client = reqwest::Client::new();",
            "    let res = client",
            "        .request(reqwest::Method::from_bytes(b\"\(esc(method))\")?, \"\(esc(url))\")"
        ]
        for (k, v) in headers {
            lines.append("        .header(\"\(esc(k))\", \"\(esc(v))\")")
        }
        if let body {
            lines.append("        .body(\"\(esc(body))\")")
        }
        lines += [
            "        .send()",
            "        .await?;",
            "    println!(\"{}\", res.status());",
            "    println!(\"{}\", res.text().await?);",
            "    Ok(())",
            "}"
        ]
        return lines.joined(separator: "\n")
    }

    private static func generateJava(method: String, url: String, headers: [(String, String)], body: String?) -> String {
        let publisher = body.map { "HttpRequest.BodyPublishers.ofString(\"\(esc($0))\")" } ?? "HttpRequest.BodyPublishers.noBody()"
        var lines: [String] = [
            "import java.net.URI;",
            "import java.net.http.HttpClient;",
            "import java.net.http.HttpRequest;",
            "import java.net.http.HttpResponse;",
            "",
            "public class ApiClient {",
            "    public static void main(String[] args) throws Exception {",
            "        HttpClient client = HttpClient.newHttpClient();",
            "        HttpRequest request = HttpRequest.newBuilder()",
            "            .uri(URI.create(\"\(esc(url))\"))",
            "            .method(\"\(esc(method))\", \(publisher))"
        ]
        for (k, v) in headers {
            lines.append("            .header(\"\(esc(k))\", \"\(esc(v))\")")
        }
        lines += [
            "            .build();",
            "        HttpResponse<String> response = client.send(request, HttpResponse.BodyHandlers.ofString());",
            "        System.out.println(response.statusCode());",
            "        System.out.println(response.body());",
            "    }",
            "}"
        ]
        return lines.joined(separator: "\n")
    }
}
