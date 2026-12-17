import XCTest

final class MetronomeUITests: XCTestCase {
    @MainActor
    func testLightMetronomeCanStartAndStop() {
        let app = XCUIApplication()
        app.launchArguments = ["-appLanguage", "fi", "-metronomeOutput", "sound"]
        app.launch()

        let light = app.buttons["Valo"]
        XCTAssertTrue(light.waitForExistence(timeout: 10))
        light.tap()

        let startStop = app.buttons["metronome.startStop"]
        XCTAssertEqual(startStop.label, "Käynnistä")
        startStop.tap()
        XCTAssertEqual(startStop.label, "Pysäytä")
        startStop.tap()
        XCTAssertEqual(startStop.label, "Käynnistä")
    }

    @MainActor
    func testSixEightOffersBothBeatUnits() {
        let app = XCUIApplication()
        app.launchArguments = ["-appLanguage", "fi", "-meter", "6", "-denominator", "8", "-compound", "YES"]
        app.launch()

        let sixBeats = app.buttons["6 × ♪"]
        XCTAssertTrue(sixBeats.waitForExistence(timeout: 10))
        sixBeats.tap()
        let startStop = app.buttons["metronome.startStop"]
        startStop.tap()
        let indicators = app.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", " / 6"))
        XCTAssertTrue(indicators.firstMatch.waitForExistence(timeout: 5))
        startStop.tap()
    }
}
