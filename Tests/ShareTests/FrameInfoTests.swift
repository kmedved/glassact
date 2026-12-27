import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import Testing
import GlassActCore
@testable import GlassActShare

/// Dirty rects as ScreenCaptureKit attaches them: dictionaries of rects in
/// the source's backing pixels (§4.3).
@Suite struct FrameInfoTests {
    static func attachments(_ rects: [CGRect], contentWidth: CGFloat = 1440,
                            scale: Double = 2) -> [SCStreamFrameInfo: Any] {
        [.dirtyRects: rects.map { $0.dictionaryRepresentation as NSDictionary },
         .scaleFactor: NSNumber(value: scale),
         .contentRect: CGRect(x: 0, y: 0, width: contentWidth, height: 810).dictionaryRepresentation as NSDictionary]
    }

    @Test func rectsMapIntoTheFrame() {
        let r = FrameInfo.dirtyRects(Self.attachments([CGRect(x: 2832, y: 2, width: 48, height: 4)]),
                                     frameWidth: 2880, frameHeight: 1620)
        #expect(r.verdict == .ok)
        #expect(r.rects == [DirtyRect(x: 2832, y: 2, width: 48, height: 4)])
    }

    @Test func eachDoubtMeansAFullScanAndSaysWhy() {
        let frame = (w: 2880, h: 1620)
        func verdict(_ a: [SCStreamFrameInfo: Any]) -> FrameInfo.DirtyRectVerdict {
            let r = FrameInfo.dirtyRects(a, frameWidth: frame.w, frameHeight: frame.h)
            #expect(r.rects == nil)
            return r.verdict
        }
        #expect(verdict([:]) == .absent)
        #expect(verdict([.dirtyRects: [NSDictionary()]]) == .badEntry)
        #expect(verdict(Self.attachments([])) == .emptyList)
        #expect(verdict(Self.attachments([.zero])) == .zeroRect)
        #expect(verdict(Self.attachments([CGRect(x: 5664, y: 4, width: 96, height: 8)])) == .outOfFrame)
    }

    @Test func aFrameWithoutAStatusCountsAsComplete() {
        #expect(FrameInfo.isComplete([:]))
        #expect(FrameInfo.isComplete([.status: SCFrameStatus.complete.rawValue]))
        #expect(!FrameInfo.isComplete([.status: SCFrameStatus.idle.rawValue]))
    }

    @Test func aReplacementStreamDropsOldFramesFromTheSlot() throws {
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true,
                                          makeDataReadyCallback: nil, refcon: nil, formatDescription: nil,
                                          sampleCount: 0, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        try #require(status == noErr)
        let buffer = try #require(sample)
        let slot = LatestFrameSlot()
        let old = slot.nextSource()
        #expect(old.publish(buffer))
        let replacement = slot.nextSource()
        #expect(slot.take() == nil)
        #expect(replacement.publish(buffer))
        #expect(!old.publish(buffer))
        let taken = try #require(slot.take())
        #expect(slot.isCurrent(taken.generation) && taken.superseded.isEmpty)
    }
}
