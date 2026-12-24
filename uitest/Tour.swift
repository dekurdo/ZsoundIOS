// Drives the real app in the simulator: pseudo, search, playback, swipe to queue, queue. Screenshots in /tmp/zs-shots.
import XCTest

@MainActor
final class Tour: XCTestCase {
    private lazy var app = XCUIApplication()
    private let folder = URL(fileURLWithPath: "/tmp/zs-shots")
    private var report: [String] = []

    private func shot(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("\(name).png"))
    }

    /// `must` stops the release. The rest is only reported: YouTube refuses GitHub's servers, so nothing can really play.
    private func check(_ name: String, _ ok: Bool, _ detail: String = "", must: Bool = false) {
        report.append("\(ok ? "OK  " : "FAIL") \(name) \(detail)")
        try? report.joined(separator: "\n").write(to: folder.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        if must { XCTAssertTrue(ok, "\(name) \(detail)") }
    }

    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }

    private func tapCenter(_ e: XCUIElement) {
        point(e.frame.midX, e.frame.midY).tap()
    }

    @discardableResult
    private func tap(_ e: XCUIElement, wait: TimeInterval = 15) -> Bool {
        guard e.waitForExistence(timeout: wait) else {
            report.append("introuvable : \(e)")
            return false
        }
        tapCenter(e)
        sleep(1)
        return true
    }

    private func button(_ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The tab bar is one drag surface: its tabs are the lowest texts on screen.
    private func tab(_ title: String) {
        let hits = app.staticTexts.matching(NSPredicate(format: "label == %@", title)).allElementsBoundByIndex
        if let lowest = hits.max(by: { $0.frame.midY < $1.frame.midY }) { tapCenter(lowest) }
        sleep(2)
    }

    private func greets(_ name: String) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", ", \(name)")).firstMatch.waitForExistence(timeout: 15)
    }

    /// Titles of the waiting tracks, top to bottom.
    private func waiting() -> [XCUIElement] {
        app.collectionViews.buttons.allElementsBoundByIndex.filter { $0.frame.height > 40 && $0.frame.width > 150 }
    }

    func testTour() {
        continueAfterFailure = true
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        app.launch()
        sleep(12)
        shot("01-accueil-premier-lancement")

        // Pseudo: chosen in the drawer, shown in the greeting, kept after a restart.
        tap(app.buttons["Profil"])
        shot("02-menu-sans-pseudo")
        tap(button("Choisir un pseudo"))
        let field = app.alerts.textFields.firstMatch
        if field.waitForExistence(timeout: 10) {
            field.tap()
            field.typeText("Alex")
            shot("03-saisie-pseudo")
        }
        tap(app.alerts.buttons["Enregistrer"])
        shot("04-menu-pseudo")
        check("pseudo dans le menu", app.staticTexts["Alex"].exists || button("Alex").exists)
        point(app.frame.width - 12, app.frame.height / 2).tap()
        sleep(1)
        check("pseudo dans l'accueil", greets("Alex"), must: true)
        sleep(2)
        app.terminate()
        app.launch()
        check("pseudo gardé après redémarrage", greets("Alex"), must: true)

        // Search, playback, swipe to queue.
        tab("Recherche")
        shot("05-recherche")
        let search = app.textFields.firstMatch
        if tap(search) {
            search.typeText("ninho des piges\n")
        }
        let options = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Options pour'"))
        _ = options.firstMatch.waitForExistence(timeout: 30)
        sleep(2)
        shot("06-resultats")
        let rows = options.allElementsBoundByIndex.map(\.frame).filter { $0.midY > 120 && $0.midY < app.frame.height - 170 }
        check("résultats de recherche", rows.count >= 2, "\(rows.count) titres")
        if rows.count >= 2 {
            point(120, rows[0].midY).tap()
            sleep(12)
            for (i, row) in rows.dropFirst().prefix(3).enumerated() {
                point(60, row.midY).press(forDuration: 0.05, thenDragTo: point(240, row.midY))
                if i == 0 { shot("07-ajout-file") }
                sleep(1)
            }
            // Full player: a tap on the mini player, just above the tab bar.
            point(110, app.frame.height - 125).tap()
            sleep(3)
            shot("08-lecteur")
            check("lecture lancée", app.buttons["Pause"].waitForExistence(timeout: 10))
            tap(app.buttons["File d'attente"])
            sleep(2)
            shot("09-file")
            let first = waiting()
            check("titres dans la file", first.count >= 2, "\(first.count)")
            if first.count >= 2 {
                let names = first.map(\.label), a = first[0].frame, b = first[1].frame
                point(app.frame.width - 28, a.midY).press(forDuration: 0.7, thenDragTo: point(app.frame.width - 28, b.midY + 24))
                sleep(2)
                shot("10-file-reordonnee")
                let moved = waiting().map(\.label)
                check("glisser-déposer change l'ordre", moved.prefix(2) != names.prefix(2), "\(names.prefix(2)) -> \(moved.prefix(2))")
                point(260, a.midY).press(forDuration: 0.05, thenDragTo: point(40, a.midY))
                sleep(2)
                shot("11-titre-retire")
                let left = waiting().map(\.label)
                check("balayage gauche retire le titre", left.first != moved.first, "\(moved.prefix(2)) -> \(left.prefix(2))")
                tap(app.buttons["Tout effacer"], wait: 5)
                sleep(1)
                shot("12-tout-effacer")
                check("tout effacer", waiting().isEmpty, "\(waiting().count)")
            }
        }

        // The other screens, from a fresh start.
        app.terminate()
        app.launch()
        sleep(8)
        shot("13-accueil")
        tap(button("Récents"))
        shot("14-recents")
        tab("Accueil")
        tap(button("Artistes"))
        shot("15-artistes-suivis")
        check("raccourci Artistes ouvre la bibliothèque", app.buttons["Nouvelle playlist"].waitForExistence(timeout: 5))
        tab("Accueil")
        tap(app.buttons["Profil"])
        tap(button("Préférences"))
        shot("16-reglages")
        for name in ["Noir pur", "Zsound Bleu"] {
            tap(button(name), wait: 5)
            shot("17-reglages-\(name)")
            tab("Accueil")
            shot("18-accueil-\(name)")
            tap(app.buttons["Profil"])
            tap(button("Préférences"))
        }
        check("l'app tourne toujours à la fin", app.state == .runningForeground, must: true)
    }
}
