#include "Media/Apple/FormatDescription.hpp"

#include "Media/Av1/Av1SequenceHeader.hpp"
#include "Media/ByteReader.hpp"

#import <CoreFoundation/CoreFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <mutex>
#include <vector>

namespace wallpaper::media::apple
{

FormatDescription& FormatDescription::operator=(FormatDescription&& other) noexcept
{
    if (this != &other) {
        if (m_ref != nullptr) CFRelease(m_ref);
        m_ref       = other.m_ref;
        other.m_ref = nullptr;
    }
    return *this;
}

FormatDescription::~FormatDescription()
{
    if (m_ref != nullptr) CFRelease(m_ref);
}

namespace
{

constexpr std::uint32_t kAvcC = FourCC('a', 'v', 'c', 'C');
constexpr std::uint32_t kHvcC = FourCC('h', 'v', 'c', 'C');
constexpr std::uint32_t kAv1C = FourCC('a', 'v', '1', 'C');
constexpr std::uint32_t kVpcC = FourCC('v', 'p', 'c', 'C');

bool Refuse(std::string* whyNot, const std::string& reason)
{
    if (whyNot != nullptr) *whyNot = std::string(kFormatNotSupported) + reason;
    return false;
}

bool Broken(std::string* whyNot, const std::string& reason)
{
    if (whyNot != nullptr) *whyNot = reason;
    return false;
}

// --- Chroma layout from configuration records ------------------------------------

bool AvcProfileHasChromaExtension(std::uint8_t profile)
{
    switch (profile) {
    case 100: case 110: case 122: case 144: case 244: case 44: case 83: case 86:
    case 118: case 128: case 138: case 139: case 134: case 135: return true;
    default: return false;
    }
}

ChromaSubsampling FromChromaFormatIdc(unsigned idc)
{
    switch (idc) {
    case 0: return ChromaSubsampling::Monochrome;
    case 1: return ChromaSubsampling::Yuv420;
    case 2: return ChromaSubsampling::Yuv422;
    case 3: return ChromaSubsampling::Yuv444;
    default: return ChromaSubsampling::Unknown;
    }
}

ChromaSubsampling AvcChroma(const std::vector<std::uint8_t>& config)
{
    ByteReader reader(config.data(), config.size());
    reader.U8();
    const std::uint8_t profile = reader.U8();
    reader.Skip(3);
    const std::uint8_t spsCount = reader.U8() & 0x1FU;
    for (std::uint8_t index = 0; index < spsCount && reader.ok(); ++index) reader.Skip(reader.U16());
    const std::uint8_t ppsCount = reader.U8();
    for (std::uint8_t index = 0; index < ppsCount && reader.ok(); ++index) reader.Skip(reader.U16());
    if (! reader.ok()) return ChromaSubsampling::Unknown;
    if (AvcProfileHasChromaExtension(profile) && reader.remaining() >= 3) {
        return FromChromaFormatIdc(reader.U8() & 0x03U);
    }
    // Profiles without the extension are 4:2:0 by definition.
    return ChromaSubsampling::Yuv420;
}

ChromaSubsampling HvcChroma(const std::vector<std::uint8_t>& config)
{
    if (config.size() < 23) return ChromaSubsampling::Unknown;
    return FromChromaFormatIdc(config[16] & 0x03U);
}

ChromaSubsampling Av1Chroma(const std::vector<std::uint8_t>& config)
{
    if (config.size() < 4) return ChromaSubsampling::Unknown;
    if ((config[2] & 0x10U) != 0) return ChromaSubsampling::Monochrome;
    const bool x = (config[2] & 0x08U) != 0;
    const bool y = (config[2] & 0x04U) != 0;
    if (x && y) return ChromaSubsampling::Yuv420;
    if (x && ! y) return ChromaSubsampling::Yuv422;
    if (! x && ! y) return ChromaSubsampling::Yuv444;
    return ChromaSubsampling::Unknown;
}

ChromaSubsampling VpcChroma(const std::vector<std::uint8_t>& config)
{
    if (config.size() < 12 || config[0] != 1) return ChromaSubsampling::Unknown;
    switch ((config[6] >> 1) & 0x07U) {
    case 0: case 1: return ChromaSubsampling::Yuv420;
    case 2: return ChromaSubsampling::Yuv422;
    case 3: return ChromaSubsampling::Yuv444;
    default: return ChromaSubsampling::Unknown;
    }
}

// --- Range the stream states about itself -----------------------------------------

/// Whether the H.264 or HEVC parameter sets in `description` say the samples are
/// full range (the VUI's video_full_range_flag). Core Media reads the VUI when it
/// builds a description from parameter sets, so a description made from the
/// container's record (which keeps the sets as raw atoms) is rebuilt from them
/// and asked.
bool ParameterSetsStateFullRange(CMVideoFormatDescriptionRef description, CMVideoCodecType codec)
{
    auto stated = [](CMFormatDescriptionRef candidate) -> bool {
        CFTypeRef value = CMFormatDescriptionGetExtension(candidate, kCMFormatDescriptionExtension_FullRangeVideo);
        if (value == nullptr) return false;
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) return CFBooleanGetValue(static_cast<CFBooleanRef>(value)) != 0;
        if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            int number = 0;
            return CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberIntType, &number) && number != 0;
        }
        return false;
    };
    if (stated(description)) return true;

    const bool hevc = codec == kCMVideoCodecType_HEVC;
    size_t     count = 0;
    int        lengthSize = 0;
    const std::uint8_t* pointer = nullptr;
    size_t              size    = 0;
    auto get = [&](size_t index) {
        return hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(description, index, &pointer, &size, &count, &lengthSize)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(description, index, &pointer, &size, &count, &lengthSize);
    };
    if (get(0) != noErr || count == 0 || count > 16) return false;
    std::vector<const std::uint8_t*> pointers;
    std::vector<size_t>              sizes;
    for (size_t index = 0; index < count; ++index) {
        if (get(index) != noErr) return false;
        pointers.push_back(pointer);
        sizes.push_back(size);
    }
    CMVideoFormatDescriptionRef rebuilt = nullptr;
    const OSStatus status = hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                       kCFAllocatorDefault, count, pointers.data(), sizes.data(), lengthSize, nullptr, &rebuilt)
                                 : CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                       kCFAllocatorDefault, count, pointers.data(), sizes.data(), lengthSize, &rebuilt);
    if (status != noErr || rebuilt == nullptr) return false;
    const bool full = stated(rebuilt);
    CFRelease(rebuilt);
    return full;
}

/// The range an AV1 stream states in its sequence header: in the record's
/// configOBUs, else in the first sample (a temporal unit).
bool Av1StatesFullRange(const VideoStreamInfo& info, const std::uint8_t* firstSample, std::size_t firstSampleSize)
{
    Av1SequenceColour colour;
    if (info.codecConfig.size() > 4 && ReadAv1SequenceColour(info.codecConfig.data() + 4, info.codecConfig.size() - 4, &colour)) {
        return colour.fullRange;
    }
    if (firstSample != nullptr && firstSampleSize > 0 && ReadAv1SequenceColour(firstSample, firstSampleSize, &colour)) {
        return colour.fullRange;
    }
    return false;
}

// --- Colour ---------------------------------------------------------------------

/// An H.273 colour code and the Core Media name for it.
struct ColourCodeName {
    std::uint16_t code;
    CFStringRef   name;
};

/// The name `names` gives `code`, or null for a code Core Media has no name for.
template <std::size_t Count>
CFStringRef NameOf(const ColourCodeName (&names)[Count], std::uint16_t code)
{
    for (const ColourCodeName& entry : names) {
        if (entry.code == code) return entry.name;
    }
    return nullptr;
}

CFStringRef PrimariesString(std::uint16_t code)
{
    static const ColourCodeName kPrimaries[] = {
        { 1, kCMFormatDescriptionColorPrimaries_ITU_R_709_2 },
        { 5, kCMFormatDescriptionColorPrimaries_EBU_3213 },
        { 6, kCMFormatDescriptionColorPrimaries_SMPTE_C },
        { 7, kCMFormatDescriptionColorPrimaries_SMPTE_C },
        { 9, kCMFormatDescriptionColorPrimaries_ITU_R_2020 },
        { 11, kCMFormatDescriptionColorPrimaries_DCI_P3 },
        { 12, kCMFormatDescriptionColorPrimaries_P3_D65 },
    };
    return NameOf(kPrimaries, code);
}

CFStringRef TransferString(std::uint16_t code)
{
    static const ColourCodeName kTransfers[] = {
        { 1, kCMFormatDescriptionTransferFunction_ITU_R_709_2 },
        { 6, kCMFormatDescriptionTransferFunction_ITU_R_709_2 },
        { 14, kCMFormatDescriptionTransferFunction_ITU_R_709_2 },
        { 15, kCMFormatDescriptionTransferFunction_ITU_R_709_2 },
        { 7, kCMFormatDescriptionTransferFunction_SMPTE_240M_1995 },
        { 8, kCMFormatDescriptionTransferFunction_Linear },
        { 16, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ },
        { 18, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG },
    };
    return NameOf(kTransfers, code);
}

CFStringRef MatrixString(std::uint16_t code)
{
    static const ColourCodeName kMatrices[] = {
        { 1, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 },
        { 5, kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4 },
        { 6, kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4 },
        { 7, kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995 },
        { 9, kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 },
        { 10, kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 },
    };
    return NameOf(kMatrices, code);
}

/// The colour a VP9 header's color_space code names, as H.273 codes.
ColourDescription ColourFromVp9(const Vp9FrameHeader& header)
{
    ColourDescription colour;
    colour.source    = ColourDescription::Source::CodecConfig;
    colour.fullRange = header.fullRange;
    switch (header.colourSpace) {
    case 1: colour.primaries = 5; colour.transfer = 6; colour.matrix = 5; break;   // BT.601
    case 2: colour.primaries = 1; colour.transfer = 1; colour.matrix = 1; break;   // BT.709
    case 3: colour.primaries = 6; colour.transfer = 6; colour.matrix = 6; break;   // SMPTE-170
    case 4: colour.primaries = 7; colour.transfer = 7; colour.matrix = 7; break;   // SMPTE-240
    case 5: colour.primaries = 9; colour.transfer = 14; colour.matrix = 9; break;  // BT.2020
    case 7: colour.primaries = 1; colour.transfer = 13; colour.matrix = 0; break;  // sRGB
    default: colour.source = ColourDescription::Source::None; break;
    }
    return colour;
}

/// The colour the stream declares, if it declares any: the container's, else the
/// configuration record's, else the VP9 header's.
ColourDescription ColourOf(const VideoStreamInfo& info, const Vp9FrameHeader* vp9)
{
    if (info.colour.present()) return info.colour;
    if (vp9 != nullptr && vp9->hasColourConfig) return ColourFromVp9(*vp9);
    return ColourDescription {};
}

void AddColourExtensions(NSMutableDictionary* extensions, const ColourDescription& colour)
{
    if (! colour.present()) return;
    if (CFStringRef primaries = PrimariesString(colour.primaries)) {
        extensions[(__bridge NSString*)kCMFormatDescriptionExtension_ColorPrimaries] = (__bridge NSString*)primaries;
    }
    if (CFStringRef transfer = TransferString(colour.transfer)) {
        extensions[(__bridge NSString*)kCMFormatDescriptionExtension_TransferFunction] = (__bridge NSString*)transfer;
    }
    if (CFStringRef matrix = MatrixString(colour.matrix)) {
        extensions[(__bridge NSString*)kCMFormatDescriptionExtension_YCbCrMatrix] = (__bridge NSString*)matrix;
    }
    if (colour.fullRange) extensions[(__bridge NSString*)kCMFormatDescriptionExtension_FullRangeVideo] = @YES;
}

void AddHdrMetadataExtensions(NSMutableDictionary* extensions, const VideoStreamInfo& info)
{
    if (info.masteringDisplayColorVolume) {
        const auto& mdcv = *info.masteringDisplayColorVolume;
        CFDataRef   data = CFDataCreate(kCFAllocatorDefault, mdcv.data(), static_cast<CFIndex>(mdcv.size()));
        if (data != nullptr) {
            extensions[(__bridge NSString*)kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = (__bridge NSData*)data;
            CFRelease(data);
        }
    }
    if (info.contentLightLevelInfo) {
        const auto& clli = *info.contentLightLevelInfo;
        CFDataRef   data = CFDataCreate(kCFAllocatorDefault, clli.data(), static_cast<CFIndex>(clli.size()));
        if (data != nullptr) {
            extensions[(__bridge NSString*)kCMFormatDescriptionExtension_ContentLightLevelInfo] = (__bridge NSData*)data;
            CFRelease(data);
        }
    }
}

// --- vpcC ------------------------------------------------------------------------

/// A level that covers `width x height`; WebM does not state one and the decoder only needs a plausible value.
std::uint8_t Vp9LevelFor(std::uint32_t width, std::uint32_t height)
{
    const std::uint64_t samples = static_cast<std::uint64_t>(width) * height;
    if (samples <= 2228224) return 41;
    if (samples <= 8912896) return 51;
    return 62;
}

std::vector<std::uint8_t> SynthesizeVpcC(const VideoStreamInfo& info, const Vp9FrameHeader& header,
                                         const ColourDescription& colour)
{
    std::uint8_t chroma = 1;  // 4:2:0, co-located with luma
    if (header.subsamplingX == 1 && header.subsamplingY == 0) chroma = 2;
    else if (header.subsamplingX == 0 && header.subsamplingY == 0) chroma = 3;
    const std::uint32_t width  = header.width != 0 ? header.width : info.codedWidth;
    const std::uint32_t height = header.height != 0 ? header.height : info.codedHeight;
    return {
        1, 0, 0, 0,  // version 1, flags 0
        header.profile,
        Vp9LevelFor(width, height),
        static_cast<std::uint8_t>((header.bitDepth << 4) | (chroma << 1) | (colour.fullRange ? 1 : 0)),
        static_cast<std::uint8_t>(colour.present() ? colour.primaries : 2),
        static_cast<std::uint8_t>(colour.present() ? colour.transfer : 2),
        static_cast<std::uint8_t>(colour.present() ? colour.matrix : 2),
        0, 0,  // no codec initialization data
    };
}

// --- In-band parameter sets ----------------------------------------------------

struct NalUnit {
    const std::uint8_t* data;
    std::size_t         size;
};

/// The NAL units of a length-prefixed sample (`lengthSize` bytes of big-endian size before each).
std::vector<NalUnit> NalUnitsOf(const std::uint8_t* sample, std::size_t size, unsigned lengthSize)
{
    std::vector<NalUnit> units;
    if (lengthSize < 1 || lengthSize > 4) return units;
    std::size_t at = 0;
    while (at + lengthSize <= size) {
        std::size_t length = 0;
        for (unsigned index = 0; index < lengthSize; ++index) length = (length << 8) | sample[at + index];
        at += lengthSize;
        if (length == 0 || length > size - at) break;
        units.push_back({ sample + at, length });
        at += length;
    }
    return units;
}

/// Whether the avcC record lists no sequence parameter set.
bool AvcCWithoutParameterSets(const std::vector<std::uint8_t>& config)
{
    return config.size() < 7 || (config[5] & 0x1FU) == 0;
}

/// Whether the hvcC record lists no parameter-set array.
bool HvcCWithoutParameterSets(const std::vector<std::uint8_t>& config)
{
    return config.size() < 23 || config[22] == 0;
}

// --- Pixel format ----------------------------------------------------------------

std::uint32_t PixelFormatFor(std::uint8_t bitDepth, bool fullRange)
{
    if (bitDepth == 10) {
        return fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                         : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    }
    return fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                     : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
}

/// Takes over the one retained reference `ref` carries.
FormatDescription Adopt(CMVideoFormatDescriptionRef ref)
{
    return FormatDescription(const_cast<void*>(static_cast<const void*>(ref)));
}

NSData* DataOf(const std::vector<std::uint8_t>& bytes)
{
    return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

FormatDescription Create(CMVideoCodecType codec, const VideoStreamInfo& info, NSDictionary* extensions)
{
    CMVideoFormatDescriptionRef description = nullptr;
    const OSStatus status = CMVideoFormatDescriptionCreate(
        kCFAllocatorDefault, codec, static_cast<int32_t>(info.codedWidth), static_cast<int32_t>(info.codedHeight),
        (__bridge CFDictionaryRef)extensions, &description);
    if (status != noErr || description == nullptr) return {};
    return Adopt(description);
}

/// Whether the coded size is one this layer describes: both sides from 1 to 65535.
bool UsablePictureSize(const VideoStreamInfo& info)
{
    return info.codedWidth != 0 && info.codedHeight != 0 && info.codedWidth <= 65535 && info.codedHeight <= 65535;
}

// --- Codec choice ----------------------------------------------------------------

struct KnownCodec {
    std::uint32_t    fourcc;
    CMVideoCodecType codec;
};

/// The sample entries this layer decodes, and the decoder each one names.
constexpr KnownCodec kKnownCodecs[] = {
    { FourCC('a', 'v', 'c', '1'), kCMVideoCodecType_H264 }, { FourCC('a', 'v', 'c', '3'), kCMVideoCodecType_H264 },
    { FourCC('h', 'v', 'c', '1'), kCMVideoCodecType_HEVC }, { FourCC('h', 'e', 'v', '1'), kCMVideoCodecType_HEVC },
    { FourCC('a', 'v', '0', '1'), kCMVideoCodecType_AV1 },  { FourCC('v', 'p', '0', '9'), kCMVideoCodecType_VP9 },
};

/// The decoder \`fourcc\` names, or the refusal of a codec this layer does not decode.
CodecChoice CodecOf(std::uint32_t fourcc)
{
    for (const KnownCodec& known : kKnownCodecs) {
        if (known.fourcc == fourcc) return CodecChoice { known.codec, 8, {} };
    }
    if (fourcc == FourCC('v', 'p', '0', '8')) return CodecChoice { 0, 8, "VP8 video" };
    return CodecChoice { 0, 8, "video codec '" + FourCCString(fourcc) + "'" };
}

std::string ChromaRefusal(ChromaSubsampling chroma)
{
    if (chroma == ChromaSubsampling::Yuv422) return "4:2:2 chroma video";
    if (chroma == ChromaSubsampling::Yuv444) return "4:4:4 chroma video";
    return {};
}

/// The depth the stream states: the container's, else the VP9 key frame header's, else 8.
std::uint8_t BitDepthOf(const VideoStreamInfo& info, const Vp9FrameHeader* vp9)
{
    if (info.bitDepth != 0) return info.bitDepth;
    if (vp9 == nullptr || ! vp9->hasColourConfig) return 8;
    return vp9->bitDepth != 0 ? vp9->bitDepth : std::uint8_t { 8 };
}

/// Why this Mac has no decoder for \`codec\`; empty when it has one.
std::string DecoderRefusal(CMVideoCodecType codec)
{
    if (codec == kCMVideoCodecType_VP9) {
        // VP9 comes from a supplemental decoder that has to be registered once.
        static std::once_flag registered;
        std::call_once(registered, [] { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9); });
        if (! VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)) return "VP9 video has no decoder on this Mac";
    }
    // Only hardware decoding: a software AV1 decoder would be a cost the
    // wallpaper never agreed to.
    if (codec == kCMVideoCodecType_AV1 && ! VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
        return "AV1 video needs a Mac with an AV1 hardware decoder (M3 or later)";
    }
    return {};
}

// --- Describing the stream --------------------------------------------------------

/// What describing a stream reads: the stream, its first key frame, the colour it
/// declares and the extensions its description carries.
struct DescribeRequest {
    const VideoStreamInfo&   info;
    const Vp9FrameHeader*    vp9;
    const std::uint8_t*      firstSample;
    std::size_t              firstSampleSize;
    const ColourDescription& colour;
    NSMutableDictionary*     extensions;
};

struct ParameterSets {
    std::vector<const std::uint8_t*> pointers;
    std::vector<std::size_t>         sizes;
    bool                             haveSequenceSet = false;
};

/// How a codec's first key frame carries the parameter sets its record leaves
/// out (avc3, hev1), and what is said when they are missing or refused.
struct InBandParameterSets {
    /// The record byte whose low two bits are the NAL unit length size minus one.
    std::size_t lengthSizeAt;
    /// A NAL unit's type is (first byte >> typeShift) & typeMask.
    unsigned typeShift;
    unsigned typeMask;
    unsigned firstSet;
    unsigned lastSet;
    unsigned sequenceSet;
    OSStatus (*create)(const ParameterSets& sets, int lengthSize, NSDictionary* extensions,
                       CMVideoFormatDescriptionRef* created);
    const char* noParameterSets;
    const char* refused;
};

/// The parameter sets in the first key frame, in their order.
ParameterSets CollectParameterSets(const DescribeRequest& request, unsigned lengthSize, const InBandParameterSets& rules)
{
    ParameterSets sets;
    for (const NalUnit& unit : NalUnitsOf(request.firstSample, request.firstSampleSize, lengthSize)) {
        const unsigned type = (static_cast<unsigned>(unit.data[0]) >> rules.typeShift) & rules.typeMask;
        if (type < rules.firstSet || type > rules.lastSet) continue;
        sets.pointers.push_back(unit.data);
        sets.sizes.push_back(unit.size);
        sets.haveSequenceSet = sets.haveSequenceSet || type == rules.sequenceSet;
    }
    return sets;
}

OSStatus CreateFromH264ParameterSets(const ParameterSets& sets, int lengthSize, NSDictionary*,
                                     CMVideoFormatDescriptionRef* created)
{
    return CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, sets.pointers.size(), sets.pointers.data(),
                                                               sets.sizes.data(), lengthSize, created);
}

OSStatus CreateFromHevcParameterSets(const ParameterSets& sets, int lengthSize, NSDictionary* extensions,
                                     CMVideoFormatDescriptionRef* created)
{
    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, sets.pointers.size(), sets.pointers.data(),
                                                               sets.sizes.data(), lengthSize,
                                                               (__bridge CFDictionaryRef)extensions, created);
}

/// avc3: sequence (7) and picture (8) parameter sets. Core Media builds the
/// description from them alone; the colour and HDR extensions are not passed.
constexpr InBandParameterSets kH264InBand {
    4, 0, 0x1FU, 7, 8, 7, CreateFromH264ParameterSets,
    "the H.264 stream carries no parameter sets, in its record or its first key frame",
    "the H.264 parameter sets in the first key frame were refused",
};

/// hev1: video (32), sequence (33) and picture (34) parameter sets, with the
/// colour and HDR extensions beside them.
constexpr InBandParameterSets kHevcInBand {
    21, 1, 0x3FU, 32, 34, 33, CreateFromHevcParameterSets,
    "the HEVC stream carries no parameter sets, in its record or its first key frame",
    "the HEVC parameter sets in the first key frame were refused",
};

bool DescribeInBand(const DescribeRequest& request, const InBandParameterSets& rules, FormatDescription* description,
                    std::string* whyNot)
{
    const unsigned      lengthSize = (request.info.codecConfig[rules.lengthSizeAt] & 0x03U) + 1U;
    const ParameterSets sets       = CollectParameterSets(request, lengthSize, rules);
    if (! sets.haveSequenceSet) return Broken(whyNot, rules.noParameterSets);
    CMVideoFormatDescriptionRef created = nullptr;
    if (rules.create(sets, static_cast<int>(lengthSize), request.extensions, &created) != noErr || created == nullptr) {
        return Broken(whyNot, rules.refused);
    }
    *description = Adopt(created);
    return true;
}

/// A description of the configuration record, as the sample description atom \`atom\`.
FormatDescription DescribeRecord(CMVideoCodecType codec, const DescribeRequest& request, NSString* atom,
                                 const std::vector<std::uint8_t>& record)
{
    request.extensions[(__bridge NSString*)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] =
        @{ atom : DataOf(record) };
    return Create(codec, request.info, request.extensions);
}

bool DescribeH264(const DescribeRequest& request, FormatDescription* description, std::string* whyNot)
{
    const std::vector<std::uint8_t>& record = request.info.codecConfig;
    if (request.info.configFourcc != kAvcC || record.size() < 7) {
        return Broken(whyNot, "the H.264 stream has no usable avcC record");
    }
    // avc3: parameter sets travel in the first key frame.
    if (AvcCWithoutParameterSets(record)) return DescribeInBand(request, kH264InBand, description, whyNot);
    *description = DescribeRecord(kCMVideoCodecType_H264, request, @"avcC", record);
    return true;
}

bool DescribeHevc(const DescribeRequest& request, FormatDescription* description, std::string* whyNot)
{
    const std::vector<std::uint8_t>& record = request.info.codecConfig;
    if (request.info.configFourcc != kHvcC || record.size() < 23) {
        return Broken(whyNot, "the HEVC stream has no usable hvcC record");
    }
    // hev1: parameter sets travel in the first key frame.
    if (HvcCWithoutParameterSets(record)) return DescribeInBand(request, kHevcInBand, description, whyNot);
    *description = DescribeRecord(kCMVideoCodecType_HEVC, request, @"hvcC", record);
    return true;
}

bool DescribeAv1(const DescribeRequest& request, FormatDescription* description, std::string* whyNot)
{
    const std::vector<std::uint8_t>& record = request.info.codecConfig;
    if (request.info.configFourcc != kAv1C || record.size() < 4) {
        return Broken(whyNot, "the AV1 stream has no usable av1C record");
    }
    *description = DescribeRecord(kCMVideoCodecType_AV1, request, @"av1C", record);
    return true;
}

/// VP9 in MP4 has a vpcC record; WebM has none, so one is made from the first key frame's header.
bool DescribeVp9(const DescribeRequest& request, FormatDescription* description, std::string* whyNot)
{
    const VideoStreamInfo& info = request.info;
    if (info.configFourcc == kVpcC && ! info.codecConfig.empty()) {
        *description = DescribeRecord(kCMVideoCodecType_VP9, request, @"vpcC", info.codecConfig);
        return true;
    }
    if (request.vp9 == nullptr || ! request.vp9->hasColourConfig) {
        return Broken(whyNot, "the VP9 stream's profile and colour could not be read from its first key frame");
    }
    *description = DescribeRecord(kCMVideoCodecType_VP9, request, @"vpcC", SynthesizeVpcC(info, *request.vp9, request.colour));
    return true;
}

bool Describe(CMVideoCodecType codec, const DescribeRequest& request, FormatDescription* description, std::string* whyNot)
{
    switch (codec) {
    case kCMVideoCodecType_H264: return DescribeH264(request, description, whyNot);
    case kCMVideoCodecType_HEVC: return DescribeHevc(request, description, whyNot);
    case kCMVideoCodecType_AV1: return DescribeAv1(request, description, whyNot);
    case kCMVideoCodecType_VP9: return DescribeVp9(request, description, whyNot);
    default: return true;
    }
}

/// The colour and HDR metadata extensions of the stream's description.
NSMutableDictionary* ColourAndHdrExtensions(const VideoStreamInfo& info, const ColourDescription& colour)
{
    NSMutableDictionary* extensions = [NSMutableDictionary dictionary];
    AddColourExtensions(extensions, colour);
    AddHdrMetadataExtensions(extensions, info);
    return extensions;
}

/// The container's colour wins; with none the stream's own parameter sets or
/// sequence header say. Asking for video range on a full-range stream would
/// have VideoToolbox squeeze 0-255 into 16-235 (VP9 states it in the colour
/// already taken from the record or the key frame header).
bool FullRangeOf(const DescribeRequest& request, CMVideoCodecType codec, const FormatDescription& description)
{
    if (request.colour.present()) return request.colour.fullRange;
    if (codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC) {
        return ParameterSetsStateFullRange(static_cast<CMVideoFormatDescriptionRef>(description.get()), codec);
    }
    if (codec == kCMVideoCodecType_AV1) return Av1StatesFullRange(request.info, request.firstSample, request.firstSampleSize);
    return false;
}

} // namespace

ChromaSubsampling ChromaSubsamplingOf(const VideoStreamInfo& info, const Vp9FrameHeader* vp9)
{
    switch (info.configFourcc) {
    case kAvcC: return AvcChroma(info.codecConfig);
    case kHvcC: return HvcChroma(info.codecConfig);
    case kAv1C: return Av1Chroma(info.codecConfig);
    case kVpcC: return VpcChroma(info.codecConfig);
    default: break;
    }
    if (vp9 != nullptr && vp9->hasColourConfig) {
        if (vp9->subsamplingX == 1 && vp9->subsamplingY == 1) return ChromaSubsampling::Yuv420;
        if (vp9->subsamplingX == 1 && vp9->subsamplingY == 0) return ChromaSubsampling::Yuv422;
        if (vp9->subsamplingX == 0 && vp9->subsamplingY == 0) return ChromaSubsampling::Yuv444;
    }
    return ChromaSubsampling::Unknown;
}

CodecChoice ChooseCodec(const VideoStreamInfo& info, const Vp9FrameHeader* vp9)
{
    CodecChoice choice = CodecOf(info.codecFourcc);
    if (! choice.refusal.empty()) return choice;
    choice.refusal = ChromaRefusal(ChromaSubsamplingOf(info, vp9));
    if (! choice.refusal.empty()) return choice;
    choice.bitDepth = BitDepthOf(info, vp9);
    if (choice.bitDepth != 8 && choice.bitDepth != 10) {
        choice.refusal = std::to_string(choice.bitDepth) + "-bit video";
        return choice;
    }
    choice.refusal = DecoderRefusal(choice.codecType);
    return choice;
}

bool MakeStreamFormat(const VideoStreamInfo& info, const Vp9FrameHeader* vp9, const std::uint8_t* firstSample,
                      std::size_t firstSampleSize, StreamFormat* out, std::string* whyNot)
{
    if (out == nullptr) return Broken(whyNot, "no output");
    *out = StreamFormat {};
    if (! UsablePictureSize(info)) return Broken(whyNot, "the video has no usable picture size");

    @autoreleasepool {
        const CodecChoice choice = ChooseCodec(info, vp9);
        if (! choice.refusal.empty()) return Refuse(whyNot, choice.refusal);

        const ColourDescription colour = ColourOf(info, vp9);
        const DescribeRequest   request { info, vp9, firstSample, firstSampleSize, colour,
                                          ColourAndHdrExtensions(info, colour) };
        FormatDescription description;
        if (! Describe(choice.codecType, request, &description, whyNot)) return false;
        if (! description) return Broken(whyNot, "Core Media refused the stream's codec description");

        out->fullRange   = FullRangeOf(request, choice.codecType, description);
        out->description = std::move(description);
        out->codecType   = choice.codecType;
        out->bitDepth    = choice.bitDepth;
        out->pixelFormat = PixelFormatFor(choice.bitDepth, out->fullRange);
    }
    return true;
}

} // namespace wallpaper::media::apple
