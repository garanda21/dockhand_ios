import DockhandAPI
import XCTest
@testable import DockhandMobile

final class GitRepositoryTests: XCTestCase {
    func testRemoteBranchAndPathValidation() {
        for remote in ["https://example.org/a/b.git", "git@example.org:a/b.git", "ssh://git@example.org:2222/a.git"] {
            XCTAssertTrue(GitRepository.validRemote(remote))
        }
        for remote in ["file:///tmp/git", "https://token@example.org/a", "https://example.org/x?token=secret",
                       "ssh://git:secret@example.org/a", "git@host", "https://example.org"] {
            XCTAssertFalse(GitRepository.validRemote(remote))
        }
        XCTAssertTrue(GitRepository.validBranch("feature/production"))
        for ref in ["-main", ".hidden", "refs//main", "a..b", "foo.lock", "with spaces", "foo@{1}"] {
            XCTAssertFalse(GitRepository.validBranch(ref))
        }
        XCTAssertTrue(GitSource.validPath("services/demo/compose.yaml"))
        for path in ["", "/tmp/file", "../file", "x/../y", "x//file", "./foo", "a\\b"] {
            XCTAssertFalse(GitSource.validPath(path))
        }
    }

    func testGitSettingsPayloadSeparatesRegistrationAndDeployment() throws {
        var settings = GitSourceSettings()
        settings.branch = "release"
        settings.envFilePath = "app/.env"
        let create = try settings.body(name: "demo", repositoryID: 8, environmentID: 3, existing: nil)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: create) as? [String: Any])
        XCTAssertEqual(object["repositoryId"] as? Int, 8)
        XCTAssertEqual(object["environmentId"] as? Int, 3)
        XCTAssertEqual(object["deployNow"] as? Bool, false)
        XCTAssertEqual(object["envFilePath"] as? String, "app/.env")
        XCTAssertNil(object["takeOverExternalStack"])
        let source = try JSONDecoder().decode(GitSource.self, from: Data(
            #"{"id":5,"stackName":"demo","repositoryId":8,"environmentId":3,"branch":"release","envFilePath":"app/.env","composePath":"./compose.yaml"}"#.utf8))
        var changes = GitSourceSettings(source)
        changes.branch = ""
        changes.envFilePath = ""
        changes.repullImages = true
        let update = try changes.body(name: "demo", repositoryID: 8, environmentID: 3, existing: source)
        let patch = try XCTUnwrap(JSONSerialization.jsonObject(with: update) as? [String: Any])
        XCTAssertNil(patch["composePath"])
        XCTAssertNil(patch["buildOnDeploy"])
        XCTAssertEqual(patch["repullImages"] as? Bool, true)
        XCTAssertTrue(patch["branch"] is NSNull)
        XCTAssertTrue(patch["envFilePath"] is NSNull)
        for key in ["stackName", "environmentId", "repositoryId", "autoUpdate", "webhookSecret", "envVars"] {
            XCTAssertNil(patch[key])
        }
        XCTAssertThrowsError(try settings.body(name: "../demo", repositoryID: 8, environmentID: 3, existing: nil))
    }

    @MainActor
    func testBrowseRegisterEditAndDeployUsingExactGitSource() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GitBrowserProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let profile = DockhandServerProfile(name: "Test", baseURL: "https://git.test")
        let service = DockhandService(baseURL: URL(string: profile.baseURL)!, token: "test", session: session)
        let repo = try await service.connectRepository(name: "Demo", url: "https://example.org/demo.git",
                                                       branch: "main", credential: nil)
        let repos = try await service.gitRepositories()
        XCTAssertEqual(repos, [repo])
        let branches = try await service.gitBranches(repositoryID: repo.id)
        XCTAssertEqual(branches, ["main", "staging"])
        let source = try await service.saveGitSource(.init(), name: "demo", repositoryID: repo.id,
                                                    environmentID: 3, existing: nil) { true }
        let filtered = try await service.gitSources(environmentID: 3)
        XCTAssertEqual(filtered, [source])
        let saved = try await service.saveGitSource(.init(source), name: "demo", repositoryID: repo.id,
                                                   environmentID: 3, existing: source) { true }
        XCTAssertEqual(saved, source)
        do {
            _ = try await service.saveGitSource(.init(), name: "demo", repositoryID: repo.id,
                                                environmentID: 3, existing: source) { false }
            XCTFail("Must recheck scope before updating")
        } catch is CancellationError {}
        do {
            try await service.verifySource(source, environmentID: 2)
            XCTFail("A matching name in another environment cannot authorize a deployment")
        } catch {}
        let model = AppModel(session: session)
        model.serverProfiles = [profile]
        model.selectedProfileID = profile.id
        model.environments = [.init(id: 3, name: "Lab", port: 2375, _protocol: "tcp", icon: "server",
                                    collectActivity: false, collectMetrics: false, highlightChanges: false,
                                    labels: [], connectionType: "socket", socketPath: "", createdAt: "now")]
        model.selectedEnvironmentID = 3
        let store = StacksStore()
        let stale = try JSONDecoder().decode(GitSource.self, from: Data(
            #"{"id":5,"stackName":"demo","repositoryId":8,"environmentId":3,"composePath":"old.yaml"}"#.utf8))
        await store.redeploy(stack: .init(name: "demo", containers: [], containerDetails: [], status: "created", sourceType: "git"),
                             appModel: model, options: .init(), expectedSource: stale)
        XCTAssertEqual(store.redeployStatus, .failed)
        XCTAssertTrue(store.redeployOutput.isEmpty)
        await store.redeploy(stack: .init(name: "demo", containers: [], containerDetails: [], status: "created", sourceType: "git"),
                             appModel: model, options: .init(), expectedSource: source)
        XCTAssertEqual(store.redeployStatus, .complete)
        XCTAssertEqual(store.redeployOutput, ["Cloning", "Started"])
    }
}

private final class GitBrowserProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let repo = #"{"id":8,"name":"Demo","url":"https://example.org/demo.git","branch":"main"}"#
        let source = #"{"id":5,"stackName":"demo","repositoryId":8,"environmentId":3,"composePath":"compose.yaml"}"#
        let other = #"{"id":7,"stackName":"demo","repositoryId":9,"environmentId":2}"#
        let data: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/git/repositories"): data = "[\(repo)]"
        case ("POST", "/api/git/repositories"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
            data = repo
        case ("POST", "/api/git/branches"): data = #"{"branches":[{"name":"staging"},{"name":"main"}]}"#
        case ("GET", "/api/stacks"): data = "[]"
        case ("GET", "/api/git/stacks"):
            XCTAssertTrue(["env=2", "env=3"].contains(url.query ?? ""))
            data = "[\(other),\(source)]"
        case ("POST", "/api/git/stacks"), ("PUT", "/api/git/stacks/5"): data = source
        case ("POST", "/api/git/stacks/5/deploy"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            data = #"{"jobId":"test"}"#
        case ("GET", "/api/jobs/test"):
            data = #"{"status":"done","lines":[{"data":{"line":"Cloning"}}],"result":{"success":true,"output":"Started"}}"#
        case ("GET", "/api/tags"): data = #"{"tags":[]}"#
        case ("GET", "/api/stack-tags"): data = "{}"
        default:
            XCTFail("Unexpected request to \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                              headerFields: ["Content-Type":"application/json"])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
