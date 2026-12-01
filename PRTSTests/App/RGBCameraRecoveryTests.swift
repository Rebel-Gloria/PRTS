import Testing

@testable import PRTS

struct RGBCameraRecoveryTests {
    private func attempt(_ recovery: inout RGBCameraRecovery) -> Bool? {
        recovery.recover(
            start: { true },
            reconfigure: {
                Issue.record("A running camera should keep its configuration")
                return false
            }
        )
    }

    @Test func ordinaryInterruptionRestartsOnlyAfterReturningToTheForeground() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.setSceneActive(true)
        recovery.setInterrupted(true)
        #expect(attempt(&recovery) == nil)
        recovery.setSceneActive(false)
        recovery.setInterrupted(false)
        #expect(attempt(&recovery) == nil)
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == true)
        #expect(attempt(&recovery) == nil)
    }

    @Test func failedResetRebuildsOnceAndCanRetryOnForeground() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.setSceneActive(true)
        recovery.mediaServicesReset()
        var attempts: [String] = []
        let resumed = recovery.recover(
            start: {
                attempts.append("start")
                return false
            },
            reconfigure: {
                attempts.append("configure")
                return true
            }
        )
        #expect(resumed == false)
        #expect(attempts == ["start", "configure", "start"])
        recovery.setSceneActive(false)
        #expect(attempt(&recovery) == nil)
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == true)
        #expect(attempt(&recovery) == nil)
    }

    @Test func ordinaryFocusChangesNeverRequestCameraRecovery() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == nil)
        recovery.setSceneActive(false)
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == nil)
    }

    @Test func mediaResetInBackgroundWaitsForForegroundAndRunsOnce() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.mediaServicesReset()
        #expect(attempt(&recovery) == nil)
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == true)
        #expect(attempt(&recovery) == nil)
        recovery.setSceneActive(false)
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == nil)
    }

    @Test func explicitStopCancelsDeferredResetRecovery() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.mediaServicesReset()
        recovery.requestStop()
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == nil)
        #expect(!recovery.requested)
    }

    @Test func resetDuringSystemInterruptionWaitsForItsEnd() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.setSceneActive(true)
        recovery.setInterrupted(true)
        recovery.mediaServicesReset()
        #expect(attempt(&recovery) == nil)
        recovery.setInterrupted(false)
        #expect(attempt(&recovery) == true)
        #expect(attempt(&recovery) == nil)
    }

    @Test func manualStartSupersedesAResetForTheStoppedSession() {
        var recovery = RGBCameraRecovery()
        recovery.mediaServicesReset()
        recovery.setSceneActive(true)
        #expect(attempt(&recovery) == nil)
        recovery.requestStart()
        #expect(attempt(&recovery) == nil)
    }

    @Test func staleInterruptionAfterStopCannotBlockTheNextSession() {
        var recovery = RGBCameraRecovery()
        recovery.requestStart()
        recovery.setInterrupted(true)
        recovery.requestStop()
        recovery.setInterrupted(true)
        recovery.requestStart()
        recovery.setSceneActive(true)
        recovery.mediaServicesReset()
        #expect(!recovery.interrupted)
        #expect(attempt(&recovery) == true)
    }
}
