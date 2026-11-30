import Testing
@testable import Alas

struct ZoomButtonActionTests {
    @Test(arguments: [
        (false, true, false, ZoomButtonAction.toggleFullScreen),
        (false, true, true, .zoom),
        (false, false, false, .zoom),
        (true, true, false, .toggleFullScreen),
        (true, true, true, .toggleFullScreen),
    ])
    func greenButtonMatchesTheNativeButton(
        isFullScreen: Bool, canEnterFullScreen: Bool, optionPressed: Bool, expected: ZoomButtonAction
    ) {
        #expect(ZoomButtonAction.resolve(
            isFullScreen: isFullScreen, canEnterFullScreen: canEnterFullScreen, optionPressed: optionPressed
        ) == expected)
    }
}
