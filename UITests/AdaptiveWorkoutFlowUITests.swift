import XCTest

// Keep this end-to-end walk whole. A prior experiment split it into four phase
// classes, but each fresh app launch replayed all earlier setup: aggregate test
// work grew from ~640s to ~925s and parallel wall time got worse. Balance truly
// independent flows across classes instead of replaying this workflow's phases.
final class AdaptiveWorkoutFlowUITests: OpenLiftUITestCase {
    func testAdaptiveWorkoutReadinessPreviewFreezeLockAndComplete() throws {
        let app = launchLegacyAdministrationApp(["OPENLIFT_UI_TESTING_ADAPTIVE_WORKFLOW"])

        XCTAssertTrue(app.tabBars.buttons["Cycle"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Cycle"].tap()
        dismissExpectedICloudCycleAlertIfPresent(in: app)
        confirmTrainingMode("Adaptive Floating", in: app)

        app.tabBars.buttons["Workout"].tap()
        XCTAssertTrue(app.navigationBars["Workout"].waitForExistence(timeout: 5))
        // Eagerness is systemic, while soreness and tissue pain remain per-muscle.
        XCTAssertTrue(app.staticTexts["Eagerness to train today"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Soreness"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Tissue pain"].firstMatch.exists)

        let generatePlan = app.buttons["adaptive.generatePlan"]
        scrollToElement(generatePlan, in: app)
        XCTAssertTrue(generatePlan.isEnabled)
        generatePlan.tap()

        XCTAssertTrue(app.staticTexts["2 · Design"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Chest"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Today: 2 muscle groups"].waitForExistence(timeout: 5))

        let decreaseTarget = app.buttons["adaptive.decreaseTarget"]
        XCTAssertTrue(decreaseTarget.waitForExistence(timeout: 5))
        decreaseTarget.tap()
        XCTAssertTrue(app.staticTexts["Today: 1 muscle group"].waitForExistence(timeout: 5))
        let increaseTarget = app.buttons["adaptive.increaseTarget"]
        XCTAssertTrue(increaseTarget.waitForExistence(timeout: 5))
        increaseTarget.tap()
        XCTAssertTrue(app.staticTexts["Today: 2 muscle groups"].waitForExistence(timeout: 5))

        let editReadiness = app.buttons["adaptive.editReadiness"]
        XCTAssertTrue(editReadiness.waitForExistence(timeout: 5))
        editReadiness.tap()
        XCTAssertTrue(app.staticTexts["Edit Readiness"].waitForExistence(timeout: 5))
        let updateReadiness = app.buttons["adaptive.generatePlan"]
        scrollToElement(updateReadiness, in: app)
        updateReadiness.tap()
        XCTAssertTrue(app.staticTexts["2 · Design"].waitForExistence(timeout: 10))

        let compactAddExercise = app.buttons["Add exercise to Chest"]
        scrollToElement(compactAddExercise, in: app)
        XCTAssertFalse(app.buttons["Add Exercise to Chest"].exists)
        let addComplex = app.buttons["adaptive.addComplex"]
        scrollToElement(addComplex, in: app)
        addComplex.tap()
        XCTAssertTrue(app.navigationBars["Add Complex"].waitForExistence(timeout: 5))
        app.buttons["adaptive.buildComplex.biceps"].tap()
        XCTAssertTrue(app.navigationBars["Add Movement"].waitForExistence(timeout: 5))
        let addedMovement = app.buttons["Curl, Incline DB"].firstMatch
        XCTAssertTrue(addedMovement.waitForExistence(timeout: 5))
        addedMovement.tap()
        XCTAssertTrue(app.staticTexts["Curl, Incline DB"].waitForExistence(timeout: 5))
        let moveAddedEarlier = app.buttons["Move Curl, Incline DB earlier"].firstMatch
        scrollToElement(moveAddedEarlier, in: app)
        moveAddedEarlier.tap()
        let moveAddedLater = app.buttons["Move Curl, Incline DB later"].firstMatch
        XCTAssertTrue(moveAddedLater.waitForExistence(timeout: 5))
        moveAddedLater.tap()
        let removeAdded = app.buttons["Remove Curl, Incline DB"].firstMatch
        scrollToElement(removeAdded, in: app)
        removeAdded.tap()
        XCTAssertFalse(app.buttons["Remove Curl, Incline DB"].exists)

        let proposedSwap = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Substitute ")
        ).firstMatch
        XCTAssertTrue(proposedSwap.waitForExistence(timeout: 5))
        proposedSwap.tap()
        XCTAssertTrue(app.navigationBars["Swap Exercise"].waitForExistence(timeout: 5))
        let musclePicker = app.buttons["swap.musclePicker"].firstMatch
        XCTAssertTrue(musclePicker.waitForExistence(timeout: 5))
        musclePicker.tap()
        let biceps = app.buttons["Biceps"].firstMatch
        XCTAssertTrue(biceps.waitForExistence(timeout: 5))
        biceps.tap()
        let proposedReplacement = app.buttons["Curl, Incline DB"].firstMatch
        XCTAssertTrue(proposedReplacement.waitForExistence(timeout: 5))
        proposedReplacement.tap()
        XCTAssertTrue(app.staticTexts["Curl, Incline DB"].waitForExistence(timeout: 5))
        let useWorkout = app.buttons["adaptive.useWorkout"]
        scrollToElement(useWorkout, in: app)
        useWorkout.tap()

        let executePhase = app.staticTexts["3 · Execute"]
        scrollToElement(executePhase, in: app, toward: .top)
        let executeAddComplex = app.buttons["adaptive.addComplex.execute"]
        XCTAssertTrue(executeAddComplex.waitForExistence(timeout: 5))
        executeAddComplex.tap()
        XCTAssertTrue(app.navigationBars["Add Complex"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["adaptive.regenerateBeforeFirstSet"].waitForExistence(timeout: 5))
        let weight = app.textFields["Weight"].firstMatch
        scrollToElement(weight, in: app)
        weight.tap()
        weight.typeText("60")
        let reps = app.textFields["Reps"].firstMatch
        reps.tap()
        reps.typeText("9")
        if app.buttons["Done"].firstMatch.waitForExistence(timeout: 2) {
            app.buttons["Done"].firstMatch.tap()
        }

        let lock = app.buttons["adaptive.lockSet.1"].firstMatch
        scrollToElement(lock, in: app)
        lock.tap()
        XCTAssertFalse(app.buttons["adaptive.regenerateBeforeFirstSet"].exists)

        lock.tap()
        let correctedReps = app.textFields["Reps"].firstMatch
        correctedReps.tap()
        correctedReps.typeText(XCUIKeyboardKey.delete.rawValue)
        correctedReps.typeText("10")
        if app.buttons["Done"].firstMatch.waitForExistence(timeout: 2) {
            app.buttons["Done"].firstMatch.tap()
        }
        lock.tap()
        XCTAssertEqual(correctedReps.value as? String, "10")

        let addToFrozen = app.buttons["Add exercise to Chest"].firstMatch
        scrollToElement(addToFrozen, in: app, toward: .top)
        addToFrozen.tap()
        XCTAssertTrue(app.navigationBars["Add Movement"].waitForExistence(timeout: 5))
        let addedAfterFreeze = app.buttons["Press, Flat DB"].firstMatch
        XCTAssertTrue(addedAfterFreeze.waitForExistence(timeout: 5))
        addedAfterFreeze.tap()
        let editFrozen = app.descendants(matching: .any)["Edit Press, Flat DB"].firstMatch
        // Prior-effort context adds height; the appended movement may be outside
        // the lazy List's realized viewport until explicitly scrolled into view.
        scrollToElement(editFrozen, in: app)
        XCTAssertTrue(app.staticTexts["Press, Flat DB"].waitForExistence(timeout: 5))
        editFrozen.tap()
        tapMenuItem("Move Earlier", in: app)
        // The reorder must land before the row is edited again; otherwise the
        // next tap can close a still-open menu instead of opening a new one.
        let flatTitle = app.staticTexts["Press, Flat DB"].firstMatch
        // Chest is Incline Curl, Cable Fly, then the added Flat DB Press, so one
        // move earlier puts it directly above Cable Fly.
        let flyTitle = app.staticTexts["Flye, Cable"].firstMatch
        // The move lifts Flat DB Press above Cable Fly; with taller exercise
        // blocks its title can scroll above the lazy List's realized rows.
        for _ in 0..<2 where !flatTitle.exists {
            app.swipeDown(velocity: .slow)
        }
        let reordered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            flatTitle.exists && flyTitle.exists && flatTitle.frame.minY < flyTitle.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [reordered], timeout: 5), .completed, "Flat DB Press moved above Cable Fly")
        let editMoved = app.descendants(matching: .any)["Edit Press, Flat DB"].firstMatch
        scrollToElement(editMoved, in: app, toward: .top)
        // The move lifts the row under the navigation bar, where XCTest still
        // calls it hittable but a tap lands on the bar. Bring it into the list.
        let navigationBar = app.navigationBars["Workout"]
        for _ in 0..<4 where editMoved.frame.minY <= navigationBar.frame.maxY {
            app.swipeDown()
        }
        XCTAssertGreaterThan(editMoved.frame.minY, navigationBar.frame.maxY)
        editMoved.tap()
        tapMenuItem("Skip", in: app)
        let restoreAddedAfterFreeze = app.buttons["Restore Press, Flat DB"].firstMatch
        scrollToElement(restoreAddedAfterFreeze, in: app)
        restoreAddedAfterFreeze.tap()
        XCTAssertTrue(app.staticTexts["Press, Flat DB"].waitForExistence(timeout: 5))
        let editRestored = app.descendants(matching: .any)["Edit Press, Flat DB"].firstMatch
        scrollToElement(editRestored, in: app)
        editRestored.tap()
        tapMenuItem("Skip", in: app)

        let finish = app.buttons["adaptive.finishWorkout"]
        scrollToElement(finish, in: app)
        finish.tap()
        let finishConfirmation = app.buttons["Finish Workout"]
        XCTAssertTrue(finishConfirmation.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Adaptive Workout Complete"].exists)
        app.buttons["Keep Editing"].tap()
        XCTAssertTrue(finish.waitForExistence(timeout: 5))

        finish.tap()
        XCTAssertTrue(finishConfirmation.waitForExistence(timeout: 5))
        finishConfirmation.tap()
        XCTAssertTrue(app.staticTexts["Adaptive Workout Complete"].waitForExistence(timeout: 10))
        let recap = app.staticTexts["adaptive.completed.recap"]
        scrollToElement(recap, in: app)
        XCTAssertEqual(recap.label, "1 completed sets across 1 movements")
        scrollToElement(app.staticTexts["workout.save.local"], in: app)
        let completionScreenshot = XCTAttachment(screenshot: app.screenshot())
        completionScreenshot.name = "Adaptive completion and backup evidence"
        completionScreenshot.lifetime = .keepAlways
        add(completionScreenshot)
        scrollToElement(app.staticTexts["adaptive.tomorrowPrediction"], in: app)
        XCTAssertTrue(app.staticTexts["adaptive.tomorrowPrediction"].waitForExistence(timeout: 5))
        XCTAssertFalse(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "Actual readiness can change")
            ).firstMatch.exists
        )

        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(app.buttons["Movements"].waitForExistence(timeout: 10))
        let historySearch = app.searchFields["Search exercises"]
        XCTAssertTrue(historySearch.waitForExistence(timeout: 5))
        historySearch.tap()
        historySearch.typeText("Incline Curl")
        XCTAssertTrue(app.staticTexts["Curl, Incline DB"].waitForExistence(timeout: 5))
        app.buttons["history.movement.Incline Curl"].tap()
        XCTAssertTrue(app.staticTexts["60 × 10"].waitForExistence(timeout: 5))
    }
}
