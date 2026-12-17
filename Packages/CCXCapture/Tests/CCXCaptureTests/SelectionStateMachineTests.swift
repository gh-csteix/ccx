import CoreGraphics
import Testing
@testable import CCXCapture

@Suite("SelectionStateMachine")
struct SelectionStateMachineTests {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)

    private func selected(_ rect: CGRect) -> SelectionStateMachine {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.select(rect)
        return machine
    }

    @Test func startsHoveringWithoutDetection() {
        let machine = SelectionStateMachine(bounds: bounds)
        #expect(machine.state == .hovering(detectedRect: nil))
        #expect(machine.selectionRect == nil)
        #expect(machine.highlightedRect == nil)
    }

    @Test func hoverUpdatesAreClampedToBounds() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.updateHover(detectedRect: CGRect(x: -50, y: 700, width: 200, height: 200))
        #expect(machine.state == .hovering(detectedRect: CGRect(x: 0, y: 700, width: 150, height: 100)))
        machine.updateHover(detectedRect: CGRect(x: 2000, y: 2000, width: 10, height: 10))
        #expect(machine.state == .hovering(detectedRect: nil))
    }

    @Test func clickSelectsDetectedRect() {
        var machine = SelectionStateMachine(bounds: bounds)
        let window = CGRect(x: 100, y: 100, width: 300, height: 200)
        machine.updateHover(detectedRect: window)
        machine.mouseDown(at: CGPoint(x: 150, y: 150))
        machine.mouseUp(at: CGPoint(x: 151, y: 151))
        #expect(machine.state == .selected(rect: window))
    }

    @Test func clickWithoutDetectionSelectsFullBounds() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.mouseDown(at: CGPoint(x: 10, y: 10))
        machine.mouseUp(at: CGPoint(x: 10, y: 10))
        #expect(machine.state == .selected(rect: bounds))
    }

    @Test func hoverUpdatesIgnoredOutsideHovering() {
        var machine = selected(CGRect(x: 10, y: 10, width: 50, height: 50))
        machine.updateHover(detectedRect: CGRect(x: 0, y: 0, width: 5, height: 5))
        #expect(machine.state == .selected(rect: CGRect(x: 10, y: 10, width: 50, height: 50)))
    }

    @Test func dragSelectsNormalizedCustomRect() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.updateHover(detectedRect: CGRect(x: 0, y: 0, width: 500, height: 500))
        machine.mouseDown(at: CGPoint(x: 400, y: 300))
        machine.mouseDragged(to: CGPoint(x: 200, y: 100))
        #expect(machine.state == .dragging(origin: CGPoint(x: 400, y: 300), current: CGPoint(x: 200, y: 100)))
        #expect(machine.selectionRect == CGRect(x: 200, y: 100, width: 200, height: 200))
        machine.mouseUp(at: CGPoint(x: 200, y: 100))
        #expect(machine.state == .selected(rect: CGRect(x: 200, y: 100, width: 200, height: 200)))
    }

    @Test func dragIsClampedToBounds() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.mouseDown(at: CGPoint(x: 900, y: 700))
        machine.mouseDragged(to: CGPoint(x: 1500, y: 1200))
        machine.mouseUp(at: CGPoint(x: 1500, y: 1200))
        #expect(machine.state == .selected(rect: CGRect(x: 900, y: 700, width: 100, height: 100)))
    }

    @Test func moveInsideSelection() {
        var machine = selected(CGRect(x: 100, y: 100, width: 200, height: 100))
        machine.mouseDown(at: CGPoint(x: 150, y: 150))
        #expect(machine.state == .moving(rect: CGRect(x: 100, y: 100, width: 200, height: 100), startPoint: CGPoint(x: 150, y: 150)))
        machine.mouseDragged(to: CGPoint(x: 200, y: 120))
        #expect(machine.selectionRect == CGRect(x: 150, y: 70, width: 200, height: 100))
        machine.mouseUp(at: CGPoint(x: 200, y: 120))
        #expect(machine.state == .selected(rect: CGRect(x: 150, y: 70, width: 200, height: 100)))
    }

    @Test func moveIsClampedAndKeepsGrabOffset() {
        var machine = selected(CGRect(x: 100, y: 100, width: 200, height: 100))
        machine.mouseDown(at: CGPoint(x: 150, y: 150))
        machine.mouseDragged(to: CGPoint(x: 0, y: 150)) // would move to x = -50
        #expect(machine.selectionRect == CGRect(x: 0, y: 100, width: 200, height: 100))
        // Cursor returns partway: the rect must not move until the cursor passes the grab anchor.
        machine.mouseDragged(to: CGPoint(x: 40, y: 150))
        #expect(machine.selectionRect == CGRect(x: 0, y: 100, width: 200, height: 100))
        machine.mouseDragged(to: CGPoint(x: 60, y: 150))
        #expect(machine.selectionRect == CGRect(x: 10, y: 100, width: 200, height: 100))
        machine.mouseDragged(to: CGPoint(x: 2000, y: 2000))
        #expect(machine.selectionRect == CGRect(x: 800, y: 700, width: 200, height: 100))
    }

    @Test(arguments: [
        (ResizeHandle.topLeft, CGPoint(x: 90, y: 310), CGRect(x: 90, y: 100, width: 210, height: 210)),
        (.top, CGPoint(x: 999, y: 320), CGRect(x: 100, y: 100, width: 200, height: 220)),
        (.topRight, CGPoint(x: 350, y: 350), CGRect(x: 100, y: 100, width: 250, height: 250)),
        (.right, CGPoint(x: 320, y: 0), CGRect(x: 100, y: 100, width: 220, height: 200)),
        (.bottomRight, CGPoint(x: 310, y: 50), CGRect(x: 100, y: 50, width: 210, height: 250)),
        (.bottom, CGPoint(x: 0, y: 80), CGRect(x: 100, y: 80, width: 200, height: 220)),
        (.bottomLeft, CGPoint(x: 50, y: 50), CGRect(x: 50, y: 50, width: 250, height: 250)),
        (.left, CGPoint(x: 60, y: 999), CGRect(x: 60, y: 100, width: 240, height: 200)),
    ])
    func resizeEachHandle(handle: ResizeHandle, target: CGPoint, expected: CGRect) throws {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)
        var machine = selected(rect)
        let start = try #require(SelectionStateMachine.handlePoints(for: rect)[handle])
        machine.mouseDown(at: start)
        #expect(machine.state == .resizing(rect: rect, handle: handle, startPoint: start))
        machine.mouseDragged(to: SelectionStateMachine.clampedPoint(target, in: bounds))
        #expect(machine.selectionRect == expected)
        machine.mouseUp(at: target)
        #expect(machine.state == .selected(rect: expected))
    }

    @Test func resizeFlipsHandleWhenCrossingAnchor() {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)
        var machine = selected(rect)
        machine.mouseDown(at: CGPoint(x: 300, y: 300)) // top-right corner
        machine.mouseDragged(to: CGPoint(x: 50, y: 40))
        guard case let .resizing(newRect, handle, _) = machine.state else {
            Issue.record("Expected resizing state")
            return
        }
        #expect(newRect == CGRect(x: 50, y: 40, width: 50, height: 60))
        #expect(handle == .bottomLeft)
        machine.mouseDragged(to: CGPoint(x: 80, y: 90))
        #expect(machine.selectionRect == CGRect(x: 80, y: 90, width: 20, height: 10))
    }

    @Test func resizeIsClampedToBounds() {
        var machine = selected(CGRect(x: 100, y: 100, width: 200, height: 200))
        machine.mouseDown(at: CGPoint(x: 300, y: 300))
        machine.mouseDragged(to: CGPoint(x: 5000, y: 5000))
        machine.mouseUp(at: CGPoint(x: 5000, y: 5000))
        #expect(machine.state == .selected(rect: CGRect(x: 100, y: 100, width: 900, height: 700)))
    }

    @Test func handleHitTestPrefersCornersAndRespectsRadius() {
        let rect = CGRect(x: 100, y: 100, width: 10, height: 10)
        #expect(SelectionStateMachine.hitTestHandle(at: CGPoint(x: 101, y: 102), rect: rect, radius: 6) == .bottomLeft)
        #expect(SelectionStateMachine.hitTestHandle(at: CGPoint(x: 150, y: 150), rect: rect, radius: 6) == nil)
        let big = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(SelectionStateMachine.hitTestHandle(at: CGPoint(x: 50, y: 98), rect: big, radius: 6) == .top)
        #expect(SelectionStateMachine.hitTestHandle(at: CGPoint(x: 3, y: 50), rect: big, radius: 6) == .left)
    }

    @Test func arrowNudgeMovesOnePointAndClamps() {
        var machine = selected(CGRect(x: 0, y: 10, width: 100, height: 100))
        let nudged = machine.nudge(dx: 1, dy: 0)
        #expect(nudged)
        #expect(machine.state == .selected(rect: CGRect(x: 1, y: 10, width: 100, height: 100)))
        machine.nudge(dx: 0, dy: -1)
        #expect(machine.selectionRect == CGRect(x: 1, y: 9, width: 100, height: 100))
        machine.nudge(dx: -5, dy: 0)
        #expect(machine.selectionRect == CGRect(x: 0, y: 9, width: 100, height: 100))
        machine.nudge(dx: 0, dy: 10_000)
        #expect(machine.selectionRect == CGRect(x: 0, y: 700, width: 100, height: 100))
    }

    @Test func nudgeIgnoredWhileHovering() {
        var machine = SelectionStateMachine(bounds: bounds)
        let nudged = machine.nudge(dx: 1, dy: 1)
        #expect(nudged == false)
        #expect(machine.isHovering)
    }

    @Test func outsideClickKeepsPreviousSelection() {
        let rect = CGRect(x: 100, y: 100, width: 100, height: 100)
        var machine = selected(rect)
        machine.mouseDown(at: CGPoint(x: 600, y: 600))
        machine.mouseUp(at: CGPoint(x: 600, y: 600))
        #expect(machine.state == .selected(rect: rect))
    }

    @Test func outsideDragStartsNewSelection() {
        var machine = selected(CGRect(x: 100, y: 100, width: 100, height: 100))
        machine.mouseDown(at: CGPoint(x: 600, y: 600))
        machine.mouseDragged(to: CGPoint(x: 700, y: 650))
        machine.mouseUp(at: CGPoint(x: 700, y: 650))
        #expect(machine.state == .selected(rect: CGRect(x: 600, y: 600, width: 100, height: 50)))
    }

    @Test func resetReturnsToHovering() {
        var machine = selected(CGRect(x: 1, y: 1, width: 10, height: 10))
        machine.reset()
        #expect(machine.state == .hovering(detectedRect: nil))
    }

    @Test func handleFlipping() {
        #expect(ResizeHandle.topLeft.flipped(horizontally: true, vertically: false) == .topRight)
        #expect(ResizeHandle.topLeft.flipped(horizontally: true, vertically: true) == .bottomRight)
        #expect(ResizeHandle.top.flipped(horizontally: true, vertically: true) == .bottom)
        #expect(ResizeHandle.left.flipped(horizontally: true, vertically: false) == .right)
        #expect(ResizeHandle.bottom.flipped(horizontally: false, vertically: false) == .bottom)
    }

    @Test func squareDragAndCornerResizeConstrainAspectRatio() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.mouseDown(at: CGPoint(x: 100, y: 100))
        machine.mouseDragged(to: CGPoint(x: 320, y: 180), constrainSquare: true)
        #expect(machine.selectionRect == CGRect(x: 100, y: 100, width: 220, height: 220))
        machine.mouseUp(at: CGPoint(x: 320, y: 180))
        #expect(machine.state == .selected(rect: CGRect(x: 100, y: 100, width: 220, height: 220)))

        // Corner resize with constrainSquare keeps 1:1 anchored at opposite corner.
        machine.mouseDown(at: CGPoint(x: 320, y: 320))
        machine.mouseDragged(to: CGPoint(x: 420, y: 200), constrainSquare: true)
        #expect(machine.selectionRect == CGRect(x: 100, y: 100, width: 320, height: 320))
        machine.mouseUp(at: CGPoint(x: 420, y: 200))
        #expect(machine.state == .selected(rect: CGRect(x: 100, y: 100, width: 320, height: 320)))
    }

    @Test func spacebarMoveOriginTranslatesInFlightDragAndClamps() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.mouseDown(at: CGPoint(x: 100, y: 100))
        machine.mouseDragged(to: CGPoint(x: 300, y: 250))
        #expect(machine.selectionRect == CGRect(x: 100, y: 100, width: 200, height: 150))

        // Holding space shifts the whole in-flight selection cleanly without changing size.
        machine.mouseDragged(to: CGPoint(x: 350, y: 290), moveOrigin: true)
        #expect(machine.selectionRect == CGRect(x: 150, y: 140, width: 200, height: 150))

        // Pushing past screen bounds clamps size-preservingly.
        machine.mouseDragged(to: CGPoint(x: 1200, y: 1000), moveOrigin: true)
        #expect(machine.selectionRect == CGRect(x: 800, y: 650, width: 200, height: 150))
    }

    @Test func resizeByExpandsShrinksAndClampsToBounds() {
        var hovering = SelectionStateMachine(bounds: bounds)
        let hoverResized = hovering.resizeBy(dw: 10, dh: 10)
        #expect(hoverResized == false)

        var machine = selected(CGRect(x: 100, y: 200, width: 200, height: 100))
        let grown = machine.resizeBy(dw: 25, dh: 20)
        #expect(grown)
        #expect(machine.selectionRect == CGRect(x: 100, y: 180, width: 225, height: 120))

        let shrunk = machine.resizeBy(dw: -50, dh: -40)
        #expect(shrunk)
        #expect(machine.selectionRect == CGRect(x: 100, y: 220, width: 175, height: 80))

        let clamped = machine.resizeBy(dw: -1000, dh: -1000)
        #expect(clamped)
        #expect(machine.selectionRect?.size == CGSize(width: 1, height: 1))
    }

    @Test func microDragBelowClickThresholdSelectsDetectedRectWithoutZeroFlash() {
        var machine = SelectionStateMachine(bounds: bounds)
        let window = CGRect(x: 100, y: 100, width: 300, height: 200)
        machine.updateHover(detectedRect: window)

        machine.mouseDown(at: CGPoint(x: 150, y: 150))
        // Holding mouse down before threshold keeps detected rect highlighted instead of flashing 0x0.
        #expect(machine.highlightedRect == window)
        #expect(machine.selectionRect == nil)

        // Sub-threshold trackpad micro-drag (< 3pt) must remain a click.
        machine.mouseDragged(to: CGPoint(x: 151.5, y: 150.8))
        #expect(machine.highlightedRect == window)
        #expect(machine.selectionRect == nil)

        machine.mouseUp(at: CGPoint(x: 151.5, y: 150.8))
        #expect(machine.state == .selected(rect: window))
    }

    @Test func outsideMicroDragKeepsPreviousSelection() {
        let existing = CGRect(x: 100, y: 100, width: 200, height: 150)
        var machine = selected(existing)

        machine.mouseDown(at: CGPoint(x: 600, y: 600))
        #expect(machine.highlightedRect == existing)
        machine.mouseDragged(to: CGPoint(x: 602, y: 598.5))
        #expect(machine.highlightedRect == existing)
        machine.mouseUp(at: CGPoint(x: 602, y: 598.5))
        #expect(machine.state == .selected(rect: existing))
    }

    @Test func dragPastThresholdThenBackToOriginProducesMinimumDragNotClick() {
        var machine = SelectionStateMachine(bounds: bounds)
        let window = CGRect(x: 100, y: 100, width: 300, height: 200)
        machine.updateHover(detectedRect: window)

        machine.mouseDown(at: CGPoint(x: 150, y: 150))
        machine.mouseDragged(to: CGPoint(x: 250, y: 220))
        #expect(machine.selectionRect == CGRect(x: 150, y: 150, width: 100, height: 70))

        machine.mouseDragged(to: CGPoint(x: 150, y: 150))
        machine.mouseUp(at: CGPoint(x: 150, y: 150))
        #expect(machine.state == .selected(rect: CGRect(x: 150, y: 150, width: 1, height: 1)))
    }

    @Test func hoverNilNonStandardizedOutOfBoundsSelectAndEdgeMinimumSize() {
        var machine = SelectionStateMachine(bounds: bounds)
        machine.updateHover(detectedRect: CGRect(x: 300, y: 300, width: -100, height: -50))
        #expect(machine.highlightedRect == CGRect(x: 200, y: 250, width: 100, height: 50))

        machine.updateHover(detectedRect: CGRect(x: 200, y: 200, width: 0, height: 50))
        #expect(machine.highlightedRect == nil)

        machine.updateHover(detectedRect: CGRect(x: 100, y: 100, width: 50, height: 50))
        machine.updateHover(detectedRect: nil)
        #expect(machine.highlightedRect == nil)

        // Out-of-bounds explicit select is ignored.
        machine.select(CGRect(x: 5000, y: 5000, width: 50, height: 50))
        #expect(machine.isHovering)

        // Zero-height drag right at top-right edge enforces 1x1 clamped inside bounds.
        machine.mouseDown(at: CGPoint(x: 1000, y: 800))
        machine.mouseDragged(to: CGPoint(x: 990, y: 800))
        machine.mouseUp(at: CGPoint(x: 990, y: 800))
        #expect(machine.state == .selected(rect: CGRect(x: 990, y: 799, width: 10, height: 1)))
    }

    @Test func handlePointMatchesHandlePointsDictionary() {
        let rect = CGRect(x: 40, y: 60, width: 200, height: 120)
        let dict = SelectionStateMachine.handlePoints(for: rect)
        for handle in ResizeHandle.allCases {
            #expect(SelectionStateMachine.handlePoint(handle, for: rect) == dict[handle])
        }
    }

    @Test func nonFiniteInputsAndDegenerateBoundsAreSafelyGuarded() {
        let nullMachine = SelectionStateMachine(bounds: .null)
        #expect(nullMachine.bounds == .zero)
        let infMachine = SelectionStateMachine(bounds: .infinite)
        #expect(infMachine.bounds == .zero)
        let unstandardized = SelectionStateMachine(bounds: CGRect(x: 100, y: 100, width: -100, height: -50))
        #expect(unstandardized.bounds == CGRect(x: 0, y: 50, width: 100, height: 50))

        var machine = selected(CGRect(x: 100, y: 100, width: 200, height: 150))
        let nudgeNan = machine.nudge(dx: .nan, dy: 5)
        let nudgeInf = machine.nudge(dx: 5, dy: .infinity)
        let resizeNan = machine.resizeBy(dw: .nan, dh: 10)
        let resizeInf = machine.resizeBy(dw: 10, dh: -.infinity)
        #expect(!nudgeNan)
        #expect(!nudgeInf)
        #expect(!resizeNan)
        #expect(!resizeInf)
        #expect(machine.selectionRect == CGRect(x: 100, y: 100, width: 200, height: 150))

        machine.mouseDown(at: CGPoint(x: CGFloat.nan, y: 50))
        machine.mouseDragged(to: CGPoint(x: CGFloat.infinity, y: 50))
        #expect(machine.selectionRect == CGRect(x: 100, y: 100, width: 200, height: 150))

        var hovering = SelectionStateMachine(bounds: bounds)
        hovering.updateHover(detectedRect: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100))
        #expect(hovering.highlightedRect == nil)
        hovering.select(.infinite)
        #expect(hovering.isHovering)
    }

    @Test func squareConstrainedDragAndResizeDoNotCollapseAtMaxEdges() {
        // 1. Shift-drag anchored on maxX (dx == 0) extends inward (-X) instead of collapsing to 0x0.
        var fromMaxX = SelectionStateMachine(bounds: bounds)
        fromMaxX.mouseDown(at: CGPoint(x: 1000, y: 200))
        fromMaxX.mouseDragged(to: CGPoint(x: 1000, y: 350), constrainSquare: true)
        #expect(fromMaxX.selectionRect == CGRect(x: 850, y: 200, width: 150, height: 150))

        // 2. Shift-drag anchored on maxY (dy == 0) extends inward (-Y) instead of collapsing to 0x0.
        var fromMaxY = SelectionStateMachine(bounds: bounds)
        fromMaxY.mouseDown(at: CGPoint(x: 200, y: 800))
        fromMaxY.mouseDragged(to: CGPoint(x: 350, y: 800), constrainSquare: true)
        #expect(fromMaxY.selectionRect == CGRect(x: 200, y: 650, width: 150, height: 150))

        // 3. Shift-drag anchored at (maxX, maxY) moving horizontally along maxY expands inward.
        var fromCorner = SelectionStateMachine(bounds: bounds)
        fromCorner.mouseDown(at: CGPoint(x: 1000, y: 800))
        fromCorner.mouseDragged(to: CGPoint(x: 880, y: 800), constrainSquare: true)
        #expect(fromCorner.selectionRect == CGRect(x: 880, y: 680, width: 120, height: 120))

        // 4. Shift-constrained corner resize with opposite anchor on maxX stays 1:1 non-collapsed.
        var resizeMaxX = selected(CGRect(x: 800, y: 200, width: 200, height: 200))
        resizeMaxX.mouseDown(at: CGPoint(x: 800, y: 400)) // topLeft -> anchor at (1000, 200)
        resizeMaxX.mouseDragged(to: CGPoint(x: 1000, y: 340), constrainSquare: true)
        #expect(resizeMaxX.selectionRect == CGRect(x: 860, y: 200, width: 140, height: 140))

        // 5. Shift-constrained corner resize with opposite anchor on maxY stays 1:1 non-collapsed.
        var resizeMaxY = selected(CGRect(x: 200, y: 600, width: 200, height: 200))
        resizeMaxY.mouseDown(at: CGPoint(x: 400, y: 600)) // bottomRight -> anchor at (200, 800)
        resizeMaxY.mouseDragged(to: CGPoint(x: 340, y: 800), constrainSquare: true)
        #expect(resizeMaxY.selectionRect == CGRect(x: 200, y: 660, width: 140, height: 140))
    }
}
