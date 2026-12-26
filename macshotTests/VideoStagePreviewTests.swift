import XCTest

final class VideoStagePreviewTests: XCTestCase {
    @MainActor
    func testPreviewAppliesCropEvenWhileEditingIt() {
        for playing in [true, false] {
            let preview = VideoStageView.editingAids(selection: nil, isPlaying: playing,
                                                      isCropping: true, isFullScreen: true)
            XCTAssertFalse(preview.showUncropped)
            XCTAssertFalse(preview.suspendCamera)
            let editor = VideoStageView.editingAids(selection: nil, isPlaying: playing,
                                                     isCropping: true, isFullScreen: false)
            XCTAssertTrue(editor.showUncropped)
            XCTAssertTrue(editor.suspendCamera)
        }
    }

    @MainActor
    func testOnlyPausedEditorSuspendsCameraForSpatialSelections() {
        for selection in [VideoSelection.zoom(UUID()), .text(UUID()), .censor(UUID())] {
            for fullScreen in [true, false] {
                for playing in [true, false] {
                    let aids = VideoStageView.editingAids(selection: selection, isPlaying: playing,
                                                           isCropping: false, isFullScreen: fullScreen)
                    XCTAssertFalse(aids.showUncropped)
                    XCTAssertEqual(aids.suspendCamera, !fullScreen && !playing)
                }
            }
        }
    }
}
