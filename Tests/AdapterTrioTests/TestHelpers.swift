import Foundation
@testable import AdapterTrio
import OsaidBindings
import XCTest

/// The first driver this build of the bindings links. These tests exercise
/// the host against a real driver's own GATT table rather than a copy.
let anyDriverInfo: DriverInfo = {
    guard let info = drivers().first?.info() else {
        fatalError("this build of the bindings links no driver")
    }
    return info
}()

func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ handler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("expected an error: \(message)", file: file, line: line)
    } catch {
        handler(error)
    }
}
