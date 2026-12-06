import Foundation

/// Local, data-only interchange. Nothing here launches a process, reads a referenced file, or makes a request.
enum APIInterchange {
    struct Warning: Identifiable, Equatable, Sendable {
        let id = UUID()
        let path: String
        let message: LocalizedStringResource
    }

    struct Preview: Sendable {
        let collection: APICollection
        let warnings: [Warning]
    }

    static func importPostman(_ data: Data) throws -> Preview {
        try APIPostmanAdapter.importCollection(data)
    }

    static func importCurl(_ text: String) throws -> Preview {
        try APICurlAdapter.importRequest(text)
    }

    static func importPowerShell(_ text: String) throws -> Preview {
        try APIPowerShellAdapter.importRequest(text)
    }

    static func exportPostman(_ collection: APICollection) throws -> Data {
        try APIPostmanAdapter.exportCollection(collection)
    }

    static func copyCurl(_ request: APIRequest, inheritedAuth: APIAuth? = nil, preservingHeaders: Bool = false) throws -> String {
        try APICurlAdapter.exportRequest(request, inheritedAuth: inheritedAuth, preservingHeaders: preservingHeaders)
    }
}
