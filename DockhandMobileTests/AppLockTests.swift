import XCTest
@testable import DockhandMobile

@MainActor
final class AppLockTests: XCTestCase {
    private var defaults: UserDefaults!
    private var time = ContinuousClock.now
    private var result = AppLockAuthenticationResult.success
    private var prompts = 0

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "AppLockTests")
        defaults.removePersistentDomain(forName: "AppLockTests")
    }

    private func makeLock() -> AppLock {
        AppLock(defaults: defaults, now: { self.time }, evaluate: { _ in
            self.prompts += 1
            return self.result
        })
    }

    private func leave(_ lock: AppLock, for seconds: Int) {
        lock.sceneWillResignActive()
        lock.sceneDidEnterBackground()
        time = time.advanced(by: .seconds(seconds))
        lock.sceneWillEnterForeground()
    }

    func testIsOffByDefault() async {
        let lock = makeLock()
        leave(lock, for: 600)
        XCTAssertFalse(lock.isCovered)
        let allowed = await lock.authorizeSensitiveAction()
        XCTAssertTrue(allowed)
        XCTAssertEqual(prompts, 0)
    }

    func testEnabledLockPersistsAndLocksColdLaunch() async {
        await makeLock().setEnabled(true)
        let lock = makeLock()
        XCTAssertTrue(lock.isLocked)
        result = .failed
        await lock.unlock()
        XCTAssertTrue(lock.isLocked)
        result = .success
        await lock.unlock()
        XCTAssertFalse(lock.isLocked)
    }

    func testDelayOnlyLocksOnceElapsed() async {
        let lock = makeLock()
        await lock.setEnabled(true)
        await lock.setDelay(.oneMinute)
        leave(lock, for: 59)
        XCTAssertFalse(lock.isLocked)
        XCTAssertTrue(lock.isObscured)
        lock.sceneDidBecomeActive()
        XCTAssertFalse(lock.isCovered)
        leave(lock, for: 60)
        XCTAssertTrue(lock.isLocked)
    }

    func testImmediateLockAppliesInBackgroundButNotWhenOnlyInactive() async {
        let lock = makeLock()
        await lock.setEnabled(true)
        lock.sceneWillResignActive()
        XCTAssertTrue(lock.isObscured)
        XCTAssertFalse(lock.isLocked)
        lock.sceneDidEnterBackground()
        XCTAssertTrue(lock.isLocked)
    }

    func testCancelledPromptIsNotRepeatedOnReactivation() async throws {
        await makeLock().setEnabled(true)
        prompts = 0
        result = .failed
        let lock = makeLock()
        lock.sceneDidBecomeActive()
        try await Task.sleep(for: .milliseconds(50))
        lock.sceneDidBecomeActive()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(lock.isLocked)
    }

    func testWeakeningSettingsRequiresAuthentication() async {
        let lock = makeLock()
        await lock.setEnabled(true)
        await lock.setProtectsSensitiveActions(true)
        result = .failed
        await lock.setEnabled(false)
        await lock.setProtectsSensitiveActions(false)
        await lock.setDelay(.fiveMinutes)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertTrue(lock.protectsSensitiveActions)
        XCTAssertEqual(lock.delay, .immediately)
        let allowed = await lock.authorizeSensitiveAction()
        XCTAssertFalse(allowed)
    }

    func testMissingPasscodeCannotEnableNorStrandOwner() async {
        result = .unavailable
        let lock = makeLock()
        await lock.setEnabled(true)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertNotNil(lock.settingsError)

        result = .success
        await lock.setEnabled(true)
        result = .unavailable
        let relaunched = makeLock()
        await relaunched.unlock()
        XCTAssertFalse(relaunched.isLocked)
    }
}
