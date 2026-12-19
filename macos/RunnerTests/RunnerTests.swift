import Cocoa
import IOKit.pwr_mgt
import XCTest
@testable import KA_Music

final class RunnerTests: XCTestCase {
  private func holdsDisplayAssertion() throws -> Bool {
    var value: Unmanaged<CFDictionary>?
    let result = IOPMCopyAssertionsByProcess(&value)
    XCTAssertEqual(result, kIOReturnSuccess)
    let processes = try XCTUnwrap(value?.takeRetainedValue() as NSDictionary?)
    let assertions = processes[NSNumber(value: getpid())] as? [[String: Any]] ?? []
    return assertions.contains {
      $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleDisplaySleep
    }
  }

  @MainActor
  func testDisplayAssertionFollowsKeyWindowAndPageIntent() async throws {
    let main = try XCTUnwrap(NSApp.windows.compactMap { $0 as? MainFlutterWindow }.first)
    let bridge = MacOSPlatformBridge.shared
    let other = NSWindow(
      contentRect: NSRect(x: 140, y: 140, width: 200, height: 100),
      styleMask: [.titled], backing: .buffered, defer: false)
    defer {
      bridge.setKeepScreenOn(false)
      other.orderOut(nil)
      main.makeKeyAndOrderFront(nil)
    }

    if !main.isKeyWindow {
      // NSApp.activate 在首次启动时异步生效。
      let key = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: main)
      NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
      main.makeKeyAndOrderFront(nil)
      await fulfillment(of: [key], timeout: 5)
    }
    XCTAssertTrue(main.isKeyWindow)
    bridge.setKeepScreenOn(true)
    XCTAssertTrue(try holdsDisplayAssertion())

    // 台前调度可以只让主窗口失去焦点，窗口仍可见且未进入常规最小化状态。
    other.makeKeyAndOrderFront(nil)
    XCTAssertFalse(main.isKeyWindow)
    XCTAssertTrue(main.isVisible)
    XCTAssertFalse(main.isMiniaturized)
    XCTAssertFalse(try holdsDisplayAssertion())
    bridge.setKeepScreenOn(true)
    XCTAssertFalse(try holdsDisplayAssertion())
    main.makeKeyAndOrderFront(nil)
    XCTAssertTrue(try holdsDisplayAssertion())

    other.makeKeyAndOrderFront(nil)
    bridge.setKeepScreenOn(false)
    main.makeKeyAndOrderFront(nil)
    XCTAssertFalse(try holdsDisplayAssertion())
  }
}
