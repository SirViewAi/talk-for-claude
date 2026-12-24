import CoreGraphics
import Foundation
import Testing

@testable import JarvisCore

@Suite struct ScreenTests {
    // The two monitors this was built on: a main 1080p one and a Retina laptop panel to its left.
    let main = ScreenMap(bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), backingScale: 1)
    let laptop = ScreenMap(bounds: CGRect(x: -1440, y: 0, width: 1440, height: 900), backingScale: 2)
    let wide = ScreenMap(bounds: CGRect(x: 1920, y: -200, width: 3840, height: 2160), backingScale: 1)

    @Test func screenshotsStayWithinTheModelsLimits() {
        for size in [PixelSize(1920, 1080), .init(3840, 2160), .init(5120, 1440), .init(1080, 1920), .init(6016, 3384), .init(800, 600)] {
            let shot = size.fitted()
            #expect(max(shot.width, shot.height) <= 1920)
            #expect(shot.visualTokens <= 4784)
            let ratio = Double(size.width) / Double(size.height)
            #expect(abs(Double(shot.width) / Double(shot.height) - ratio) / ratio < 0.01)
        }
        #expect(PixelSize(1920, 1080).fitted() == PixelSize(1920, 1080))
        // Values from the reference algorithm in the API's vision guide. (Its table says 1269 for the last
        // one, but the algorithm itself gives 1270.)
        #expect(PixelSize(3840, 2160).fitted(maxEdge: 2576) == PixelSize(2576, 1449))
        #expect(PixelSize(1920, 1080).fitted(maxEdge: 1568, maxTokens: 1568) == PixelSize(1456, 819))
        #expect(PixelSize(2000, 1500).fitted(maxEdge: 1568, maxTokens: 1568) == PixelSize(1270, 952))
    }

    @Test func everyPixelMapsBackToItself() throws {
        for map in [main, laptop, wide] {
            for x in 0..<map.shot.width {
                let y = x * (map.shot.height - 1) / (map.shot.width - 1)
                let point = try #require(map.global(x: Double(x), y: Double(y)))
                #expect(map.bounds.contains(point))
                let pixel = try #require(map.pixel(at: point))
                #expect(pixel.x == x && pixel.y == y)
            }
        }
    }

    @Test func refusesPointsOutsideTheMonitor() {
        #expect(main.global(x: 1920, y: 10) == nil)
        #expect(main.global(x: -1, y: 10) == nil)
        #expect(main.global(x: 10, y: 1080) == nil)
        #expect(laptop.pixel(at: CGPoint(x: 10, y: 10)) == nil)
        #expect(laptop.global(x: 0, y: 0) == CGPoint(x: -1439.5, y: 0.5))
        // Between two pixels at the very edge, but still on this monitor.
        #expect(laptop.global(x: 1439.9, y: 899.9) == CGPoint(x: -0.5, y: 899.5))
    }

    @Test func regionsAreNormalisedAndClamped() {
        #expect(main.localRect(region: [300, 200, 100, 50]) == CGRect(x: 100, y: 50, width: 200, height: 150))
        #expect(main.localRect(region: [1900, 1000, 2500, 1500]) == CGRect(x: 1900, y: 1000, width: 20, height: 80))
        #expect(main.localRect(region: [5, 5, 5, 90]) == nil)
        #expect(main.localRect(region: [1, 2, 3]) == nil)
        #expect(main.localRect(region: [0, 0, .nan, 5]) == nil)
        #expect(wide.region(for: CGRect(x: 1920, y: -200, width: 1920, height: 1080)) == [0, 0, 960, 540])
        #expect(main.region(for: CGRect(x: -500, y: 0, width: 400, height: 100)) == nil)
    }

    @Test func zoomShowsPhysicalPixels() {
        let zoomed = laptop.zoomSize(for: CGRect(x: 0, y: 0, width: 400, height: 250))
        #expect(zoomed.width >= 800 && zoomed.width <= laptop.shot.width)
        #expect(zoomed.visualTokens <= 4784)
    }
}

@Suite struct KeyComboTests {
    @Test func readsCombinations() throws {
        #expect(try KeyCombo("cmd+shift+t") == KeyCombo(modifiers: [.command, .shift], key: .character("t")))
        #expect(try KeyCombo("Return") == KeyCombo(key: .code(36)))
        #expect(try KeyCombo("ctrl+Page_Down") == KeyCombo(modifiers: .control, key: .code(121)))
        #expect(try KeyCombo("super+minus") == KeyCombo(modifiers: .command, key: .character("-")))
        #expect(try KeyCombo("ğ") == KeyCombo(key: .character("ğ")))
        #expect(try KeyCombo("XF86AudioMute") == KeyCombo(key: .media(7)))
        #expect(try KeyCombo("shift") == KeyCombo(modifiers: .shift))
    }

    @Test func readsThePlusKey() throws {
        #expect(try KeyCombo("cmd++") == KeyCombo(modifiers: .command, key: .character("+")))
        #expect(try KeyCombo("+") == KeyCombo(key: .character("+")))
        #expect(try KeyCombo("cmd+plus") == KeyCombo(modifiers: .command, key: .character("+")))
    }

    @Test func deletesTheWayAMacDoes() throws {
        #expect(try KeyCombo("cmd+Delete") == KeyCombo(modifiers: .command, key: .code(51)))
        #expect(try KeyCombo("cmd+shift+BackSpace") == KeyCombo(modifiers: [.command, .shift], key: .code(51)))
        #expect(try KeyCombo("Delete") == KeyCombo(key: .code(117)))
    }

    @Test func namesKeysInTurkish() throws {
        #expect(try KeyCombo("cmd+w").symbols == "⌘W tuşlarına")
        #expect(try KeyCombo("cmd+shift+i").symbols == "⇧⌘İ tuşlarına")
        #expect(try KeyCombo("Return").symbols == "Return tuşuna")
    }

    @Test func readsClockTimes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Istanbul"))
        let noon = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 12, minute: 0, second: 30)))
        func hours(_ text: String) -> Double? { ClockTime.next(text, after: noon, in: calendar).map { $0.timeIntervalSince(noon) / 3600 } }
        #expect(abs(try #require(hours("15:30")) - 3.4917) < 0.001)
        #expect(abs(try #require(hours("9.05")) - 21.075) < 0.001)
        #expect(hours("24:00") == nil && hours("beşte") == nil && hours("12") == nil && hours("x:30") == nil)
    }

    @Test(arguments: ["", "cmd+foo", "a+b", "cmd+", "Hyper_X"])
    func rejectsUnknownKeys(_ text: String) {
        #expect(throws: KeyCombo.Unknown.self) { try KeyCombo(text) }
    }
}
