import DockhandAPI
import XCTest
@testable import DockhandMobile

final class StackTagTests: XCTestCase {
    @MainActor
    func testStackListSurvivesUnavailableCatalogAndDropsPreviousScope() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TagProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let model = AppModel(session: session)
        let store = StacksStore()
        model.environments = [.init(id: 8, name: "Lab", port: 2375, _protocol: "tcp", icon: "server",
                                    collectActivity: false, collectMetrics: false, highlightChanges: false,
                                    labels: [], connectionType: "socket", socketPath: "", createdAt: "now")]
        model.selectedEnvironmentID = 8
        for host in ["tags", "legacy"] {
            let profile = DockhandServerProfile(name: host, baseURL: "https://\(host).test")
            model.serverProfiles = [profile]
            model.selectedProfileID = profile.id
            let api = DockhandService(baseURL: URL(string: profile.baseURL)!, token: "test", session: session)
            await store.load(appModel: model, service: api)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.stacks.map(\.name), ["demo"])
            XCTAssertEqual(store.tags.catalog.count, host == "tags" ? 1 : 0)
            XCTAssertEqual(store.stacks.flatMap { store.tags.visible(on: $0).map(\.name) },
                           host == "tags" ? ["Compose", "Test"] : ["Compose"])
        }
    }

    func testNamesAndPalette() {
        XCTAssertEqual(StackTag.normalized("  web   api/v1.0 "), "web api/v1.0")
        for value in ["", "x:y", "abc!", String(repeating: "a", count: 33)] {
            XCTAssertNil(StackTag.normalized(value))
        }
        XCTAssertEqual(StackTag.palette.count, 24)
    }

    func testAssignedAndComposeTagsRespectCatalogAndDeduplicate() throws {
        let data = Data(#"{"name":"demo","containers":[],"containerDetails":[],"status":"running","labelTags":[{"name":"RED"},{"name":"Web","color":"red"},{"name":"Home"}]}"#.utf8)
        let stack = try JSONDecoder().decode(Components.Schemas.StackSummary.self, from: data)
        let tags = StackTags(catalog: [.init(id: 1, name: "Red", color: "red"), .init(id: 2, name: "web", color: "blue")],
                             assignments: ["demo": [1, 999]])
        XCTAssertEqual(tags.visible(on: stack).map(\.name), ["Home", "Red", "web"])
        XCTAssertEqual(tags.visible(on: stack).map(\.color), ["slate", "red", "blue"])
        XCTAssertEqual(StackTags().visible(on: stack).count, 3)
    }

    @MainActor
    func testAssignmentPreservesOtherTagsAndChecksScope() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TagProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = DockhandService(baseURL: URL(string: "https://tags.test")!, token: "test", session: session)
        let tags = try await service.stackTags(environmentID: 8)
        XCTAssertEqual(tags.assignments["demo"], [3])
        XCTAssertEqual(tags.catalog.first?.name, "Test")
        try await service.setTag(5, assigned: true, stack: "demo", environmentID: 8) { true }
        do {
            try await service.setTag(3, assigned: false, stack: "demo", environmentID: 8) { false }
            XCTFail("Expected stale assignment to stop before PUT")
        } catch is CancellationError {}
    }
}

private final class TagProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        if url.host == "legacy.test", url.path != "/api/stacks" {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil,
                                                                  headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.path != "/api/tags" { XCTAssertEqual(url.query, "env=8") }
        let payload: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/stacks"):
            payload = #"[{"name":"demo","containers":[],"containerDetails":[],"status":"running","labelTags":[{"name":"Compose"}]}]"#
        case ("GET", "/api/tags"): payload = #"{"tags":[{"id":3,"name":"Test","color":"green"}]}"#
        case ("GET", "/api/stack-tags"): payload = #"{"demo":[3]}"#
        case ("GET", "/api/stacks/demo/tags"): payload = #"{"tagIds":[3]}"#
        case ("PUT", "/api/stacks/demo/tags"):
            let body = request.httpBody ?? request.httpBodyStream.flatMap { stream -> Data? in
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 256)
                let count = stream.read(&bytes, maxLength: 256)
                return count > 0 ? Data(bytes.prefix(count)) : nil
            }
            XCTAssertEqual(body, Data(#"{"tagIds":[3,5]}"#.utf8))
            payload = #"{"tagIds":[3,5]}"#
        default:
            XCTFail("Unexpected request")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                              headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
