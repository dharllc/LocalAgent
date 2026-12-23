import AppKit
import Testing
import WebKit

@testable import AppUI

/// A page is there to be used: a click on it reaches the page's own scripts, through the
/// wrapper, the sandboxed frame and every guard (docs/decisions.md, 0008).
@MainActor
@Suite(
    "HTML pages: clicks",
    .enabled(
        if: ProcessInfo.processInfo.environment["LOCALAGENT_HEADFUL"] == "1",
        "Requires an onscreen window. Run make test-headful."
    ),
    .hangBackstop
)
struct HTMLPageClickTests {
    /// A button, 200 by 100 points, at the top left. Clicking it makes the page 900 points
    /// tall, which the guard beside the page reports.
    static let page = """
        <html><body style="margin:0">
        <button style="display:block;width:200px;height:100px" onclick="document.body.style.minHeight='900px'">Add one</button>
        </body></html>
        """

    @Test("A click on a page's button runs the page's script")
    func aClickRunsThePagesScript() async throws {
        let controller = HTMLPageController()
        var heights: [Double] = []
        controller.onReport = { report in
            if case .height(let height) = report { heights.append(height) }
        }
        let view = try #require(await controller.load(Self.page))
        // The engine drops clicks on a view that is not on screen.
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        view.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView?.addSubview(view)
        window.orderFrontRegardless()
        defer {
            controller.close()
            window.close()
        }
        await eventually("the page loaded") { !heights.isEmpty }
        #expect(heights.allSatisfy { $0 < 900 })

        // The middle of the button, 50 points below the top of the view. Window
        // coordinates start at the bottom.
        func click() {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(
                    with: type,
                    location: NSPoint(x: 100, y: 350),
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                )
                event.map(window.sendEvent)
            }
        }
        // A page that has just loaded may not take a click yet, so the click is made again
        // every quarter of a second until the page answers.
        var nextClick = ContinuousClock.now
        await eventually("a click reached the page's script") {
            if ContinuousClock.now >= nextClick {
                click()
                nextClick = .now + .milliseconds(250)
            }
            return (heights.last ?? 0) >= 900
        }
    }
}
