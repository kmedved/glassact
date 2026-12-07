public import GlassActCore

public extension ViewerVideoDecoders {
    /// A Viewer's decoders with Glass Act's own AV1 decoder (§4.6): HEVC from VideoToolbox, and
    /// AV1 when the user opted in (`av1`), from VideoToolbox where this Mac or iPad decodes AV1 in
    /// hardware (any Host's), else from `OwnAV1RegionDecoder` (the hybrid's streams: an up-to-date
    /// Host's). The Mac and iPad Viewers' choice.
    /// HEVC 4:4:4 too where the Viewer's toggle is on and it decodes it in hardware
    /// (`offerHEVC444`, Wave 7.5). Starts loading native 4:2:0's GPU conversion where that toggle is
    /// on (`VTRegionDecoder.prepareNativeYUV`), so the session's first region needn't wait for it.
    static func glassAct(av1: Bool) -> ViewerVideoDecoders {
        VTRegionDecoder.prepareNativeYUV()
        return glassAct(av1: av1, hardwareAV1: VTRegionDecoder.canDecodeAV1, hevc444: offerHEVC444)
    }

    /// With the hardware's answer given (tests). Reduced frames with Glass Act's decoder where it
    /// shows them cheaply (`OwnAV1RegionDecoder.showsReducedFramesCheaply`). HEVC coded smaller
    /// than its region (`WireCaps.videoReducedHEVC`, darko-display Wave 10A) with `reducedHEVC`:
    /// VideoToolbox scales it up (`VTRegionDecoder`).
    static func glassAct(av1: Bool, hardwareAV1: Bool, hevc444: Bool = false,
                         reducedHEVC: Bool = true) -> ViewerVideoDecoders {
        offer(av1: av1, hardwareAV1: hardwareAV1, hardware: { VTRegionDecoder() }, glassActAV1: { OwnAV1RegionDecoder() },
              glassActReducedFrames: OwnAV1RegionDecoder.showsReducedFramesCheaply, hevc444: hevc444,
              reducedHEVC: reducedHEVC)
    }
}
