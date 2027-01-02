import XCTest

final class AutomationsUITests: XCTestCase {
    private struct RGB {
        let r: Int
        let g: Int
        let b: Int
    }

    @MainActor
    func testValidationErrorRemainsVisibleBelowNavigationBar() throws {
        let app = launchEditor(language: "en")
        let save = app.buttons["editorSave"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))

        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        if form.exists {
            form.swipeUp()
            Thread.sleep(forTimeInterval: 0.3)
        }

        save.tap()

        let errorText = app.staticTexts["Enter an instruction for the agent."].firstMatch
        XCTAssertTrue(errorText.waitForExistence(timeout: 5), "validation error should appear")
        Thread.sleep(forTimeInterval: 0.8)

        let shot = XCUIScreen.main.screenshot()
        attach(shot, name: "validation-error-below-navbar")

        let navBar = navigationBarContaining(save, in: app)
        let window = app.windows.firstMatch.frame
        let keyboard = app.keyboards.firstMatch
        let visibleBottom = (keyboard.exists && keyboard.frame.height > 40) ? keyboard.frame.minY : window.maxY
        XCTAssertGreaterThan(errorText.frame.height, 10, "validation error text should have non-zero height")
        XCTAssertGreaterThanOrEqual(
            errorText.frame.minY,
            navBar.frame.maxY - 1,
            "validation error (\(errorText.frame)) scrolled behind navigation bar (\(navBar.frame))"
        )
        XCTAssertLessThanOrEqual(
            errorText.frame.maxY,
            visibleBottom + 1,
            "validation error (\(errorText.frame)) extended below visible area (\(visibleBottom))"
        )
        let textPixels = try pixels(in: errorText.frame, of: shot, app: app)
        let darkInkPixels = textPixels.filter { $0.r < 120 && $0.g < 120 && $0.b < 120 }.count
        XCTAssertGreaterThan(darkInkPixels, 30, "validation error text should render visibly on screen (darkInk=\(darkInkPixels))")
    }

    @MainActor
    func testWebValidationErrorDoesNotLinkifyOrOpenSafari() throws {
        try verifyWebValidationPlainText(language: "ko")
        try verifyWebValidationPlainText(language: "en")
    }

    @MainActor
    func testDiscardConfirmationOffersKeepEditingAndPreservesDraft() throws {
        let app = launchEditor(language: "en")
        let nameField = editableField("editorNameField", in: app)
        XCTAssertTrue(nameField.waitForExistence(timeout: 8))
        nameField.tap()
        nameField.typeText("Morning check")

        let cancel = app.buttons["editorCancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()

        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "discard confirmation should present a standard alert")
        attach(XCUIScreen.main.screenshot(), name: "discard-confirmation")

        let discard = alert.buttons["Discard"]
        let keepEditing = alert.buttons["Keep editing"]
        XCTAssertTrue(discard.exists && discard.isHittable, "Discard button should be visible")
        XCTAssertTrue(keepEditing.exists && keepEditing.isHittable, "Keep editing button should be visible")

        keepEditing.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["editorSave"].exists, "editor should remain open after Keep editing")

        cancel.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Discard"].tap()
        XCTAssertTrue(app.buttons["editorSave"].waitForNonExistence(timeout: 5), "editor should close after Discard")
    }

    @MainActor
    func testDeleteActionsUseDestructiveRedStyling() throws {
        try verifyDeleteActionsAreRed(appearance: "light")
        try verifyDeleteActionsAreRed(appearance: "dark")
    }

    @MainActor
    private func verifyDeleteActionsAreRed(appearance: String) throws {
        let app = launchList(language: "en", appearance: appearance)
        defer { app.terminate() }
        let row = app.descendants(matching: .any)["automationRow-demo-rtn-1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))

        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)

        let swipeDelete = app.buttons["swipeDelete-demo-rtn-1"].firstMatch
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5), "swipe-to-delete button should appear (\(appearance))")
        Thread.sleep(forTimeInterval: 0.5)

        let swipeShot = XCUIScreen.main.screenshot()
        attach(swipeShot, name: "swipe-delete-color-\(appearance)")
        let swipePixels = try pixels(in: swipeDelete.frame.insetBy(dx: 4, dy: 4), of: swipeShot, app: app)
        let swipeRed = swipePixels.filter { isDestructiveRed($0) }.count
        let swipeBlue = swipePixels.filter { isAccentBlue($0) }.count
        XCTAssertGreaterThan(swipeRed, 50, "swipe-to-delete should use red fill (\(appearance), red=\(swipeRed), blue=\(swipeBlue))")
        XCTAssertEqual(swipeBlue, 0, "swipe-to-delete should not use blue accent color (\(appearance), red=\(swipeRed), blue=\(swipeBlue))")

        let rowResetStart = row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        let rowResetEnd = row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        rowResetStart.press(forDuration: 0.05, thenDragTo: rowResetEnd)
        Thread.sleep(forTimeInterval: 0.4)

        row.press(forDuration: 1.3)
        let menuDelete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(menuDelete.waitForExistence(timeout: 5), "context menu delete button should appear (\(appearance))")
        Thread.sleep(forTimeInterval: 0.4)

        let menuShot = XCUIScreen.main.screenshot()
        attach(menuShot, name: "context-menu-delete-color-\(appearance)")
        let menuPixels = try pixels(in: menuDelete.frame, of: menuShot, app: app)
        let menuRed = menuPixels.filter { isDestructiveRed($0) }.count
        let menuBlue = menuPixels.filter { isAccentBlue($0) }.count
        XCTAssertGreaterThan(menuRed, 20, "context menu delete button should render in red (\(appearance), red=\(menuRed), blue=\(menuBlue))")
        XCTAssertEqual(menuBlue, 0, "context menu delete icon and text should not render in blue (\(appearance), red=\(menuRed), blue=\(menuBlue))")

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        XCTAssertTrue(menuDelete.waitForNonExistence(timeout: 5), "context menu should dismiss before opening detail")
        Thread.sleep(forTimeInterval: 0.4)

        row.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "detail sheet should open (\(appearance))")

        let deleteButton = app.buttons.matching(NSPredicate(format: "identifier == 'automationDetailDelete' OR label == 'Delete'")).firstMatch
        for _ in 0..<6 where !(deleteButton.exists && deleteButton.isHittable) {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue(deleteButton.exists && deleteButton.isHittable, "detail delete button should be visible (\(appearance))")
        Thread.sleep(forTimeInterval: 0.4)

        let detailShot = XCUIScreen.main.screenshot()
        attach(detailShot, name: "detail-delete-color-\(appearance)")
        let detailPixels = try pixels(in: deleteButton.frame, of: detailShot, app: app)
        let detailRed = detailPixels.filter { isDestructiveRed($0) }.count
        let detailBlue = detailPixels.filter { isAccentBlue($0) }.count
        XCTAssertGreaterThan(detailRed, 20, "detail delete button should render in red (\(appearance), red=\(detailRed), blue=\(detailBlue))")
        XCTAssertEqual(detailBlue, 0, "detail delete icon and text should not render in blue (\(appearance), red=\(detailRed), blue=\(detailBlue))")
    }

    @MainActor
    func testHalfHeightDetailSheetHasOpaqueBackgroundWithoutBleedThrough() throws {
        let app = launchList(language: "en")
        let createButton = app.buttons["automationsCreateButton"].firstMatch
        let row = app.descendants(matching: .any)["automationRow-demo-rtn-1"].firstMatch
        XCTAssertTrue(createButton.waitForExistence(timeout: 8))
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        let createFrame = createButton.frame

        row.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "detail sheet should open")
        Thread.sleep(forTimeInterval: 0.8)

        let sheetShot = XCUIScreen.main.screenshot()
        attach(sheetShot, name: "detail-sheet-half-height")

        let sheetNav = navigationBarContaining(done, in: app)
        let window = app.windows.firstMatch.frame
        let safeSheetInterior = CGRect(
            x: sheetNav.frame.minX + 32,
            y: sheetNav.frame.maxY,
            width: max(1, sheetNav.frame.width - 64),
            height: max(1, window.maxY - sheetNav.frame.maxY - 12)
        )
        let overlap = createFrame.insetBy(dx: 16, dy: 8).intersection(safeSheetInterior)
        XCTAssertFalse(overlap.isEmpty, "detail sheet at half height should overlap the Create button region (\(createFrame) vs \(safeSheetInterior))")

        let overlapPixels = try pixels(in: overlap, of: sheetShot, app: app)
        let dominant = dominantColor(in: overlapPixels)
        let blueTinted = overlapPixels.filter { $0.b - $0.r > 12 }.count
        let blueRatio = Double(blueTinted) / Double(max(1, overlapPixels.count))
        XCTAssertLessThanOrEqual(
            dominant.b - dominant.r,
            6,
            "sheet background over Create button should be neutral opaque, not blue-tinted (dominant rgb=\(dominant.r),\(dominant.g),\(dominant.b))"
        )
        XCTAssertLessThan(
            blueRatio,
            0.05,
            "Create button should not bleed through detail sheet rows (blueRatio=\(String(format: "%.3f", blueRatio)), dominant rgb=\(dominant.r),\(dominant.g),\(dominant.b))"
        )
    }

    @MainActor
    private func verifyWebValidationPlainText(language: String) throws {
        let app = launchTriggerSheet(language: language)
        defer { app.terminate() }

        let webRow = app.buttons["triggerRow-web"].firstMatch
        XCTAssertTrue(webRow.waitForExistence(timeout: 8), "web trigger row should appear (\(language))")
        webRow.tap()

        let promptField = editableField("editorPromptField", in: app)
        XCTAssertTrue(promptField.waitForExistence(timeout: 8), "prompt field should appear after selecting web trigger (\(language))")
        promptField.tap()
        promptField.typeText("Notify me on updates")

        let save = app.buttons["editorSave"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()

        let httpsPredicate = NSPredicate(format: "label CONTAINS[c] 'https://'")
        let errorText = app.staticTexts.matching(httpsPredicate).firstMatch
        XCTAssertTrue(errorText.waitForExistence(timeout: 5), "web URL validation error mentioning https:// should appear (\(language))")
        Thread.sleep(forTimeInterval: 0.6)

        let shot = XCUIScreen.main.screenshot()
        attach(shot, name: "web-validation-\(language)")

        let navBar = navigationBarContaining(save, in: app)
        XCTAssertGreaterThanOrEqual(
            errorText.frame.minY,
            navBar.frame.maxY - 1,
            "web validation error (\(errorText.frame)) scrolled behind navigation bar (\(navBar.frame))"
        )

        let httpsLinks = app.links.matching(NSPredicate(format: "label CONTAINS[c] 'https'"))
        XCTAssertEqual(httpsLinks.count, 0, "https:// in validation error must not be exposed as a link (\(language))")

        let errorPixels = try pixels(in: errorText.frame, of: shot, app: app)
        let bluePixels = errorPixels.filter { isAccentBlue($0) }.count
        XCTAssertEqual(bluePixels, 0, "https:// in validation error must not render in link blue (\(language), blue=\(bluePixels))")

        for dx in [0.15, 0.5] {
            errorText.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.5)).tap()
            Thread.sleep(forTimeInterval: 0.8)
            XCTAssertEqual(app.state, .runningForeground, "tapping https:// validation text must keep Mobile Desk in foreground (\(language))")
            let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
            XCTAssertNotEqual(safari.state, .runningForeground, "tapping https:// validation text must never open Safari (\(language))")
        }
    }

    @MainActor
    private func editableField(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        let textView = app.textViews[identifier].firstMatch
        if textView.exists { return textView }
        let textField = app.textFields[identifier].firstMatch
        if textField.exists { return textField }
        return app.textViews[identifier].firstMatch
    }

    @MainActor
    private func launchEditor(language: String) -> XCUIApplication {
        launchAutomations(mode: "editor", language: language)
    }

    @MainActor
    private func launchTriggerSheet(language: String) -> XCUIApplication {
        launchAutomations(mode: "trigger-sheet", language: language)
    }

    @MainActor
    private func launchList(language: String, appearance: String = "light") -> XCUIApplication {
        launchAutomations(mode: "list", language: language, appearance: appearance)
    }

    @MainActor
    private func launchAutomations(mode: String, language: String, appearance: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", language == "ko" ? "ko_KR" : "en_US",
            "-language", language,
            "-appearance-demo", appearance,
            "-automations-demo", mode
        ]
        app.launch()
        return app
    }

    @MainActor
    private func navigationBarContaining(_ button: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        let bars = app.navigationBars.allElementsBoundByIndex
        if let match = bars.first(where: { $0.exists && $0.frame.intersects(button.frame) }) {
            return match
        }
        return app.navigationBars.firstMatch
    }

    @MainActor
    private func attach(_ screenshot: XCUIScreenshot, name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pixels(in rect: CGRect, of screenshot: XCUIScreenshot, app: XCUIApplication) throws -> [RGB] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let window = app.windows.firstMatch.frame
        let scaleX = CGFloat(image.width) / window.width
        let scaleY = CGFloat(image.height) / window.height
        let cropRect = CGRect(
            x: max(0, (rect.minX - window.minX) * scaleX),
            y: max(0, (rect.minY - window.minY) * scaleY),
            width: max(1, rect.width * scaleX),
            height: max(1, rect.height * scaleY)
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let cropped = try XCTUnwrap(image.cropping(to: cropRect))
        var bytes = [UInt8](repeating: 0, count: cropped.width * cropped.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes,
            width: cropped.width,
            height: cropped.height,
            bitsPerComponent: 8,
            bytesPerRow: cropped.width * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        var result: [RGB] = []
        result.reserveCapacity(cropped.width * cropped.height)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            result.append(RGB(r: Int(bytes[index]), g: Int(bytes[index + 1]), b: Int(bytes[index + 2])))
        }
        return result
    }

    private func dominantColor(in pixels: [RGB]) -> RGB {
        var counts: [UInt32: Int] = [:]
        for pixel in pixels {
            let key = UInt32(pixel.r) << 16 | UInt32(pixel.g) << 8 | UInt32(pixel.b)
            counts[key, default: 0] += 1
        }
        let best = counts.max { $0.value < $1.value }?.key ?? 0
        return RGB(r: Int((best >> 16) & 0xFF), g: Int((best >> 8) & 0xFF), b: Int(best & 0xFF))
    }

    private func isDestructiveRed(_ pixel: RGB) -> Bool {
        pixel.r > 140 && pixel.r - pixel.g > 40 && pixel.r - pixel.b > 40
    }

    private func isAccentBlue(_ pixel: RGB) -> Bool {
        pixel.b > 120 && pixel.b - pixel.r > 40
    }
}
