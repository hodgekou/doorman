import AppKit
import Testing

@testable import Doorman

/// 菜单栏弹出窗口在内容变矮后要缩回内容高度，且顶边（贴着菜单栏）不动。
@Suite("WindowHeightFitter · 弹出窗口高度贴合内容")
struct WindowHeightFitterTests {
    // AppKit 坐标原点在左下角：y = 菜单栏下沿 - 窗口高度。
    private let tallWindow = NSRect(x: 913, y: 956 - 33 - 522, width: 350, height: 522)

    @Test("内容变矮：窗口缩到内容高度，顶边不动")
    func shrinksKeepingTopEdge() throws {
        let fitted = try #require(
            WindowHeightFitter.fittedFrame(window: tallWindow, currentContentHeight: 522, contentHeight: 457)
        )
        #expect(fitted.height == 457)
        #expect(fitted.maxY == tallWindow.maxY)
        #expect(fitted.minX == tallWindow.minX)
        #expect(fitted.width == tallWindow.width)
    }

    @Test("内容变高：窗口跟着长高，顶边不动")
    func growsKeepingTopEdge() throws {
        let fitted = try #require(
            WindowHeightFitter.fittedFrame(window: tallWindow, currentContentHeight: 522, contentHeight: 600)
        )
        #expect(fitted.height == 600)
        #expect(fitted.maxY == tallWindow.maxY)
    }

    @Test("窗口有边框时只调整内容部分的差值")
    func keepsFrameChrome() throws {
        let framed = NSRect(x: 0, y: 100, width: 350, height: 550)
        let fitted = try #require(
            WindowHeightFitter.fittedFrame(window: framed, currentContentHeight: 522, contentHeight: 457)
        )
        #expect(fitted.height == 485)
        #expect(fitted.maxY == framed.maxY)
    }

    @Test("已经贴合、只差不到半个点或内容高度无效时不动窗口")
    func ignoresNoOpAndInvalid() {
        #expect(WindowHeightFitter.fittedFrame(window: tallWindow, currentContentHeight: 522, contentHeight: 522) == nil)
        #expect(WindowHeightFitter.fittedFrame(window: tallWindow, currentContentHeight: 522, contentHeight: 521.7) == nil)
        #expect(WindowHeightFitter.fittedFrame(window: tallWindow, currentContentHeight: 522, contentHeight: 0) == nil)
    }
}
