#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreImage/CoreImage.h>
#import <CoreMediaIO/CMIOHardware.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>
#import <ImageIO/ImageIO.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

#ifndef CAMDECK_VERSION
#define CAMDECK_VERSION "1.2.0"
#endif

static const NSUInteger kStabilizeFrames = 6;
static const NSTimeInterval kStabilizeMaxWindow = 0.65;

static AVCaptureDeviceType external_camera_type(void) {
    if (@available(macOS 14.0, *)) {
        return AVCaptureDeviceTypeExternal;
    }
    return AVCaptureDeviceTypeExternalUnknown;
}

static NSArray<AVCaptureDevice *> *cameras(void) {
    return [AVCaptureDeviceDiscoverySession
               discoverySessionWithDeviceTypes:@[
                   external_camera_type(),
                   AVCaptureDeviceTypeBuiltInWideAngleCamera,
               ]
                                     mediaType:AVMediaTypeVideo
                                      position:AVCaptureDevicePositionUnspecified]
        .devices;
}

static AVCaptureDevice *find_camera(NSArray<AVCaptureDevice *> *devices, NSString *name) {
    AVCaptureDeviceType externalType = external_camera_type();
    for (AVCaptureDevice *device in devices) {
        if (name.length ? [device.localizedName localizedCaseInsensitiveContainsString:name]
                        : [device.deviceType isEqualToString:externalType]) {
            return device;
        }
    }
    return name.length ? nil : devices.firstObject;
}

static NSString *resolution(AVCaptureDeviceFormat *format) {
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    return [NSString stringWithFormat:@"%dx%d", size.width, size.height];
}

static BOOL supports_fps(AVCaptureDeviceFormat *format, double fps) {
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        if (range.minFrameRate - 0.001 <= fps && fps <= range.maxFrameRate + 0.001) return YES;
    }
    return NO;
}

static NSArray<NSNumber *> *frame_rates(AVCaptureDevice *device, NSString *size) {
    NSMutableSet<NSNumber *> *rates = [NSMutableSet set];
    for (AVCaptureDeviceFormat *format in device.formats) {
        if (![resolution(format) isEqualToString:size]) continue;
        for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
            [rates addObject:@(round(range.minFrameRate * 1000) / 1000)];
            [rates addObject:@(round(range.maxFrameRate * 1000) / 1000)];
        }
        for (NSNumber *candidate in @[ @15, @24, @25, @30, @50, @60, @120 ]) {
            if (supports_fps(format, candidate.doubleValue)) [rates addObject:candidate];
        }
    }
    return [[rates allObjects] sortedArrayUsingSelector:@selector(compare:)];
}

static AVCaptureDeviceFormat *select_format(AVCaptureDevice *device, NSString *size, double fps) {
    AVCaptureDeviceFormat *best = nil;
    for (AVCaptureDeviceFormat *format in device.formats) {
        if (![resolution(format) isEqualToString:size] || !supports_fps(format, fps)) continue;
        if (format == device.activeFormat) return format;
        if (!best || CMFormatDescriptionGetMediaSubType(format.formatDescription) ==
                         kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            best = format;
        }
    }
    return best;
}

// ============================================================================
// UVC 1.x Hardware Control (IOKit)
// ============================================================================

typedef enum { CameraTerminal = 2, ProcessingUnit = 5 } UnitType;

typedef struct {
    const char *key;
    const char *label;
    UnitType type;
    uint8_t bit, selector, length;
    BOOL signedValue;
    double scale;
} UVCSpec;

static const UVCSpec specs[] = {
    {"exposure_mode", "曝光模式", CameraTerminal, 1, 0x02, 1, NO, 1},
    {"exposure_ms", "曝光时间（ms）", CameraTerminal, 3, 0x04, 4, NO, 0.1},
    {"gain", "增益", ProcessingUnit, 9, 0x04, 2, NO, 1},
    {"brightness", "亮度", ProcessingUnit, 0, 0x02, 2, YES, 1},
    {"contrast", "对比度", ProcessingUnit, 1, 0x03, 2, NO, 1},
    {"saturation", "饱和度", ProcessingUnit, 3, 0x07, 2, NO, 1},
    {"sharpness", "锐度", ProcessingUnit, 4, 0x08, 2, NO, 1},
    {"gamma", "伽马", ProcessingUnit, 5, 0x09, 2, NO, 1},
    {"wb_mode", "白平衡模式", ProcessingUnit, 12, 0x0b, 1, NO, 1},
    {"color_temp_k", "色温（K）", ProcessingUnit, 6, 0x0a, 2, NO, 1},
    {"focus_mode", "对焦模式", CameraTerminal, 17, 0x08, 1, NO, 1},
    {"focus_pos", "焦点位置", CameraTerminal, 5, 0x06, 2, NO, 1},
};

typedef struct {
    uint8_t unit, interfaceNumber;
    const UVCSpec *spec;
} UVCAddress;

@interface CameraControl : NSObject
@property UVCAddress address;
@property int64_t current, minimum, maximum, step, defaultValue;
@property BOOL writable, hasDefault;
@property NSDictionary<NSNumber *, NSString *> *choices;
@end
@implementation CameraControl
@end

typedef IOUSBDeviceInterface320 **USBDevice;
enum {
    SetCurrent = 0x01,
    GetCurrent = 0x81,
    GetMinimum = 0x82,
    GetMaximum = 0x83,
    GetResolution = 0x84,
    GetInfo = 0x86,
    GetDefault = 0x87
};

static USBDevice open_usb(AVCaptureDevice *device) {
    if (![device.uniqueID hasPrefix:@"0x"]) return NULL;
    unsigned long long uid = 0;
    NSScanner *scanner = [NSScanner scannerWithString:device.uniqueID];
    if (![scanner scanHexLongLong:&uid] || !scanner.isAtEnd) return NULL;
    NSNumber *location = @((uint32_t)(uid >> 32));
    NSNumber *vendor = @((uint16_t)(uid >> 16));
    NSNumber *product = @((uint16_t)uid);
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                     &iterator) != kIOReturnSuccess) {
        return NULL;
    }
    USBDevice usb = NULL;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        NSNumber *port = CFBridgingRelease(
            IORegistryEntryCreateCFProperty(service, CFSTR("locationID"), NULL, 0));
        NSNumber *vid = CFBridgingRelease(
            IORegistryEntryCreateCFProperty(service, CFSTR("idVendor"), NULL, 0));
        NSNumber *pid = CFBridgingRelease(
            IORegistryEntryCreateCFProperty(service, CFSTR("idProduct"), NULL, 0));
        if ([port isEqual:location] && [vid isEqual:vendor] && [pid isEqual:product]) {
            IOCFPlugInInterface **plugin = NULL;
            SInt32 score = 0;
            IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID,
                                              kIOCFPlugInInterfaceID, &plugin, &score);
            if (plugin) {
                (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320),
                                          (LPVOID *)&usb);
                IODestroyPlugInInterface(plugin);
            }
        }
        IOObjectRelease(service);
        if (usb) break;
    }
    IOObjectRelease(iterator);
    if (usb && (*usb)->USBDeviceOpen(usb) != kIOReturnSuccess) {
        (*usb)->Release(usb);
        return NULL;
    }
    return usb;
}

static void close_usb(USBDevice usb) {
    (*usb)->USBDeviceClose(usb);
    (*usb)->Release(usb);
}

static BOOL transfer(USBDevice usb, UVCAddress address, uint8_t code, int64_t *value) {
    UInt8 data[4] = {0};
    uint16_t length = code == GetInfo ? 1 : address.spec->length;
    BOOL write = code == SetCurrent;
    if (write) {
        uint32_t raw = (uint32_t)*value;
        for (unsigned i = 0; i < length; i++) data[i] = (UInt8)(raw >> (8 * i));
    }
    IOUSBDevRequestTO request = {
        .bmRequestType = write ? 0x21 : 0xa1,
        .bRequest = code,
        .wValue = address.spec->selector << 8,
        .wIndex = (address.unit << 8) | address.interfaceNumber,
        .wLength = length,
        .pData = data,
        .noDataTimeout = 300,
        .completionTimeout = 500,
    };
    if ((*usb)->DeviceRequestTO(usb, &request) != kIOReturnSuccess ||
        (!write && request.wLenDone != length)) {
        return NO;
    }
    if (!write) {
        uint32_t raw = 0;
        for (unsigned i = 0; i < length; i++) raw |= ((uint32_t)data[i]) << (8 * i);
        *value = address.spec->signedValue && code != GetInfo ? (int64_t)(int16_t)raw
                                                              : (int64_t)raw;
    }
    return YES;
}

static NSDictionary<NSNumber *, NSString *> *control_choices(USBDevice usb, UVCAddress address,
                                                             int64_t current) {
    const UVCSpec *spec = address.spec;
    if (spec == &specs[0]) {
        int64_t modes = 0;
        if (!transfer(usb, address, GetResolution, &modes)) modes = current;
        modes |= current;
        NSMutableDictionary *choices = [NSMutableDictionary dictionary];
        NSDictionary *names = @{
            @1 : @"手动",
            @2 : @"自动",
            @4 : @"快门优先",
            @8 : @"光圈优先（自动快门）"
        };
        for (NSNumber *mode in names) {
            if (modes & mode.intValue) choices[mode] = names[mode];
        }
        return choices;
    }
    if (spec->length == 1) return @{@0 : @"手动", @1 : @"自动"};
    return nil;
}

static CameraControl *read_control(USBDevice usb, UVCAddress address) {
    int64_t info = 0, current = 0, minimum = 0, maximum = 0, step = 1, defVal = 0;
    if (!transfer(usb, address, GetInfo, &info) || !(info & 1) ||
        !transfer(usb, address, GetCurrent, &current)) {
        return nil;
    }
    CameraControl *control = [CameraControl new];
    control.address = address;
    control.current = current;
    control.choices = control_choices(usb, address, current);
    control.writable = (info & 2) && !(info & 4);
    control.hasDefault = transfer(usb, address, GetDefault, &defVal);
    control.defaultValue = defVal;
    if (!control.choices) {
        if (!transfer(usb, address, GetMinimum, &minimum) ||
            !transfer(usb, address, GetMaximum, &maximum) || maximum < minimum) {
            return nil;
        }
        transfer(usb, address, GetResolution, &step);
        control.minimum = minimum;
        control.maximum = maximum;
        control.step = MAX(1, step);
    }
    return control;
}

static NSArray<CameraControl *> *read_controls(AVCaptureDevice *device) {
    USBDevice usb = open_usb(device);
    if (!usb) return @[];
    NSMutableDictionary<NSNumber *, CameraControl *> *controls = [NSMutableDictionary dictionary];
    IOUSBConfigurationDescriptorPtr config = NULL;
    UInt8 configurationValue = 0, count = 0;
    (*usb)->GetConfiguration(usb, &configurationValue);
    (*usb)->GetNumberOfConfigurations(usb, &count);
    for (UInt8 i = 0; i < count; i++) {
        if ((*usb)->GetConfigurationDescriptorPtr(usb, i, &config) == kIOReturnSuccess && config &&
            config->bConfigurationValue == configurationValue) {
            break;
        }
        config = NULL;
    }
    if (config) {
        const uint8_t *bytes = (const uint8_t *)config;
        size_t length = USBToHostWord(config->wTotalLength);
        int controlInterface = -1;
        for (size_t offset = 0; offset + 2 <= length; offset += bytes[offset]) {
            const uint8_t *d = bytes + offset;
            if (d[0] < 2 || offset + d[0] > length) break;
            if (d[1] == 4 && d[0] >= 9) {
                controlInterface = (d[5] == 14 && d[6] == 1 && d[3] == 0) ? d[2] : -1;
            }
            if (controlInterface < 0 || d[1] != 0x24 || d[0] < 4) continue;
            int bitmap = 0, bitmapLength = 0;
            if (d[2] == CameraTerminal && d[0] >= 15 && d[4] == 1 && d[5] == 2) {
                bitmap = 15;
                bitmapLength = d[14];
            } else if (d[2] == ProcessingUnit && d[0] >= 8) {
                bitmap = 8;
                bitmapLength = d[7];
            }
            if (!bitmapLength || bitmap + bitmapLength > d[0]) continue;
            for (NSUInteger i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
                const UVCSpec *spec = &specs[i];
                if (controls[@(i)] || spec->type != d[2] || spec->bit / 8 >= bitmapLength ||
                    !(d[bitmap + spec->bit / 8] & (1 << (spec->bit % 8)))) {
                    continue;
                }
                UVCAddress address = {d[3], (uint8_t)controlInterface, spec};
                CameraControl *control = read_control(usb, address);
                if (control) controls[@(i)] = control;
            }
        }
    }
    if (controls[@0] && controls[@0].current != 1) controls[@1].writable = NO;
    if (controls[@8].current == 1) controls[@9].writable = NO;
    if (controls[@10].current == 1) controls[@11].writable = NO;
    close_usb(usb);
    NSMutableArray<CameraControl *> *result = [NSMutableArray array];
    for (NSNumber *key in [[controls allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [result addObject:controls[key]];
    }
    return result;
}

static NSString *control_value(CameraControl *control, int64_t value) {
    NSString *choice = control.choices[@(value)];
    return choice ?: [NSString stringWithFormat:@"%.10g", value * control.address.spec->scale];
}

static NSString *write_control(AVCaptureDevice *device, CameraControl *control, int64_t value) {
    USBDevice usb = open_usb(device);
    if (!usb) return @"无法打开 USB 摄像头。";
    CameraControl *current = read_control(usb, control.address);
    NSString *error = nil;
    if (!current.writable) {
        error = @"设备当前禁止写入。请先切换对应模式为「手动」。";
    } else if (current.choices ? !current.choices[@(value)]
                               : value < current.minimum || value > current.maximum ||
                                     (value - current.minimum) % current.step != 0) {
        error = @"数值超出设备当前支持的范围或步进。";
    } else {
        int64_t actual = 0;
        if (!transfer(usb, control.address, SetCurrent, &value)) {
            error = @"摄像头拒绝了设置。";
        } else if (!transfer(usb, control.address, GetCurrent, &actual)) {
            error = @"已发送设置，设备的实际数值暂时无法读回。";
        } else if (actual != value) {
            error = [@"摄像头读回值为 " stringByAppendingString:control_value(control, actual)];
        }
    }
    close_usb(usb);
    return error;
}

static void apply_control_map(AVCaptureDevice *device, NSDictionary<NSString *, NSNumber *> *map) {
    NSArray<CameraControl *> *controls = read_controls(device);
    if (!controls.count) return;
    USBDevice usb = open_usb(device);
    if (!usb) return;
    // Pass 1: apply mode switches (length == 1) first so dependent numeric controls unlock.
    for (int pass = 0; pass < 2; pass++) {
        for (CameraControl *control in controls) {
            BOOL isMode = (control.address.spec->length == 1);
            if ((pass == 0 && !isMode) || (pass == 1 && isMode)) continue;
            NSString *key = @(control.address.spec->key);
            NSNumber *wanted = map[key];
            if (!wanted) continue;
            int64_t v = wanted.longLongValue;
            transfer(usb, control.address, SetCurrent, &v);
        }
    }
    close_usb(usb);
}

static void reset_controls_to_default(AVCaptureDevice *device) {
    NSArray<CameraControl *> *controls = read_controls(device);
    if (!controls.count) return;
    USBDevice usb = open_usb(device);
    if (!usb) return;
    // Apply numeric defaults first while manual, or mode defaults second.
    for (int pass = 0; pass < 2; pass++) {
        for (CameraControl *control in controls) {
            if (!control.hasDefault) continue;
            BOOL isMode = (control.address.spec->length == 1);
            if ((pass == 0 && isMode) || (pass == 1 && !isMode)) continue;
            int64_t v = control.defaultValue;
            transfer(usb, control.address, SetCurrent, &v);
        }
    }
    close_usb(usb);
}

// ============================================================================
// Sharpness & Inter-Frame Motion Analyzer (Direct CVPixelBuffer Luma Access)
// ============================================================================

@interface FrameMetrics : NSObject
@property double sharpness;
@property double motion;
@end
@implementation FrameMetrics
@end

@interface FrameAnalyzer : NSObject {
    uint8_t _prevThumb[24 * 18];
    BOOL _hasPrev;
}
- (FrameMetrics *)analyze:(CMSampleBufferRef)sample;
- (void)reset;
@end

@implementation FrameAnalyzer
- (void)reset {
    _hasPrev = NO;
}

static inline uint8_t sample_luma(const uint8_t *base, size_t bpr, OSType fmt, size_t x, size_t y) {
    if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
        return base[y * bpr + x];
    }
    if (fmt == kCVPixelFormatType_422YpCbCr8) {  // 2vuy: U Y0 V Y1
        return base[y * bpr + x * 2 + 1];
    }
    if (fmt == kCVPixelFormatType_422YpCbCr8_yuvs) {  // yuvs: Y0 U Y1 V
        return base[y * bpr + x * 2];
    }
    if (fmt == kCVPixelFormatType_32BGRA) {
        const uint8_t *p = base + y * bpr + x * 4;
        return (uint8_t)((p[2] * 77 + p[1] * 150 + p[0] * 29) >> 8);
    }
    return base[y * bpr + x];
}

- (FrameMetrics *)analyze:(CMSampleBufferRef)sample {
    FrameMetrics *m = [FrameMetrics new];
    CVImageBufferRef pixels = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (!pixels) return m;

    if (CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return m;
    }

    size_t width = CVPixelBufferGetWidth(pixels);
    size_t height = CVPixelBufferGetHeight(pixels);
    OSType fmt = CVPixelBufferGetPixelFormatType(pixels);
    BOOL planar = CVPixelBufferIsPlanar(pixels);
    const uint8_t *base = planar ? (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixels, 0)
                                 : (const uint8_t *)CVPixelBufferGetBaseAddress(pixels);
    size_t bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
                        : CVPixelBufferGetBytesPerRow(pixels);

    if (base && width >= 16 && height >= 16) {
        // 1. Center 60% ROI sharpness (64x48 strided grid)
        size_t x0 = width / 5, x1 = width - x0;
        size_t y0 = height / 5, y1 = height - y0;
        size_t sx = MAX((size_t)1, (x1 - x0) / 64);
        size_t sy = MAX((size_t)1, (y1 - y0) / 48);
        size_t gw = (x1 - x0 + sx - 1) / sx;
        size_t gh = (y1 - y0 + sy - 1) / sy;

        if (gw >= 3 && gh >= 3 && gw <= 80 && gh <= 64) {
            uint8_t grid[80 * 64];
            for (size_t r = 0; r < gh; r++) {
                size_t y = y0 + r * sy;
                if (y >= height) y = height - 1;
                for (size_t c = 0; c < gw; c++) {
                    size_t x = x0 + c * sx;
                    if (x >= width) x = width - 1;
                    grid[r * gw + c] = sample_luma(base, bpr, fmt, x, y);
                }
            }
            double sum = 0.0, sqSum = 0.0;
            size_t count = (gh - 2) * (gw - 2);
            for (size_t r = 1; r < gh - 1; r++) {
                size_t row = r * gw;
                for (size_t c = 1; c < gw - 1; c++) {
                    size_t p = row + c;
                    int lap = (int)grid[p - gw] + (int)grid[p + gw] + (int)grid[p - 1] +
                              (int)grid[p + 1] - ((int)grid[p] << 2);
                    sum += lap;
                    sqSum += (double)lap * lap;
                }
            }
            double mean = sum / (double)count;
            double var = (sqSum / (double)count) - mean * mean;
            m.sharpness = var > 0.0 ? var : 0.0;
        }

        // 2. 24x18 full-frame thumbnail for inter-frame motion
        uint8_t curr[24 * 18];
        int diffSum = 0;
        for (size_t ty = 0; ty < 18; ty++) {
            size_t y = (ty * height) / 18;
            for (size_t tx = 0; tx < 24; tx++) {
                size_t x = (tx * width) / 24;
                size_t idx = ty * 24 + tx;
                curr[idx] = sample_luma(base, bpr, fmt, x, y);
                if (_hasPrev) diffSum += abs((int)curr[idx] - (int)_prevThumb[idx]);
            }
        }
        if (_hasPrev) {
            m.motion = (double)diffSum / (24.0 * 18.0);
        }
        memcpy(_prevThumb, curr, sizeof(_prevThumb));
        _hasPrev = YES;
    }

    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    return m;
}
@end

// ============================================================================
// Auto-Trigger State Machine (Hands-Free Herb Capture)
// ============================================================================

@interface AutoTrigger : NSObject
@property BOOL moving;
@property NSTimeInterval stableSince;
@property NSTimeInterval lastTrigger;
- (void)reset;
- (BOOL)updateWithMotion:(double)motion now:(NSTimeInterval)now;
@end

@implementation AutoTrigger
- (instancetype)init {
    self = [super init];
    if (self) _lastTrigger = -1e9;
    return self;
}
- (void)reset {
    self.moving = NO;
    self.stableSince = 0;
}
- (BOOL)updateWithMotion:(double)motion now:(NSTimeInterval)now {
    if (now - self.lastTrigger < 1.2) return NO;
    if (!self.moving) {
        if (motion >= 6.0) {
            self.moving = YES;
            self.stableSince = 0;
        }
        return NO;
    }
    if (motion > 2.0) {
        self.stableSince = 0;
        return NO;
    }
    if (self.stableSince == 0) {
        self.stableSince = now;
        return NO;
    }
    if (now - self.stableSince >= 0.65) {
        self.moving = NO;
        self.stableSince = 0;
        self.lastTrigger = now;
        return YES;
    }
    return NO;
}
@end

// ============================================================================
// Frame Monitor & CoreMediaIO Stream
// ============================================================================

@interface FrameMonitor : NSObject
@property(copy) void (^report)(int width, int height, double fps);
@property CMTime start;
@property NSUInteger intervals;
- (void)receive:(CMSampleBufferRef)sample;
@end

@implementation FrameMonitor
- (void)receive:(CMSampleBufferRef)sample {
    CMTime timestamp = CMSampleBufferGetPresentationTimeStamp(sample);
    if (!CMTIME_IS_NUMERIC(timestamp)) return;
    if (!CMTIME_IS_NUMERIC(self.start) || CMTimeCompare(timestamp, self.start) < 0) {
        self.start = timestamp;
        self.intervals = 0;
        return;
    }
    self.intervals++;
    double elapsed = CMTimeGetSeconds(CMTimeSubtract(timestamp, self.start));
    if (elapsed < 1) return;
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    if (description && self.report) {
        CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(description);
        self.report(size.width, size.height, self.intervals / elapsed);
    }
    self.start = timestamp;
    self.intervals = 0;
}
@end

static NSError *capture_error(NSString *message) {
    return [NSError errorWithDomain:@"CamDeck"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey : message}];
}

static CMIOObjectPropertyAddress cmio_property(UInt32 selector, UInt32 scope) {
    return (CMIOObjectPropertyAddress){selector, scope, kCMIOObjectPropertyElementMain};
}

static NSData *cmio_values(CMIOObjectID object, CMIOObjectPropertyAddress property) {
    UInt32 size = 0, used = 0;
    if (CMIOObjectGetPropertyDataSize(object, &property, 0, NULL, &size) || !size) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (CMIOObjectGetPropertyData(object, &property, 0, NULL, size, &used, data.mutableBytes)) {
        return nil;
    }
    data.length = used;
    return data;
}

static CMIODeviceID cmio_camera(AVCaptureDevice *camera) {
    NSData *devices = cmio_values(
        kCMIOObjectSystemObject,
        cmio_property(kCMIOHardwarePropertyDevices, kCMIOObjectPropertyScopeGlobal));
    const CMIODeviceID *ids = devices.bytes;
    for (NSUInteger i = 0; i < devices.length / sizeof(*ids); i++) {
        CMIOObjectPropertyAddress uidProperty =
            cmio_property(kCMIODevicePropertyDeviceUID, kCMIOObjectPropertyScopeGlobal);
        CFStringRef uid = NULL;
        UInt32 used = 0;
        if (CMIOObjectGetPropertyData(ids[i], &uidProperty, 0, NULL, sizeof uid, &used, &uid)) {
            continue;
        }
        if ([CFBridgingRelease(uid) isEqualToString:camera.uniqueID]) return ids[i];
    }
    return kCMIOObjectUnknown;
}

static CMIOStreamID cmio_stream(CMIODeviceID device) {
    NSData *streams =
        cmio_values(device, cmio_property(kCMIODevicePropertyStreams, kCMIODevicePropertyScopeInput));
    return streams.length >= sizeof(CMIOStreamID) ? *(const CMIOStreamID *)streams.bytes
                                                  : kCMIOObjectUnknown;
}

static CMFormatDescriptionRef cmio_format(CMIOStreamID stream,
                                          AVCaptureDeviceFormat *wanted) CF_RETURNS_RETAINED {
    CMIOObjectPropertyAddress property =
        cmio_property(kCMIOStreamPropertyFormatDescriptions, kCMIOObjectPropertyScopeGlobal);
    CFArrayRef formats = NULL;
    UInt32 used = 0;
    if (CMIOObjectGetPropertyData(stream, &property, 0, NULL, sizeof formats, &used, &formats) ||
        !formats) {
        return NULL;
    }
    CMFormatDescriptionRef selected = NULL;
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(wanted.formatDescription);
    FourCharCode subtype = CMFormatDescriptionGetMediaSubType(wanted.formatDescription);
    for (CFIndex i = 0; i < CFArrayGetCount(formats); i++) {
        CMFormatDescriptionRef format = CFArrayGetValueAtIndex(formats, i);
        CMVideoDimensions candidate = CMVideoFormatDescriptionGetDimensions(format);
        if (candidate.width == size.width && candidate.height == size.height &&
            CMFormatDescriptionGetMediaSubType(format) == subtype) {
            selected = CFRetain(format);
            break;
        }
    }
    CFRelease(formats);
    return selected;
}

static void cmio_prefer(CMIOStreamID stream, UInt32 selector, const void *value, UInt32 size) {
    CMIOObjectPropertyAddress address = cmio_property(selector, kCMIOObjectPropertyScopeGlobal);
    Boolean writable = NO;
    if (!CMIOObjectIsPropertySettable(stream, &address, &writable) && writable) {
        CMIOObjectSetPropertyData(stream, &address, 0, NULL, size, value);
    }
}

static OSStatus configure_stream(CMIOStreamID stream, CMFormatDescriptionRef format, double fps) {
    CMIOObjectPropertyAddress formatProperty =
        cmio_property(kCMIOStreamPropertyFormatDescription, kCMIOObjectPropertyScopeGlobal);
    OSStatus status =
        CMIOObjectSetPropertyData(stream, &formatProperty, 0, NULL, sizeof format, &format);
    if (status) return status;
    cmio_prefer(stream, kCMIOStreamPropertyPreferredFormatDescription, &format, sizeof format);

    NSData *rates =
        cmio_values(stream, cmio_property(kCMIOStreamPropertyFrameRates, kCMIOObjectPropertyScopeGlobal));
    const double *options = rates.bytes;
    for (NSUInteger i = 0; i < rates.length / sizeof(double); i++) {
        if (fabs(fps - options[i]) < 0.001) {
            fps = options[i];
            break;
        }
    }
    CMIOObjectPropertyAddress rateProperty =
        cmio_property(kCMIOStreamPropertyFrameRate, kCMIOObjectPropertyScopeGlobal);
    status = CMIOObjectSetPropertyData(stream, &rateProperty, 0, NULL, sizeof fps, &fps);
    if (!status) cmio_prefer(stream, kCMIOStreamPropertyPreferredFrameRate, &fps, sizeof fps);
    return status;
}

static CMVideoDimensions photo_dimensions(NSString *size) {
    NSArray<NSString *> *parts = [size componentsSeparatedByString:@"x"];
    if (parts.count != 2) return (CMVideoDimensions){0, 0};
    return (CMVideoDimensions){parts[0].intValue, parts[1].intValue};
}

static BOOL same_dimensions(CMVideoDimensions left, CMVideoDimensions right) {
    return left.width == right.width && left.height == right.height;
}

typedef enum { ImageFormatJPG95 = 0, ImageFormatJPG98 = 1, ImageFormatPNG = 2 } ImageFormat;

static NSString *format_extension(ImageFormat fmt) {
    return fmt == ImageFormatPNG ? @"png" : @"jpg";
}

static NSString *format_key(ImageFormat fmt) {
    if (fmt == ImageFormatJPG98) return @"jpg98";
    if (fmt == ImageFormatPNG) return @"png";
    return @"jpg95";
}

static NSString *save_photo(CMSampleBufferRef sample, CIContext *context, CMVideoDimensions capture,
                            NSURL *file, ImageFormat format, int rotation, BOOL flipH, BOOL flipV,
                            CMVideoDimensions *outDimensions) {
    CVImageBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (!pixels || !same_dimensions(capture, (CMVideoDimensions){(int)CVPixelBufferGetWidth(pixels),
                                                                 (int)CVPixelBufferGetHeight(pixels)})) {
        return @"采集帧的像素尺寸发生变化。";
    }
    CIImage *image = [CIImage imageWithCVPixelBuffer:pixels];
    if (rotation == 90) {
        image = [image imageByApplyingOrientation:kCGImagePropertyOrientationRight];
    } else if (rotation == 180) {
        image = [image imageByApplyingOrientation:kCGImagePropertyOrientationDown];
    } else if (rotation == 270) {
        image = [image imageByApplyingOrientation:kCGImagePropertyOrientationLeft];
    }
    if (flipH) {
        image = [image imageByApplyingOrientation:kCGImagePropertyOrientationUpMirrored];
    }
    if (flipV) {
        image = [image imageByApplyingOrientation:kCGImagePropertyOrientationDownMirrored];
    }

    CMVideoDimensions expected =
        (rotation == 90 || rotation == 270)
            ? (CMVideoDimensions){capture.height, capture.width}
            : capture;
    if (outDimensions) *outDimensions = expected;

    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef cgImage =
        [context createCGImage:image fromRect:image.extent format:kCIFormatRGBA8 colorSpace:sRGB];
    CGColorSpaceRelease(sRGB);
    if (!cgImage) return @"无法转换视频帧。";
    if (!same_dimensions(expected, (CMVideoDimensions){(int)CGImageGetWidth(cgImage),
                                                       (int)CGImageGetHeight(cgImage)})) {
        CGImageRelease(cgImage);
        return @"转换后的照片尺寸与采集分辨率不一致。";
    }

    NSMutableData *data = [NSMutableData data];
    CFStringRef uti = (format == ImageFormatPNG) ? CFSTR("public.png") : CFSTR("public.jpeg");
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, uti, 1, NULL);
    if (destination) {
        NSDictionary *settings = nil;
        if (format != ImageFormatPNG) {
            double q = (format == ImageFormatJPG98) ? 0.98 : 0.95;
            settings = @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality : @(q)};
        }
        CGImageDestinationAddImage(destination, cgImage, (__bridge CFDictionaryRef)settings);
    }
    CGImageRelease(cgImage);
    BOOL encoded = destination && CGImageDestinationFinalize(destination);
    if (destination) CFRelease(destination);
    if (!encoded) return @"无法编码图像。";

    NSError *error = nil;
    if (![data writeToURL:file options:NSDataWritingAtomic error:&error]) {
        return error.localizedDescription;
    }
    return nil;
}

static NSString *sanitize_label(NSString *raw) {
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return @"";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"<>:\"/\\|?*"];
    NSArray *parts = [trimmed componentsSeparatedByCharactersInSet:bad];
    NSString *joined = [parts componentsJoinedByString:@"_"];
    joined = [joined stringByReplacingOccurrencesOfString:@" " withString:@"_"];
    return [joined stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"._"]];
}

static NSUInteger count_label_photos(NSURL *root, NSString *label) {
    if (!root) return 0;
    NSString *clean = sanitize_label(label);
    NSURL *target = clean.length ? [root URLByAppendingPathComponent:clean isDirectory:YES] : root;
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:target
                                                          includingPropertiesForKeys:nil
                                                                             options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                               error:nil];
    NSUInteger count = 0;
    for (NSURL *url in items) {
        NSString *ext = url.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"] || [ext isEqualToString:@"png"]) {
            count++;
        }
    }
    return count;
}

static NSString *csv_escape(NSString *value) {
    NSString *s = value ?: @"";
    if ([s containsString:@","] || [s containsString:@"\""] || [s containsString:@"\n"]) {
        return [NSString stringWithFormat:@"\"%@\"",
                [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]];
    }
    return s;
}

static void append_metadata_csv(NSURL *root, NSURL *file, NSString *label, CMVideoDimensions dim,
                                ImageFormat fmt, double sharpness, double motion, NSString *camera,
                                NSDictionary<NSString *, NSString *> *hwSnapshot) {
    if (!root || !file) return;
    NSURL *csvURL = [root URLByAppendingPathComponent:@"metadata.csv" isDirectory:NO];
    BOOL isNew = ![NSFileManager.defaultManager fileExistsAtPath:csvURL.path];

    NSDateFormatter *iso = [NSDateFormatter new];
    iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss";
    NSString *ts = [iso stringFromDate:[NSDate date]];

    NSString *rel = file.lastPathComponent;
    if ([file.path hasPrefix:root.path] && file.path.length > root.path.length + 1) {
        rel = [file.path substringFromIndex:root.path.length + 1];
    }

    NSMutableString *line = [NSMutableString string];
    if (isNew) {
        [line appendString:@"\xEF\xBB\xBF"
                           @"timestamp,filename,relative_path,label,width,height,format,"
                           @"sharpness,motion,camera,exposure_ms,gain,color_temp_k\n"];
    }
    [line appendFormat:@"%@,%@,%@,%@,%d,%d,%@,%.2f,%.2f,%@,%@,%@,%@\n",
                       csv_escape(ts),
                       csv_escape(file.lastPathComponent),
                       csv_escape(rel),
                       csv_escape(sanitize_label(label)),
                       dim.width,
                       dim.height,
                       format_key(fmt),
                       sharpness,
                       motion,
                       csv_escape(camera),
                       csv_escape(hwSnapshot[@"exposure_ms"]),
                       csv_escape(hwSnapshot[@"gain"]),
                       csv_escape(hwSnapshot[@"color_temp_k"])];

    NSData *bytes = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (isNew) {
        [bytes writeToURL:csvURL atomically:YES];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingToURL:csvURL error:nil];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:bytes];
            [fh closeFile];
        }
    }
}

// ============================================================================
// PhotoBatch (with Software Stabilization Best-Frame Selection)
// ============================================================================

@interface PhotoBatch : NSObject {
    CMSampleBufferRef _bestSample;
}
@property CMVideoDimensions captureSize;
@property NSUInteger total, saved;
@property NSTimeInterval interval, nextShot;
@property BOOL stabilize, writing, cancelling, finished;
@property int rotation;
@property BOOL flipH, flipV;
@property ImageFormat imageFormat;
@property NSURL *rootDirectory;
@property NSURL *directory;
@property NSURL *singleFile;
@property NSString *label;
@property NSString *cameraName;
@property NSDictionary<NSString *, NSString *> *hwSnapshot;
@property dispatch_queue_t frames, writer;
@property CIContext *context;
@property NSUInteger sampleCount;
@property NSTimeInterval sampleStarted;
@property double bestScore, bestSharpness, bestMotion;
@property(copy) void (^progress)(NSUInteger saved, BOOL done, NSString *message, NSURL *savedFile,
                                 double sharpness);
- (void)processFrame:(CMSampleBufferRef)sample
           sharpness:(double)sharpness
              motion:(double)motion
                 now:(NSTimeInterval)now;
- (void)cancel;
@end

@implementation PhotoBatch
- (void)clearBestSample {
    if (_bestSample) {
        CFRelease(_bestSample);
        _bestSample = NULL;
    }
    self.sampleCount = 0;
    self.bestScore = -1.0;
}

- (void)dealloc {
    [self clearBestSample];
}

- (void)finish:(NSString *)message savedFile:(NSURL *)file sharpness:(double)sharpness {
    if (self.finished) return;
    self.finished = YES;
    [self clearBestSample];
    if (self.progress) self.progress(self.saved, YES, message, file, sharpness);
}

- (void)cancel {
    if (self.finished) return;
    self.cancelling = YES;
    [self clearBestSample];
    if (!self.writing) [self finish:@"已停止" savedFile:nil sharpness:0];
}

- (void)processFrame:(CMSampleBufferRef)sample
           sharpness:(double)sharpness
              motion:(double)motion
                 now:(NSTimeInterval)now {
    if (self.finished || self.writing || self.cancelling || now < self.nextShot) return;

    CVImageBufferRef pixels = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
    BOOL valid = pixels && same_dimensions(self.captureSize,
                                           (CMVideoDimensions){(int)CVPixelBufferGetWidth(pixels),
                                                               (int)CVPixelBufferGetHeight(pixels)});
    if (!valid) {
        if (now - self.nextShot >= 8) [self finish:@"等待同尺寸画面超时" savedFile:nil sharpness:0];
        return;
    }

    CMSampleBufferRef chosen = sample;
    double chosenSharpness = sharpness;
    double chosenMotion = motion;

    if (self.stabilize) {
        if (self.sampleCount == 0) {
            self.sampleStarted = now;
            self.bestScore = -1.0;
        }
        self.sampleCount++;
        double score = sharpness / (1.0 + motion * 0.5);
        if (score > self.bestScore || !_bestSample) {
            if (_bestSample) CFRelease(_bestSample);
            _bestSample = (CMSampleBufferRef)CFRetain(sample);
            self.bestScore = score;
            self.bestSharpness = sharpness;
            self.bestMotion = motion;
        }
        if (self.sampleCount < kStabilizeFrames &&
            (now - self.sampleStarted) < kStabilizeMaxWindow) {
            return;
        }
        chosen = _bestSample;
        chosenSharpness = self.bestSharpness;
        chosenMotion = self.bestMotion;
        CFRetain(chosen);
        [self clearBestSample];
    } else {
        CFRetain(chosen);
    }

    self.writing = YES;
    self.nextShot = now + self.interval;
    NSString *ext = format_extension(self.imageFormat);
    NSString *name = [NSString stringWithFormat:@"photo_%04lu.%@", (unsigned long)(self.saved + 1), ext];
    NSURL *file = self.singleFile ?: [self.directory URLByAppendingPathComponent:name isDirectory:NO];
    dispatch_async(self.writer, ^{
        @autoreleasepool {
            CMVideoDimensions savedDim = self.captureSize;
            NSString *error = save_photo(chosen, self.context, self.captureSize, file,
                                         self.imageFormat, self.rotation, self.flipH, self.flipV,
                                         &savedDim);
            CFRelease(chosen);
            if (!error) {
                append_metadata_csv(self.rootDirectory, file, self.label, savedDim,
                                    self.imageFormat, chosenSharpness, chosenMotion, self.cameraName,
                                    self.hwSnapshot);
            }
            dispatch_async(self.frames, ^{
                self.writing = NO;
                if (error) {
                    [self finish:[@"保存失败：" stringByAppendingString:error]
                       savedFile:nil
                       sharpness:0];
                    return;
                }
                self.saved++;
                if (self.saved == self.total) {
                    [self finish:@"拍摄完成" savedFile:file sharpness:chosenSharpness];
                } else if (self.cancelling) {
                    [self finish:@"已停止" savedFile:file sharpness:chosenSharpness];
                } else if (self.progress) {
                    self.progress(self.saved, NO, @"正在拍摄", file, chosenSharpness);
                }
            });
        }
    });
}
@end

static NSString *photo_stamp(void) {
    NSDateFormatter *date = [NSDateFormatter new];
    date.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    date.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *stamp = [date stringFromDate:[NSDate date]];
    NSString *suffix = [NSUUID.UUID.UUIDString substringToIndex:8];
    return [NSString stringWithFormat:@"%@-%@", stamp, suffix];
}

static NSURL *make_photo_directory(NSURL *parent, NSString *label, NSError **error) {
    NSString *clean = sanitize_label(label);
    NSString *prefix = clean.length ? [clean stringByAppendingString:@"-"] : @"Photos-";
    NSString *name = [prefix stringByAppendingString:photo_stamp()];
    NSURL *directory = [parent URLByAppendingPathComponent:name isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:error]) {
        return nil;
    }
    return directory;
}

static NSURL *build_single_photo_url(NSURL *root, NSString *label, ImageFormat fmt, NSError **error) {
    NSString *clean = sanitize_label(label);
    NSString *ext = format_extension(fmt);
    NSDateFormatter *date = [NSDateFormatter new];
    date.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    date.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *ts = [date stringFromDate:[NSDate date]];

    if (clean.length) {
        NSURL *folder = [root URLByAppendingPathComponent:clean isDirectory:YES];
        if (![NSFileManager.defaultManager createDirectoryAtURL:folder
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:error]) {
            return nil;
        }
        NSUInteger idx = count_label_photos(root, clean) + 1;
        NSURL *candidate = [folder URLByAppendingPathComponent:
            [NSString stringWithFormat:@"%@_%@_%04lu.%@", clean, ts, (unsigned long)idx, ext]];
        while ([NSFileManager.defaultManager fileExistsAtPath:candidate.path]) {
            idx++;
            candidate = [folder URLByAppendingPathComponent:
                [NSString stringWithFormat:@"%@_%@_%04lu.%@", clean, ts, (unsigned long)idx, ext]];
        }
        return candidate;
    }
    NSString *name = [NSString stringWithFormat:@"photo_%@.%@", photo_stamp(), ext];
    return [root URLByAppendingPathComponent:name isDirectory:NO];
}

// ============================================================================
// CameraStream (Zero-Polling CoreMediaIO Event-Driven Queue)
// ============================================================================

@interface CameraStream : NSObject
@property CMIODeviceID deviceID;
@property CMIOStreamID streamID;
@property CMSimpleQueueRef buffers;
@property dispatch_source_t frameSignal;
@property dispatch_source_t batchWatchdog;
@property dispatch_queue_t frames;
@property(nonatomic) PhotoBatch *batch;
- (void)stop;
@end

static void unregister_buffer_queue(CMIOStreamID stream) {
    CMSimpleQueueRef unused = NULL;
    CMIOStreamCopyBufferQueue(stream, NULL, NULL, &unused);
    if (unused) CFRelease(unused);
}

@implementation CameraStream
- (void)stop {
    if (self.streamID) {
        CMIODeviceStopStream(self.deviceID, self.streamID);
        unregister_buffer_queue(self.streamID);
    }
    if (self.frameSignal) dispatch_source_cancel(self.frameSignal);
    if (self.batchWatchdog) dispatch_source_cancel(self.batchWatchdog);
    CMSimpleQueueRef buffers = self.buffers;
    if (buffers) {
        __block dispatch_queue_t writer = nil;
        dispatch_sync(self.frames, ^{
            [self.batch cancel];
            writer = self.batch.writer;
            self.batch = nil;
            CMSampleBufferRef sample;
            while ((sample = (CMSampleBufferRef)CMSimpleQueueDequeue(buffers))) CFRelease(sample);
        });
        if (writer) dispatch_sync(writer, ^{});
        CFRelease(buffers);
        self.buffers = NULL;
    }
    self.frameSignal = nil;
    self.batchWatchdog = nil;
    self.streamID = kCMIOObjectUnknown;
}
- (void)dealloc {
    [self stop];
}
@end

static void display_sample(AVSampleBufferDisplayLayer *preview, CMSampleBufferRef sample) {
    if (!preview) return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, YES);
    if (attachments && CFArrayGetCount(attachments)) {
        CFMutableDictionaryRef options =
            (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(options, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }
    if (@available(macOS 14.0, *)) {
        if (preview.sampleBufferRenderer.requiresFlushToResumeDecoding) {
            [preview.sampleBufferRenderer flush];
        }
        if (preview.sampleBufferRenderer.readyForMoreMediaData) {
            [preview.sampleBufferRenderer enqueueSampleBuffer:sample];
        }
    } else if (preview.readyForMoreMediaData) {
        [preview enqueueSampleBuffer:sample];
    }
}

static void buffer_queued(CMIOStreamID stream, void *token, void *context) {
    if (context) {
        dispatch_source_merge_data((__bridge dispatch_source_t)context, 1);
    }
}

static CameraStream *start_camera(AVCaptureDevice *device, NSString *size, double fps,
                                  FrameMonitor *monitor, AVSampleBufferDisplayLayer *preview,
                                  void (^metricsCallback)(double sharpness, double motion),
                                  NSError **error) {
    AVCaptureDeviceFormat *selected = select_format(device, size, fps);
    if (!selected) {
        *error = capture_error(@"设备不支持所选分辨率与帧率组合。");
        return nil;
    }
    CMIODeviceID deviceID = cmio_camera(device);
    CMIOStreamID streamID = deviceID ? cmio_stream(deviceID) : kCMIOObjectUnknown;
    CMFormatDescriptionRef format = streamID ? cmio_format(streamID, selected) : NULL;
    if (!format) {
        *error = capture_error(@"macOS 没有提供所选摄像头的视频流格式。");
        return nil;
    }
    OSStatus status = configure_stream(streamID, format, fps);
    CFRelease(format);
    if (status) {
        *error = capture_error([NSString stringWithFormat:@"设置采集格式失败（%d）。", status]);
        return nil;
    }

    dispatch_queue_t framesQueue = dispatch_queue_create("camdeck.frames", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t frameSignal =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, framesQueue);

    CMSimpleQueueRef buffers = NULL;
    status = CMIOStreamCopyBufferQueue(streamID, buffer_queued, (__bridge void *)frameSignal, &buffers);
    if (!status && buffers) status = CMIODeviceStartStream(deviceID, streamID);
    if (status || !buffers) {
        unregister_buffer_queue(streamID);
        dispatch_source_cancel(frameSignal);
        if (buffers) CFRelease(buffers);
        *error = capture_error([NSString stringWithFormat:@"启动摄像头视频流失败（%d）。", status]);
        return nil;
    }

    CameraStream *stream = [CameraStream new];
    stream.deviceID = deviceID;
    stream.streamID = streamID;
    stream.buffers = buffers;
    stream.frames = framesQueue;
    stream.frameSignal = frameSignal;

    FrameAnalyzer *analyzer = [FrameAnalyzer new];
    __block NSTimeInterval lastMetricsReport = 0;
    __weak CameraStream *weakStream = stream;
    dispatch_source_set_event_handler(frameSignal, ^{
        CMSampleBufferRef latest = NULL, sample;
        while ((sample = (CMSampleBufferRef)CMSimpleQueueDequeue(buffers))) {
            [monitor receive:sample];
            if (latest) CFRelease(latest);
            latest = sample;
        }
        if (latest) {
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            FrameMetrics *metrics = [analyzer analyze:latest];
            PhotoBatch *batch = weakStream.batch;
            if (batch && !batch.finished) {
                [batch processFrame:latest sharpness:metrics.sharpness motion:metrics.motion now:now];
            }
            if (metricsCallback && (now - lastMetricsReport >= 0.20)) {
                lastMetricsReport = now;
                metricsCallback(metrics.sharpness, metrics.motion);
            }
            display_sample(preview, latest);
            CFRelease(latest);
        }
    });
    dispatch_resume(frameSignal);

    stream.batchWatchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, framesQueue);
    dispatch_source_set_timer(stream.batchWatchdog, DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC,
                              50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(stream.batchWatchdog, ^{
        PhotoBatch *batch = weakStream.batch;
        if (batch && !batch.finished) {
            [batch processFrame:NULL
                      sharpness:0
                         motion:0
                            now:NSProcessInfo.processInfo.systemUptime];
        }
    });
    dispatch_resume(stream.batchWatchdog);
    return stream;
}

// ============================================================================
// Preview Overlay View (Guides & Capture Flash)
// ============================================================================

typedef enum { OverlayNone = 0, OverlayCrosshair = 1, OverlayGrid = 2, OverlaySquare = 3 } OverlayMode;

@interface PreviewHostView : NSView
@property(weak) CALayer *videoLayer;
@property CGFloat zoomFactor;
@property int rotationDegrees;
@property BOOL flipH;
@property BOOL flipV;
- (void)applyVideoTransform;
@end

@implementation PreviewHostView
- (void)applyVideoTransform {
    CALayer *layer = self.videoLayer;
    if (!layer) return;
    CGFloat z = self.zoomFactor > 1.0 ? self.zoomFactor : 1.0;
    BOOL swapAxes = (self.rotationDegrees == 90 || self.rotationDegrees == 270);
    CGRect bounds = self.bounds;
    CGRect layerBounds = swapAxes ? CGRectMake(0, 0, bounds.size.height, bounds.size.width) : bounds;
    CGFloat sx = z * (self.flipH ? -1.0 : 1.0);
    CGFloat sy = z * (self.flipV ? -1.0 : 1.0);
    CATransform3D rot = CATransform3DMakeRotation(-(CGFloat)self.rotationDegrees * M_PI / 180.0, 0, 0, 1);
    CATransform3D scale = CATransform3DMakeScale(sx, sy, 1.0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.anchorPoint = CGPointMake(0.5, 0.5);
    layer.bounds = layerBounds;
    layer.position = CGPointMake(NSMidX(bounds), NSMidY(bounds));
    layer.transform = CATransform3DConcat(rot, scale);
    layer.magnificationFilter = (z >= 4.0) ? kCAFilterNearest : kCAFilterLinear;
    [CATransaction commit];
}

- (void)layout {
    [super layout];
    [self applyVideoTransform];
}
@end

@interface OverlayView : NSView
@property OverlayMode mode;
@property CGFloat zoomFactor;
@property BOOL flashing;
@end

@implementation OverlayView
- (NSView *)hitTest:(NSPoint)point {
    return nil;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect bounds = self.bounds;
    if (self.flashing) {
        [[NSColor colorWithRed:0 green:0.9 blue:0.46 alpha:0.9] setStroke];
        NSBezierPath *border = [NSBezierPath bezierPathWithRect:NSInsetRect(bounds, 2, 2)];
        border.lineWidth = 4.0;
        [border stroke];
    }
    if (self.zoomFactor > 1.0) {
        NSString *badge =
            [NSString stringWithFormat:@"中心放大 %.0f×（对焦预览 · 快捷键 Z）", self.zoomFactor];
        NSDictionary *attrs = @{
            NSFontAttributeName : [NSFont boldSystemFontOfSize:12],
            NSForegroundColorAttributeName : NSColor.whiteColor,
        };
        NSSize textSize = [badge sizeWithAttributes:attrs];
        NSRect pill = NSMakeRect(12, NSHeight(bounds) - textSize.height - 20, textSize.width + 16,
                                 textSize.height + 8);
        [[NSColor colorWithRed:0.0 green:0.55 blue:0.28 alpha:0.86] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:6 yRadius:6] fill];
        [badge drawAtPoint:NSMakePoint(pill.origin.x + 8, pill.origin.y + 4) withAttributes:attrs];
    }
    if (self.mode == OverlayNone) return;

    NSColor *guideColor = [NSColor colorWithRed:0.0 green:0.9 blue:0.46 alpha:0.85];
    [guideColor setStroke];

    CGFloat cx = NSMidX(bounds), cy = NSMidY(bounds);
    if (self.mode == OverlayCrosshair) {
        NSBezierPath *p = [NSBezierPath bezierPath];
        p.lineWidth = 1.5;
        [p moveToPoint:NSMakePoint(cx - 28, cy)];
        [p lineToPoint:NSMakePoint(cx + 28, cy)];
        [p moveToPoint:NSMakePoint(cx, cy - 28)];
        [p lineToPoint:NSMakePoint(cx, cy + 28)];
        [p stroke];
        NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 6, cy - 6, 12, 12)];
        circle.lineWidth = 1.5;
        [circle stroke];
    } else if (self.mode == OverlayGrid) {
        NSBezierPath *p = [NSBezierPath bezierPath];
        p.lineWidth = 1.0;
        CGFloat dash[] = {5.0, 5.0};
        [p setLineDash:dash count:2 phase:0];
        for (int i = 1; i <= 2; i++) {
            CGFloat x = NSWidth(bounds) * i / 3.0;
            CGFloat y = NSHeight(bounds) * i / 3.0;
            [p moveToPoint:NSMakePoint(x, 0)];
            [p lineToPoint:NSMakePoint(x, NSHeight(bounds))];
            [p moveToPoint:NSMakePoint(0, y)];
            [p lineToPoint:NSMakePoint(NSWidth(bounds), y)];
        }
        [p stroke];
    } else if (self.mode == OverlaySquare) {
        CGFloat side = MIN(NSWidth(bounds), NSHeight(bounds)) * 0.82;
        NSRect box = NSMakeRect(cx - side / 2.0, cy - side / 2.0, side, side);
        NSBezierPath *p = [NSBezierPath bezierPathWithRect:box];
        p.lineWidth = 2.0;
        CGFloat dash[] = {6.0, 4.0};
        [p setLineDash:dash count:2 phase:0];
        [p stroke];
        NSBezierPath *c = [NSBezierPath bezierPath];
        c.lineWidth = 1.2;
        [c moveToPoint:NSMakePoint(cx - 12, cy)];
        [c lineToPoint:NSMakePoint(cx + 12, cy)];
        [c moveToPoint:NSMakePoint(cx, cy - 12)];
        [c lineToPoint:NSMakePoint(cx, cy + 12)];
        [c stroke];
    }
}
@end

// ============================================================================
// Presets Storage (~/Library/Application Support/CamDeck/presets.json)
// ============================================================================

static NSURL *presets_file_url(void) {
    NSArray<NSURL *> *dirs =
        [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                             inDomains:NSUserDomainMask];
    NSURL *base = [dirs.firstObject URLByAppendingPathComponent:@"CamDeck" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:base
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
    return [base URLByAppendingPathComponent:@"presets.json" isDirectory:NO];
}

static NSMutableDictionary *load_presets(void) {
    NSData *data = [NSData dataWithContentsOfURL:presets_file_url()];
    if (!data) return [NSMutableDictionary dictionary];
    id obj = [NSJSONSerialization JSONObjectWithData:data
                                             options:NSJSONReadingMutableContainers
                                               error:nil];
    return [obj isKindOfClass:[NSMutableDictionary class]] ? obj : [NSMutableDictionary dictionary];
}

static void save_presets(NSDictionary *presets) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:presets
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (data) [data writeToURL:presets_file_url() atomically:YES];
}

// ============================================================================
// UI Helpers & Main Window
// ============================================================================

static NSButton *button(NSString *title, id target, SEL action) {
    return [NSButton buttonWithTitle:title target:target action:action];
}

static NSTextField *section_header(NSString *title) {
    NSTextField *label = [NSTextField labelWithString:title];
    label.font = [NSFont boldSystemFontOfSize:13];
    return label;
}

static void setup_main_menu(id target) {
    NSMenu *mainMenu = [NSMenu new];

    NSMenuItem *appItem = [NSMenuItem new];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"CamDeck"];
    [appMenu addItemWithTitle:@"关于 CamDeck"
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    NSMenuItem *updateItem = [[NSMenuItem alloc] initWithTitle:@"检查更新…"
                                                        action:@selector(checkUpdatesManually:)
                                                 keyEquivalent:@""];
    updateItem.target = target;
    [appMenu addItem:updateItem];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"隐藏 CamDeck" action:@selector(hide:) keyEquivalent:@"h"];
    [appMenu addItemWithTitle:@"退出 CamDeck" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [NSMenuItem new];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItemWithTitle:@"撤销" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;
    [mainMenu addItem:editItem];

    NSMenuItem *windowItem = [NSMenuItem new];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    [windowMenu addItemWithTitle:@"关闭窗口" action:@selector(performClose:) keyEquivalent:@"w"];
    [windowMenu addItemWithTitle:@"最小化" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    windowItem.submenu = windowMenu;
    [mainMenu addItem:windowItem];

    NSApp.mainMenu = mainMenu;
}

@interface ControlRow : NSObject
@property CameraControl *control;
@property NSPopUpButton *popup;
@property NSSlider *slider;
@property NSTextField *field;
@end
@implementation ControlRow
@end

typedef enum { PhotoIdle, PhotoSingle, PhotoMultiple, PhotoStopping } PhotoOperation;

@interface CameraWindow : NSObject <NSApplicationDelegate, NSTextFieldDelegate>
@property NSWindow *window;
@property PreviewHostView *preview;
@property OverlayView *overlayView;
@property NSTextField *status, *focusStatus, *parameterStatus, *photoStatus, *labelCountStatus;
@property NSPopUpButton *cameraMenu, *sizeMenu, *fpsMenu, *overlayMenu, *zoomMenu, *rotationMenu, *formatMenu, *delayMenu;
@property NSPopUpButton *presetMenu;
@property NSButton *reloadButton, *resetPeakButton;
@property NSButton *photoButton, *singlePhotoButton, *undoPhotoButton, *singleFolderButton, *openPhotosButton;
@property NSButton *stabilizeCheck, *autoTriggerCheck, *flipHCheck, *flipVCheck;
@property NSButton *refreshButton, *lockManualButton, *resetDefaultButton;
@property NSTextField *labelField, *photoCount, *photoInterval;
@property NSStackView *controlsStack;
@property NSScrollView *controlsScroll;
@property NSMutableArray<ControlRow *> *controlRows;
@property NSMutableArray<NSURL *> *savedHistory;
@property NSURL *lastPhotoDirectory, *singlePhotoDirectory;
@property BOOL photoReady;
@property PhotoOperation photoOperation;
@property NSArray<AVCaptureDevice *> *devices;
@property NSArray<CameraControl *> *controls;
@property CameraStream *session;
@property AVSampleBufferDisplayLayer *previewLayer;
@property CIContext *photoContext;
@property dispatch_queue_t cameraQueue;
@property NSInteger generation;
@property double peakSharpness;
@property AutoTrigger *autoTrigger;
@property id keyMonitor;
@property id mouseMonitor;
@property NSTimer *sliderDebounceTimer;
@property ControlRow *pendingSliderRow;
@property int64_t pendingSliderValue;
@end

@implementation CameraWindow

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    setup_main_menu(self);
    self.cameraQueue = dispatch_queue_create("camdeck.configuration", DISPATCH_QUEUE_SERIAL);
    self.photoContext = [CIContext contextWithOptions:nil];
    self.controlRows = [NSMutableArray array];
    self.savedHistory = [NSMutableArray array];
    self.autoTrigger = [AutoTrigger new];

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *savedDir = [defaults stringForKey:@"singlePhotoDirectory"];
    if (savedDir.length && [NSFileManager.defaultManager fileExistsAtPath:savedDir]) {
        self.singlePhotoDirectory = [NSURL fileURLWithPath:savedDir isDirectory:YES];
        self.lastPhotoDirectory = self.singlePhotoDirectory;
    }

    self.window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 1240, 760)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    self.window.title = [NSString stringWithFormat:@"CamDeck %s", CAMDECK_VERSION];
    self.window.minSize = NSMakeSize(960, 620);
    [self.window center];

    // Top bar
    self.cameraMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.sizeMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.fpsMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.overlayMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.overlayMenu addItemsWithTitles:@[ @"无", @"中心十字", @"九宫格", @"1:1 方框" ]];
    NSInteger savedOverlay = [defaults integerForKey:@"overlayMode"];
    if (savedOverlay >= 0 && savedOverlay < 4) [self.overlayMenu selectItemAtIndex:savedOverlay];
    self.overlayMenu.target = self;
    self.overlayMenu.action = @selector(overlayChanged:);

    self.zoomMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.zoomMenu addItemsWithTitles:@[ @"1× 全景", @"2× 中心", @"4× 中心", @"8× 中心" ]];
    self.zoomMenu.target = self;
    self.zoomMenu.action = @selector(zoomChanged:);

    self.cameraMenu.target = self;
    self.cameraMenu.action = @selector(cameraChanged:);
    [self.cameraMenu.widthAnchor constraintLessThanOrEqualToConstant:220].active = YES;
    self.sizeMenu.target = self;
    self.sizeMenu.action = @selector(sizeChanged:);
    self.fpsMenu.target = self;
    self.fpsMenu.action = @selector(start:);

    self.reloadButton = button(@"刷新设备", self, @selector(reloadCameras:));
    self.resetPeakButton = button(@"重置峰值", self, @selector(resetPeak:));
    NSButton *updateButton = button(@"检查更新", self, @selector(checkUpdatesManually:));

    NSStackView *topBar = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"摄像头"], self.cameraMenu,
        [NSTextField labelWithString:@"分辨率"], self.sizeMenu,
        [NSTextField labelWithString:@"帧率"], self.fpsMenu,
        self.reloadButton,
        [NSTextField labelWithString:@"对焦放大"], self.zoomMenu,
        [NSTextField labelWithString:@"辅助线"], self.overlayMenu,
        self.resetPeakButton,
        updateButton
    ]];
    topBar.spacing = 8;

    // Preview + overlay
    self.preview = [PreviewHostView new];
    self.preview.zoomFactor = 1.0;
    self.preview.wantsLayer = YES;
    self.preview.layer = [CALayer layer];
    self.preview.layer.backgroundColor = NSColor.blackColor.CGColor;
    self.preview.layer.masksToBounds = YES;
    [self.preview setContentHuggingPriority:NSLayoutPriorityDefaultLow
                             forOrientation:NSLayoutConstraintOrientationVertical];
    [self.preview setContentHuggingPriority:NSLayoutPriorityDefaultLow
                             forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.overlayView = [OverlayView new];
    self.overlayView.translatesAutoresizingMaskIntoConstraints = NO;
    self.overlayView.mode = (OverlayMode)self.overlayMenu.indexOfSelectedItem;
    [self.preview addSubview:self.overlayView];
    [NSLayoutConstraint activateConstraints:@[
        [self.overlayView.leadingAnchor constraintEqualToAnchor:self.preview.leadingAnchor],
        [self.overlayView.trailingAnchor constraintEqualToAnchor:self.preview.trailingAnchor],
        [self.overlayView.topAnchor constraintEqualToAnchor:self.preview.topAnchor],
        [self.overlayView.bottomAnchor constraintEqualToAnchor:self.preview.bottomAnchor],
    ]];

    self.status = [NSTextField labelWithString:@"正在查找摄像头…"];
    self.status.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.status.maximumNumberOfLines = 1;
    self.status.usesSingleLineMode = YES;
    self.status.lineBreakMode = NSLineBreakByTruncatingTail;
    self.status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.status setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.focusStatus = [NSTextField labelWithString:@"清晰度 --（峰值 --）· 抖动 --"];
    self.focusStatus.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.focusStatus.textColor = [NSColor systemBlueColor];
    self.focusStatus.alignment = NSTextAlignmentRight;
    self.focusStatus.maximumNumberOfLines = 1;
    self.focusStatus.usesSingleLineMode = YES;
    self.focusStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    self.focusStatus.translatesAutoresizingMaskIntoConstraints = NO;
    [self.focusStatus setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSView *statusBar = [NSView new];
    statusBar.translatesAutoresizingMaskIntoConstraints = NO;
    [statusBar addSubview:self.status];
    [statusBar addSubview:self.focusStatus];
    [NSLayoutConstraint activateConstraints:@[
        [statusBar.heightAnchor constraintEqualToConstant:20],
        [self.status.leadingAnchor constraintEqualToAnchor:statusBar.leadingAnchor],
        [self.status.centerYAnchor constraintEqualToAnchor:statusBar.centerYAnchor],
        [self.focusStatus.trailingAnchor constraintEqualToAnchor:statusBar.trailingAnchor],
        [self.focusStatus.centerYAnchor constraintEqualToAnchor:statusBar.centerYAnchor],
        [self.status.trailingAnchor constraintLessThanOrEqualToAnchor:self.focusStatus.leadingAnchor
                                                             constant:-12],
    ]];

    NSView *leftPane = [NSView new];
    leftPane.translatesAutoresizingMaskIntoConstraints = NO;
    self.preview.translatesAutoresizingMaskIntoConstraints = NO;
    [leftPane addSubview:self.preview];
    [leftPane addSubview:statusBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.preview.topAnchor constraintEqualToAnchor:leftPane.topAnchor],
        [self.preview.leadingAnchor constraintEqualToAnchor:leftPane.leadingAnchor],
        [self.preview.trailingAnchor constraintEqualToAnchor:leftPane.trailingAnchor],
        [statusBar.topAnchor constraintEqualToAnchor:self.preview.bottomAnchor constant:8],
        [statusBar.leadingAnchor constraintEqualToAnchor:leftPane.leadingAnchor],
        [statusBar.trailingAnchor constraintEqualToAnchor:leftPane.trailingAnchor],
        [statusBar.bottomAnchor constraintEqualToAnchor:leftPane.bottomAnchor],
    ]];

    // Right sidebar: Capture + Batch + UVC Controls + Presets
    self.singleFolderButton = button(@"选择保存目录…", self, @selector(chooseSinglePhotoDirectory:));
    self.openPhotosButton = button(@"打开目录", self, @selector(openPhotos:));
    NSStackView *dirRow = [NSStackView stackViewWithViews:@[ self.singleFolderButton, self.openPhotosButton ]];
    dirRow.spacing = 6;

    self.labelField = [NSTextField textFieldWithString:[defaults stringForKey:@"datasetLabel"] ?: @""];
    self.labelField.placeholderString = @"可选，例如：样本A";
    self.labelField.delegate = self;
    NSStackView *labelRow =
        [NSStackView stackViewWithViews:@[ [NSTextField labelWithString:@"分类标签"], self.labelField ]];
    labelRow.spacing = 6;

    self.labelCountStatus = [NSTextField labelWithString:@""];
    self.labelCountStatus.textColor = [NSColor secondaryLabelColor];
    self.labelCountStatus.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    self.labelCountStatus.maximumNumberOfLines = 1;
    self.labelCountStatus.usesSingleLineMode = YES;
    self.labelCountStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.labelCountStatus.heightAnchor constraintEqualToConstant:16].active = YES;
    [self.labelCountStatus setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                    forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.formatMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.formatMenu addItemsWithTitles:@[ @"JPEG (95)", @"JPEG (98)", @"PNG 无损" ]];
    NSInteger savedFmt = [defaults integerForKey:@"imageFormat"];
    if (savedFmt >= 0 && savedFmt < 3) [self.formatMenu selectItemAtIndex:savedFmt];

    self.delayMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.delayMenu addItemsWithTitles:@[ @"0 秒", @"1 秒", @"2 秒", @"3 秒" ]];
    NSInteger savedDelay = [defaults integerForKey:@"shutterDelay"];
    if (savedDelay >= 0 && savedDelay < 4) [self.delayMenu selectItemAtIndex:savedDelay];

    NSStackView *fmtDelayRow = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"格式"], self.formatMenu,
        [NSTextField labelWithString:@"延迟"], self.delayMenu
    ]];
    fmtDelayRow.spacing = 6;

    self.rotationMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.rotationMenu addItemsWithTitles:@[ @"0°", @"90°", @"180°", @"270°" ]];
    NSInteger savedRot = [defaults integerForKey:@"rotationIndex"];
    if (savedRot >= 0 && savedRot < 4) [self.rotationMenu selectItemAtIndex:savedRot];
    self.rotationMenu.target = self;
    self.rotationMenu.action = @selector(orientationChanged:);

    self.flipHCheck = [NSButton checkboxWithTitle:@"水平翻转"
                                           target:self
                                           action:@selector(orientationChanged:)];
    self.flipHCheck.state = [defaults boolForKey:@"flipH"] ? NSControlStateValueOn : NSControlStateValueOff;

    self.flipVCheck = [NSButton checkboxWithTitle:@"垂直翻转"
                                           target:self
                                           action:@selector(orientationChanged:)];
    self.flipVCheck.state = [defaults boolForKey:@"flipV"] ? NSControlStateValueOn : NSControlStateValueOff;

    NSStackView *orientRow = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"旋转"], self.rotationMenu, self.flipHCheck, self.flipVCheck
    ]];
    orientRow.spacing = 6;

    self.stabilizeCheck = [NSButton checkboxWithTitle:@"软件防抖优选（自动挑最清晰帧）"
                                               target:self
                                               action:@selector(savePreferences:)];
    self.stabilizeCheck.state =
        [defaults objectForKey:@"stabilize"] ? ([defaults boolForKey:@"stabilize"] ? NSControlStateValueOn : NSControlStateValueOff)
                                             : NSControlStateValueOn;

    self.autoTriggerCheck = [NSButton checkboxWithTitle:@"静止自动拍（放置稳定后触发）"
                                                 target:self
                                                 action:@selector(autoTriggerToggled:)];
    self.autoTriggerCheck.state = NSControlStateValueOff;

    self.singlePhotoButton = button(@"拍一张 (空格)", self, @selector(takeSinglePhoto:));
    self.singlePhotoButton.bezelStyle = NSBezelStyleRounded;
    self.undoPhotoButton = button(@"撤销上一张", self, @selector(undoLastPhoto:));
    NSStackView *captureRow =
        [NSStackView stackViewWithViews:@[ self.singlePhotoButton, self.undoPhotoButton ]];
    captureRow.spacing = 6;

    self.photoCount = [NSTextField textFieldWithString:[defaults stringForKey:@"photoCount"] ?: @"10"];
    self.photoInterval = [NSTextField textFieldWithString:[defaults stringForKey:@"photoInterval"] ?: @"1"];
    [self.photoCount.widthAnchor constraintEqualToConstant:48].active = YES;
    [self.photoInterval.widthAnchor constraintEqualToConstant:48].active = YES;
    self.photoButton = button(@"批量拍照…", self, @selector(takePhotos:));
    NSStackView *batchRow = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"张数"], self.photoCount,
        [NSTextField labelWithString:@"间隔"], self.photoInterval,
        self.photoButton
    ]];
    batchRow.spacing = 6;

    self.photoStatus = [NSTextField labelWithString:@""];
    self.photoStatus.maximumNumberOfLines = 1;
    self.photoStatus.usesSingleLineMode = YES;
    self.photoStatus.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.photoStatus.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    [self.photoStatus.heightAnchor constraintEqualToConstant:16].active = YES;
    [self.photoStatus setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];

    // Hardware Controls & Presets Section
    self.refreshButton = button(@"读取", self, @selector(refreshControls:));
    self.lockManualButton = button(@"锁定手动", self, @selector(lockManualMode:));
    self.resetDefaultButton = button(@"恢复默认", self, @selector(resetDefaults:));
    NSStackView *hwBtns = [NSStackView stackViewWithViews:@[
        self.lockManualButton, self.resetDefaultButton, self.refreshButton
    ]];
    hwBtns.spacing = 6;

    self.presetMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    NSButton *savePresetBtn = button(@"保存预设…", self, @selector(savePreset:));
    NSButton *exportPresetBtn = button(@"导出…", self, @selector(exportPresets:));
    NSButton *importPresetBtn = button(@"导入…", self, @selector(importPresets:));
    NSButton *applyPresetBtn = button(@"加载", self, @selector(applyPreset:));
    NSButton *delPresetBtn = button(@"删除", self, @selector(deletePreset:));
    NSStackView *presetRow =
        [NSStackView stackViewWithViews:@[ self.presetMenu, applyPresetBtn, delPresetBtn ]];
    presetRow.spacing = 4;
    NSStackView *presetActionRow =
        [NSStackView stackViewWithViews:@[ savePresetBtn, exportPresetBtn, importPresetBtn ]];
    presetActionRow.spacing = 6;

    self.controlsStack = [NSStackView new];
    self.controlsStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.controlsStack.alignment = NSLayoutAttributeLeading;
    self.controlsStack.spacing = 6;
    self.controlsStack.translatesAutoresizingMaskIntoConstraints = NO;

    NSScrollView *controlsScroll = [NSScrollView new];
    self.controlsScroll = controlsScroll;
    controlsScroll.hasVerticalScroller = YES;
    controlsScroll.borderType = NSBezelBorder;
    controlsScroll.drawsBackground = NO;
    NSView *docView = [NSView new];
    docView.translatesAutoresizingMaskIntoConstraints = NO;
    [docView addSubview:self.controlsStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.controlsStack.topAnchor constraintEqualToAnchor:docView.topAnchor constant:8],
        [self.controlsStack.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:8],
        [self.controlsStack.trailingAnchor constraintEqualToAnchor:docView.trailingAnchor constant:-8],
        [self.controlsStack.bottomAnchor constraintEqualToAnchor:docView.bottomAnchor constant:-8],
    ]];
    controlsScroll.documentView = docView;
    [controlsScroll.heightAnchor constraintGreaterThanOrEqualToConstant:200].active = YES;
    [docView.widthAnchor constraintEqualToAnchor:controlsScroll.contentView.widthAnchor].active = YES;

    self.parameterStatus = [NSTextField labelWithString:@""];
    self.parameterStatus.maximumNumberOfLines = 1;
    self.parameterStatus.usesSingleLineMode = YES;
    self.parameterStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    self.parameterStatus.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    self.parameterStatus.textColor = [NSColor secondaryLabelColor];
    [self.parameterStatus.heightAnchor constraintEqualToConstant:16].active = YES;
    [self.parameterStatus setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                   forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *sidebar = [NSStackView stackViewWithViews:@[
        section_header(@"图像采集与归档"),
        dirRow, labelRow, self.labelCountStatus, fmtDelayRow, orientRow,
        self.stabilizeCheck, self.autoTriggerCheck, captureRow, batchRow, self.photoStatus,
        section_header(@"UVC 硬件参数与预设"),
        hwBtns, presetRow, presetActionRow, controlsScroll, self.parameterStatus
    ]];
    sidebar.orientation = NSUserInterfaceLayoutOrientationVertical;
    sidebar.alignment = NSLayoutAttributeLeading;
    sidebar.spacing = 7;
    sidebar.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebar.widthAnchor constraintEqualToConstant:340].active = YES;
    [controlsScroll.widthAnchor constraintEqualToAnchor:sidebar.widthAnchor].active = YES;
    [labelRow.widthAnchor constraintEqualToAnchor:sidebar.widthAnchor].active = YES;
    [presetRow.widthAnchor constraintEqualToAnchor:sidebar.widthAnchor].active = YES;
    [self.labelCountStatus.widthAnchor constraintEqualToAnchor:sidebar.widthAnchor].active = YES;
    [self.photoStatus.widthAnchor constraintEqualToAnchor:sidebar.widthAnchor].active = YES;
    [self.parameterStatus.widthAnchor constraintEqualToAnchor:sidebar.widthAnchor].active = YES;

    NSView *mainSplit = [NSView new];
    mainSplit.translatesAutoresizingMaskIntoConstraints = NO;
    [mainSplit addSubview:leftPane];
    [mainSplit addSubview:sidebar];
    [NSLayoutConstraint activateConstraints:@[
        [leftPane.leadingAnchor constraintEqualToAnchor:mainSplit.leadingAnchor],
        [leftPane.topAnchor constraintEqualToAnchor:mainSplit.topAnchor],
        [leftPane.bottomAnchor constraintEqualToAnchor:mainSplit.bottomAnchor],
        [sidebar.leadingAnchor constraintEqualToAnchor:leftPane.trailingAnchor constant:12],
        [sidebar.trailingAnchor constraintEqualToAnchor:mainSplit.trailingAnchor],
        [sidebar.topAnchor constraintEqualToAnchor:mainSplit.topAnchor],
        [sidebar.bottomAnchor constraintEqualToAnchor:mainSplit.bottomAnchor],
    ]];

    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *content = self.window.contentView;
    [content addSubview:topBar];
    [content addSubview:mainSplit];
    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:content.topAnchor constant:12],
        [topBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14],
        [topBar.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-14],
        [mainSplit.topAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:10],
        [mainSplit.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14],
        [mainSplit.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14],
        [mainSplit.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-12],
    ]];

    // Keyboard shortcuts (Esc/Return blurs text fields; Space/Z/Cmd+Z work when not editing)
    __weak CameraWindow *weakSelf = self;
    self.keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                            handler:^NSEvent *(NSEvent *event) {
        CameraWindow *w = weakSelf;
        if (!w) return event;
        BOOL editingText = [w.window.firstResponder isKindOfClass:[NSTextView class]];
        if (editingText) {
            if (event.keyCode == 53) {  // Escape: blur input immediately
                [w.window makeFirstResponder:nil];
                return nil;
            }
            if (event.keyCode == 36 || event.keyCode == 76) {  // Return / Enter
                id delegate = [(NSTextView *)w.window.firstResponder delegate];
                if (delegate == w.labelField || delegate == w.photoCount || delegate == w.photoInterval) {
                    [w.window makeFirstResponder:nil];
                    [w savePreferences:nil];
                    return nil;
                }
            }
            return event;
        }
        if (event.keyCode == 49 && !(event.modifierFlags & NSEventModifierFlagCommand)) {
            [w takeSinglePhoto:nil];
            return nil;
        }
        if ((event.modifierFlags & NSEventModifierFlagCommand) &&
            [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"z"]) {
            [w undoLastPhoto:nil];
            return nil;
        }
        if (!(event.modifierFlags &
              (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) &&
            [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"z"]) {
            [w cycleZoom:nil];
            return nil;
        }
        if (!(event.modifierFlags &
              (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) &&
            [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"r"]) {
            [w cycleRotation:nil];
            return nil;
        }
        return event;
    }];

    // Clicking anywhere outside an editable text field blurs the active input
    self.mouseMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
                                                              handler:^NSEvent *(NSEvent *event) {
        CameraWindow *w = weakSelf;
        if (!w || event.window != w.window) return event;
        if ([w.window.firstResponder isKindOfClass:[NSTextView class]]) {
            NSView *hit = [w.window.contentView hitTest:event.locationInWindow];
            BOOL hitEditable = [hit isKindOfClass:[NSTextView class]] ||
                               ([hit isKindOfClass:[NSTextField class]] && [(NSTextField *)hit isEditable]);
            if (!hitEditable) {
                [w.window makeFirstResponder:nil];
            }
        }
        return event;
    }];

    [self reloadPresetsMenu];
    [self updateLabelCount];
    [self orientationChanged:nil];
    [self updatePhotoActions];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self reloadCameras:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        cleanup_update_temp_dirs();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [self checkUpdatesSilent:YES];
                   });
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self savePreferences:nil];
    if (self.keyMonitor) [NSEvent removeMonitor:self.keyMonitor];
    if (self.mouseMonitor) [NSEvent removeMonitor:self.mouseMonitor];
    [self.sliderDebounceTimer invalidate];
    dispatch_sync(self.cameraQueue, ^{
        [self.session stop];
        self.session = nil;
    });
}

- (void)savePreferences:(id)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (self.singlePhotoDirectory) {
        [defaults setObject:self.singlePhotoDirectory.path forKey:@"singlePhotoDirectory"];
    }
    [defaults setObject:self.labelField.stringValue forKey:@"datasetLabel"];
    [defaults setInteger:self.formatMenu.indexOfSelectedItem forKey:@"imageFormat"];
    [defaults setInteger:self.delayMenu.indexOfSelectedItem forKey:@"shutterDelay"];
    [defaults setInteger:self.overlayMenu.indexOfSelectedItem forKey:@"overlayMode"];
    [defaults setInteger:self.rotationMenu.indexOfSelectedItem forKey:@"rotationIndex"];
    [defaults setBool:(self.flipHCheck.state == NSControlStateValueOn) forKey:@"flipH"];
    [defaults setBool:(self.flipVCheck.state == NSControlStateValueOn) forKey:@"flipV"];
    [defaults setBool:(self.stabilizeCheck.state == NSControlStateValueOn) forKey:@"stabilize"];
    [defaults setObject:self.photoCount.stringValue forKey:@"photoCount"];
    [defaults setObject:self.photoInterval.stringValue forKey:@"photoInterval"];
}

- (void)controlTextDidChange:(NSNotification *)obj {
    if (obj.object == self.labelField) [self updateLabelCount];
}

- (void)updateLabelCount {
    if (!self.singlePhotoDirectory) {
        self.labelCountStatus.stringValue = @"未选择保存根目录";
        return;
    }
    NSString *clean = sanitize_label(self.labelField.stringValue);
    NSUInteger count = count_label_photos(self.singlePhotoDirectory, clean);
    if (clean.length) {
        self.labelCountStatus.stringValue =
            [NSString stringWithFormat:@"当前分组「%@」已拍：%lu 张", clean, (unsigned long)count];
    } else {
        self.labelCountStatus.stringValue =
            [NSString stringWithFormat:@"根目录已拍：%lu 张（填标签自动建子文件夹）", (unsigned long)count];
    }
}

- (void)overlayChanged:(id)sender {
    self.overlayView.mode = (OverlayMode)self.overlayMenu.indexOfSelectedItem;
    [self.overlayView setNeedsDisplay:YES];
    [self savePreferences:nil];
}

- (CGFloat)selectedZoomFactor {
    static const CGFloat factors[] = {1.0, 2.0, 4.0, 8.0};
    NSInteger idx = self.zoomMenu.indexOfSelectedItem;
    return (idx >= 0 && idx < 4) ? factors[idx] : 1.0;
}

- (void)zoomChanged:(id)sender {
    CGFloat z = [self selectedZoomFactor];
    self.preview.zoomFactor = z;
    [self.preview applyVideoTransform];
    self.overlayView.zoomFactor = z;
    [self.overlayView setNeedsDisplay:YES];
}

- (void)cycleZoom:(id)sender {
    NSInteger next = (self.zoomMenu.indexOfSelectedItem + 1) % 4;
    [self.zoomMenu selectItemAtIndex:next];
    [self zoomChanged:nil];
}

- (int)selectedRotationDegrees {
    NSInteger idx = self.rotationMenu.indexOfSelectedItem;
    return (idx >= 0 && idx < 4) ? (int)(idx * 90) : 0;
}

- (void)orientationChanged:(id)sender {
    self.preview.rotationDegrees = [self selectedRotationDegrees];
    self.preview.flipH = (self.flipHCheck.state == NSControlStateValueOn);
    self.preview.flipV = (self.flipVCheck.state == NSControlStateValueOn);
    [self.preview applyVideoTransform];
    if (sender) [self savePreferences:nil];
}

- (void)cycleRotation:(id)sender {
    NSInteger next = (self.rotationMenu.indexOfSelectedItem + 1) % 4;
    [self.rotationMenu selectItemAtIndex:next];
    [self orientationChanged:self.rotationMenu];
}

- (void)resetPeak:(id)sender {
    self.peakSharpness = 0.0;
}

- (void)autoTriggerToggled:(id)sender {
    [self.autoTrigger reset];
    if (self.autoTriggerCheck.state == NSControlStateValueOn) {
        if (!self.singlePhotoDirectory) {
            [self choosePhotoDirectory:@"选择照片保存根目录"
                            completion:^(NSURL *directory) {
                                [self setSinglePhotoFolder:directory];
                            }];
        }
        self.photoStatus.stringValue = @"静止自动拍已开启：目标放置稳定后自动拍照。";
    } else {
        self.photoStatus.stringValue = @"静止自动拍已关闭。";
    }
}

- (void)triggerFlashFeedback {
    self.overlayView.flashing = YES;
    [self.overlayView setNeedsDisplay:YES];
    NSBeep();
    __weak CameraWindow *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       weakSelf.overlayView.flashing = NO;
                       [weakSelf.overlayView setNeedsDisplay:YES];
                   });
}

- (BOOL)canTakePhoto {
    return self.photoOperation == PhotoIdle && self.photoReady;
}

- (void)updatePhotoActions {
    BOOL editable = self.photoOperation == PhotoIdle;
    self.cameraMenu.enabled = self.sizeMenu.enabled = self.fpsMenu.enabled =
        self.reloadButton.enabled = editable;
    self.photoCount.enabled = self.photoInterval.enabled = self.labelField.enabled = editable;
    self.singleFolderButton.enabled = editable;
    self.singlePhotoButton.enabled = [self canTakePhoto];
    self.undoPhotoButton.enabled = editable && self.savedHistory.count > 0;
    self.photoButton.enabled =
        self.singlePhotoButton.enabled || self.photoOperation == PhotoMultiple;
    self.photoButton.title =
        (self.photoOperation == PhotoMultiple || self.photoOperation == PhotoStopping)
            ? @"停止拍摄"
            : @"批量拍照…";
    self.openPhotosButton.enabled = self.lastPhotoDirectory != nil;
}

- (void)openPhotos:(id)sender {
    NSURL *target = self.lastPhotoDirectory;
    if (self.singlePhotoDirectory) {
        NSString *clean = sanitize_label(self.labelField.stringValue);
        if (clean.length) {
            NSURL *sub = [self.singlePhotoDirectory URLByAppendingPathComponent:clean isDirectory:YES];
            if ([NSFileManager.defaultManager fileExistsAtPath:sub.path]) target = sub;
        }
    }
    if (target) [NSWorkspace.sharedWorkspace openURL:target];
}

- (void)choosePhotoDirectory:(NSString *)message completion:(void (^)(NSURL *))completion {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.prompt = @"选定位置";
    panel.message = message;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                      if (response == NSModalResponseOK && panel.URL) completion(panel.URL);
                  }];
}

- (void)setSinglePhotoFolder:(NSURL *)directory {
    self.singlePhotoDirectory = directory;
    self.lastPhotoDirectory = directory;
    self.singleFolderButton.toolTip = directory.path;
    self.photoStatus.stringValue = [@"保存根目录：" stringByAppendingString:directory.path];
    [self savePreferences:nil];
    [self updateLabelCount];
    [self updatePhotoActions];
}

- (void)chooseSinglePhotoDirectory:(id)sender {
    [self choosePhotoDirectory:@"选择照片保存根目录"
                    completion:^(NSURL *directory) {
                        [self setSinglePhotoFolder:directory];
                    }];
}

- (NSDictionary<NSString *, NSString *> *)currentHardwareSnapshot {
    NSMutableDictionary<NSString *, NSString *> *snap = [NSMutableDictionary dictionary];
    for (CameraControl *c in self.controls) {
        snap[@(c.address.spec->key)] = control_value(c, c.current);
    }
    return snap;
}

- (void)takeSinglePhoto:(id)sender {
    [self takeSinglePhotoWithAuto:NO];
}

- (void)takeSinglePhotoWithAuto:(BOOL)isAuto {
    if (![self canTakePhoto]) return;
    if (self.singlePhotoDirectory) {
        NSTimeInterval delay = isAuto ? 0 : (NSTimeInterval)self.delayMenu.indexOfSelectedItem;
        [self capturePhotosIn:self.singlePhotoDirectory count:1 interval:0 delay:delay single:YES];
        return;
    }
    if (isAuto) return;
    [self choosePhotoDirectory:@"选择照片保存根目录"
                    completion:^(NSURL *directory) {
                        [self setSinglePhotoFolder:directory];
                        NSTimeInterval delay = (NSTimeInterval)self.delayMenu.indexOfSelectedItem;
                        [self capturePhotosIn:directory count:1 interval:0 delay:delay single:YES];
                    }];
}

- (void)undoLastPhoto:(id)sender {
    if (self.photoOperation != PhotoIdle || !self.savedHistory.count) return;
    NSURL *last = self.savedHistory.lastObject;
    [self.savedHistory removeLastObject];
    NSError *error = nil;
    if ([NSFileManager.defaultManager removeItemAtURL:last error:&error]) {
        self.photoStatus.stringValue = [@"已撤销并删除：" stringByAppendingString:last.lastPathComponent];
    } else {
        self.photoStatus.stringValue =
            [@"删除失败：" stringByAppendingString:error.localizedDescription ?: @"未知错误"];
    }
    [self updateLabelCount];
    [self updatePhotoActions];
}

- (void)takePhotos:(id)sender {
    if (self.photoOperation == PhotoMultiple) {
        self.photoOperation = PhotoStopping;
        [self updatePhotoActions];
        self.photoStatus.stringValue = @"正在停止拍摄…";
        dispatch_async(self.cameraQueue, ^{
            CameraStream *session = self.session;
            if (session) dispatch_async(session.frames, ^{ [session.batch cancel]; });
        });
        return;
    }
    if (![self canTakePhoto]) return;
    [self.window makeFirstResponder:nil];
    NSScanner *countInput = [NSScanner scannerWithString:self.photoCount.stringValue];
    NSScanner *intervalInput = [NSScanner scannerWithString:self.photoInterval.stringValue];
    long long count = 0;
    double interval = 0;
    if (![countInput scanLongLong:&count] || !countInput.isAtEnd || count < 1) {
        self.photoStatus.stringValue = @"请输入正整数张数。";
        return;
    }
    if (![intervalInput scanDouble:&interval] || !intervalInput.isAtEnd || !isfinite(interval) ||
        interval < 0) {
        self.photoStatus.stringValue = @"间隔请输入大于或等于 0 的秒数。";
        return;
    }
    NSTimeInterval delay = (NSTimeInterval)self.delayMenu.indexOfSelectedItem;
    [self choosePhotoDirectory:@"选择这批照片的保存位置"
                    completion:^(NSURL *parent) {
                        [self capturePhotosIn:parent
                                        count:(NSUInteger)count
                                     interval:interval
                                        delay:delay
                                       single:NO];
                    }];
}

- (void)capturePhotosIn:(NSURL *)parent
                  count:(NSUInteger)count
               interval:(NSTimeInterval)interval
                  delay:(NSTimeInterval)delay
                 single:(BOOL)single {
    if (![self canTakePhoto]) return;
    CMVideoDimensions capture = photo_dimensions(self.sizeMenu.titleOfSelectedItem);
    ImageFormat fmt = (ImageFormat)self.formatMenu.indexOfSelectedItem;
    BOOL stabilize = (self.stabilizeCheck.state == NSControlStateValueOn);
    int rotation = [self selectedRotationDegrees];
    BOOL flipH = (self.flipHCheck.state == NSControlStateValueOn);
    BOOL flipV = (self.flipVCheck.state == NSControlStateValueOn);
    NSString *label = self.labelField.stringValue ?: @"";
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    NSString *camName = device.localizedName ?: @"";
    NSDictionary<NSString *, NSString *> *hwSnap = [self currentHardwareSnapshot];

    self.photoOperation = single ? PhotoSingle : PhotoMultiple;
    self.photoStatus.stringValue =
        delay > 0 ? [NSString stringWithFormat:@"延迟 %.0f 秒后拍摄…", delay] : @"正在采集清晰帧…";
    [self updatePhotoActions];
    CIContext *sharedContext = self.photoContext;

    dispatch_async(self.cameraQueue, ^{
        CameraStream *session = self.session;
        NSError *error = nil;
        NSURL *singleFile = nil;
        NSURL *directory = nil;
        if (session) {
            if (single) {
                singleFile = build_single_photo_url(parent, label, fmt, &error);
                directory = singleFile.URLByDeletingLastPathComponent;
            } else {
                directory = make_photo_directory(parent, label, &error);
            }
        }
        if (!directory) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.photoOperation = PhotoIdle;
                self.photoStatus.stringValue = error.localizedDescription ?: @"请先启动摄像头预览。";
                [self updatePhotoActions];
            });
            return;
        }

        PhotoBatch *batch = [PhotoBatch new];
        batch.rootDirectory = parent;
        batch.directory = directory;
        batch.singleFile = singleFile;
        batch.label = label;
        batch.cameraName = camName;
        batch.hwSnapshot = hwSnap;
        batch.imageFormat = fmt;
        batch.stabilize = stabilize;
        batch.rotation = rotation;
        batch.flipH = flipH;
        batch.flipV = flipV;
        batch.captureSize = capture;
        batch.total = count;
        batch.interval = interval;
        batch.frames = session.frames;
        batch.writer = dispatch_queue_create("camdeck.photos", DISPATCH_QUEUE_SERIAL);
        batch.context = sharedContext;

        __weak CameraWindow *weakSelf = self;
        batch.progress = ^(NSUInteger saved, BOOL done, NSString *message, NSURL *savedFile, double sharp) {
            dispatch_async(dispatch_get_main_queue(), ^{
                CameraWindow *window = weakSelf;
                if (!window || (!done && window.photoOperation == PhotoStopping)) return;
                if (savedFile) {
                    [window.savedHistory addObject:savedFile];
                    [window triggerFlashFeedback];
                    [window updateLabelCount];
                }
                if (single && saved == 1 && savedFile) {
                    window.photoStatus.stringValue = [NSString
                        stringWithFormat:@"已保存 %@ · 清晰度 %.0f", savedFile.lastPathComponent, sharp];
                } else {
                    window.photoStatus.stringValue = [NSString
                        stringWithFormat:@"%@ · %lu / %lu 张 · 清晰度 %.0f", message,
                                         (unsigned long)saved, (unsigned long)count, sharp];
                }
                if (done) {
                    window.photoOperation = PhotoIdle;
                    [window updatePhotoActions];
                }
            });
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastPhotoDirectory = directory;
            self.openPhotosButton.enabled = YES;
        });
        dispatch_async(session.frames, ^{
            batch.nextShot = NSProcessInfo.processInfo.systemUptime + delay;
            session.batch = batch;
        });
    });
}

// ============================================================================
// Camera Selection & Full UVC Sidebar Inspector
// ============================================================================

- (void)reloadCameras:(id)sender {
    AVCaptureDevice *previous = self.cameraMenu.selectedItem.representedObject;
    self.devices = cameras();
    [self.cameraMenu removeAllItems];
    AVCaptureDevice *picked = nil;
    for (AVCaptureDevice *device in self.devices) {
        NSMenuItem *item =
            [[NSMenuItem alloc] initWithTitle:device.localizedName action:NULL keyEquivalent:@""];
        item.representedObject = device;
        [self.cameraMenu.menu addItem:item];
        if ([device.uniqueID isEqualToString:previous.uniqueID]) picked = device;
    }
    picked = picked ?: find_camera(self.devices, nil);
    for (NSMenuItem *item in self.cameraMenu.itemArray) {
        if (item.representedObject == picked) [self.cameraMenu selectItem:item];
    }
    [self cameraChanged:nil];
}

- (void)cameraChanged:(id)sender {
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    NSMutableSet *sizes = [NSMutableSet set];
    for (AVCaptureDeviceFormat *format in device.formats) [sizes addObject:resolution(format)];
    [self.sizeMenu removeAllItems];
    NSArray *sorted = [[sizes allObjects]
        sortedArrayWithOptions:0
               usingComparator:^NSComparisonResult(NSString *a, NSString *b) {
                   return [a compare:b options:NSNumericSearch];
               }];
    [self.sizeMenu addItemsWithTitles:sorted];
    if (device.activeFormat) [self.sizeMenu selectItemWithTitle:resolution(device.activeFormat)];
    [self sizeChanged:nil];
}

- (void)sizeChanged:(id)sender {
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    [self.fpsMenu removeAllItems];
    for (NSNumber *fps in frame_rates(device, self.sizeMenu.titleOfSelectedItem)) {
        [self.fpsMenu addItemWithTitle:[NSString stringWithFormat:@"%.4g fps", fps.doubleValue]];
        self.fpsMenu.lastItem.representedObject = fps;
    }
    for (NSMenuItem *item in self.fpsMenu.itemArray) {
        if ([item.representedObject doubleValue] <= 30.001) [self.fpsMenu selectItem:item];
    }
    [self start:nil];
}

- (void)setHardwareControls:(NSArray<CameraControl *> *)controls {
    self.controls = controls;
    if (controls.count > 0 && controls.count == self.controlRows.count) {
        BOOL sameSpecs = YES;
        for (NSUInteger i = 0; i < controls.count; i++) {
            if (controls[i].address.spec != self.controlRows[i].control.address.spec) {
                sameSpecs = NO;
                break;
            }
        }
        if (sameSpecs) {
            for (NSUInteger i = 0; i < controls.count; i++) {
                CameraControl *control = controls[i];
                ControlRow *row = self.controlRows[i];
                row.control = control;
                if (row.popup) {
                    row.popup.enabled = control.writable;
                    for (NSMenuItem *item in row.popup.itemArray) {
                        if ([item.representedObject longLongValue] == control.current) {
                            [row.popup selectItem:item];
                            break;
                        }
                    }
                } else {
                    row.slider.minValue = control.minimum;
                    row.slider.maxValue = MAX(control.minimum + 1, control.maximum);
                    row.slider.doubleValue = control.current;
                    row.slider.enabled = control.writable;
                    row.field.stringValue = control_value(control, control.current);
                    row.field.enabled = control.writable;
                }
            }
            return;
        }
    }

    NSPoint savedOrigin = self.controlsScroll.contentView.bounds.origin;
    for (NSView *v in [self.controlsStack.arrangedSubviews copy]) {
        [self.controlsStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [self.controlRows removeAllObjects];

    if (!controls.count) {
        NSTextField *empty = [NSTextField labelWithString:@"此设备未提供可读取的 USB UVC 参数。"];
        empty.textColor = [NSColor secondaryLabelColor];
        [self.controlsStack addArrangedSubview:empty];
        self.lockManualButton.enabled = NO;
        self.resetDefaultButton.enabled = NO;
        return;
    }

    self.lockManualButton.enabled = YES;
    self.resetDefaultButton.enabled = YES;

    for (NSUInteger i = 0; i < controls.count; i++) {
        CameraControl *control = controls[i];
        ControlRow *row = [ControlRow new];
        row.control = control;

        NSTextField *nameLabel = [NSTextField labelWithString:@(control.address.spec->label)];
        nameLabel.font = [NSFont systemFontOfSize:11.5];
        [nameLabel.widthAnchor constraintEqualToConstant:92].active = YES;

        NSStackView *rowView = nil;
        if (control.choices.count) {
            NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            popup.controlSize = NSControlSizeSmall;
            popup.font = [NSFont systemFontOfSize:11.5];
            for (NSNumber *key in [[control.choices allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
                [popup addItemWithTitle:control.choices[key]];
                popup.lastItem.representedObject = key;
                if (key.longLongValue == control.current) [popup selectItem:popup.lastItem];
            }
            popup.enabled = control.writable;
            popup.tag = (NSInteger)i;
            popup.target = self;
            popup.action = @selector(popupControlChanged:);
            row.popup = popup;
            rowView = [NSStackView stackViewWithViews:@[ nameLabel, popup ]];
        } else {
            NSSlider *slider = [NSSlider sliderWithValue:control.current
                                                minValue:control.minimum
                                                maxValue:MAX(control.minimum + 1, control.maximum)
                                                  target:self
                                                  action:@selector(sliderControlChanged:)];
            slider.controlSize = NSControlSizeSmall;
            slider.continuous = YES;
            slider.enabled = control.writable;
            slider.tag = (NSInteger)i;

            NSTextField *field = [NSTextField textFieldWithString:control_value(control, control.current)];
            field.controlSize = NSControlSizeSmall;
            field.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
            field.enabled = control.writable;
            field.tag = (NSInteger)i;
            field.target = self;
            field.action = @selector(fieldControlCommitted:);
            [field.widthAnchor constraintEqualToConstant:58].active = YES;

            row.slider = slider;
            row.field = field;
            rowView = [NSStackView stackViewWithViews:@[ nameLabel, slider, field ]];
        }
        rowView.spacing = 6;
        [self.controlsStack addArrangedSubview:rowView];
        [rowView.widthAnchor constraintEqualToAnchor:self.controlsStack.widthAnchor].active = YES;
        [self.controlRows addObject:row];
    }
    [self.controlsScroll.contentView scrollToPoint:savedOrigin];
    [self.controlsScroll reflectScrolledClipView:self.controlsScroll.contentView];
}

- (void)popupControlChanged:(NSPopUpButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.controlRows.count) return;
    ControlRow *row = self.controlRows[idx];
    int64_t val = [sender.selectedItem.representedObject longLongValue];
    [self performHardwareUpdate:row.control value:val reloadAll:YES];
}

- (void)sliderControlChanged:(NSSlider *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.controlRows.count) return;
    ControlRow *row = self.controlRows[idx];
    CameraControl *c = row.control;
    int64_t val = c.minimum + llround((sender.doubleValue - c.minimum) / c.step) * c.step;
    val = MIN(val, c.minimum + (c.maximum - c.minimum) / c.step * c.step);
    val = MAX(val, c.minimum);
    row.field.stringValue = control_value(c, val);

    // Debounce live slider writes (120 ms) so USB stays responsive
    self.pendingSliderRow = row;
    self.pendingSliderValue = val;
    [self.sliderDebounceTimer invalidate];
    self.sliderDebounceTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.12
                                         target:self
                                       selector:@selector(flushSliderWrite:)
                                       userInfo:nil
                                        repeats:NO];
}

- (void)flushSliderWrite:(NSTimer *)timer {
    ControlRow *row = self.pendingSliderRow;
    int64_t val = self.pendingSliderValue;
    self.pendingSliderRow = nil;
    if (!row) return;
    [self performHardwareUpdate:row.control value:val reloadAll:NO];
}

- (void)fieldControlCommitted:(NSTextField *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.controlRows.count) return;
    ControlRow *row = self.controlRows[idx];
    CameraControl *c = row.control;
    NSScanner *scanner = [NSScanner scannerWithString:sender.stringValue];
    double number = 0;
    if (![scanner scanDouble:&number] || !scanner.isAtEnd || !isfinite(number)) {
        self.parameterStatus.stringValue = @"请输入有效数字。";
        sender.stringValue = control_value(c, c.current);
        return;
    }
    double raw = number / c.address.spec->scale;
    int64_t clamped = llround(raw);
    clamped = MAX(c.minimum, MIN(c.maximum, clamped));
    clamped = c.minimum + ((clamped - c.minimum) / c.step) * c.step;
    row.slider.doubleValue = clamped;
    sender.stringValue = control_value(c, clamped);
    [self.window makeFirstResponder:nil];
    [self performHardwareUpdate:c value:clamped reloadAll:NO];
}

- (void)performHardwareUpdate:(CameraControl *)control value:(int64_t)value reloadAll:(BOOL)reloadAll {
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    if (!device) return;
    NSInteger generation = self.generation;
    self.parameterStatus.stringValue = control ? @"正在写入参数…" : @"正在读取设备参数…";
    dispatch_async(self.cameraQueue, ^{
        NSString *error = control ? write_control(device, control, value) : nil;
        NSArray *controls = (reloadAll || !control) ? read_controls(device) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            if (controls) {
                [self setHardwareControls:controls];
            } else if (control && !error) {
                control.current = value;
            }
            if (control) {
                self.parameterStatus.stringValue =
                    error ?: [NSString stringWithFormat:@"已应用 %@：%@",
                                                        @(control.address.spec->label),
                                                        control_value(control, value)];
            } else {
                self.parameterStatus.stringValue = @"参数已刷新。";
            }
        });
    });
}

- (void)refreshControls:(id)sender {
    [self performHardwareUpdate:nil value:0 reloadAll:YES];
}

- (void)lockManualMode:(id)sender {
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    if (!device) return;
    NSInteger generation = self.generation;
    self.parameterStatus.stringValue = @"正在锁定手动曝光、白平衡与对焦…";
    dispatch_async(self.cameraQueue, ^{
        apply_control_map(device, @{@"exposure_mode" : @1, @"wb_mode" : @0, @"focus_mode" : @0});
        NSArray *controls = read_controls(device);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            [self setHardwareControls:controls];
            self.parameterStatus.stringValue = @"已锁定为手动模式（防止色温与曝光漂移）。";
        });
    });
}

- (void)resetDefaults:(id)sender {
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    if (!device) return;
    NSInteger generation = self.generation;
    self.parameterStatus.stringValue = @"正在恢复硬件出厂默认值…";
    dispatch_async(self.cameraQueue, ^{
        reset_controls_to_default(device);
        NSArray *controls = read_controls(device);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            [self setHardwareControls:controls];
            self.parameterStatus.stringValue = @"已恢复硬件出厂默认值。";
        });
    });
}

// ============================================================================
// Presets (Hardware + Dataset Settings)
// ============================================================================

- (void)reloadPresetsMenu {
    NSDictionary *presets = load_presets();
    NSString *prev = self.presetMenu.titleOfSelectedItem;
    [self.presetMenu removeAllItems];
    NSArray *names = [[presets allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    if (names.count) {
        [self.presetMenu addItemsWithTitles:names];
        if (prev && [names containsObject:prev]) [self.presetMenu selectItemWithTitle:prev];
        self.presetMenu.enabled = YES;
    } else {
        [self.presetMenu addItemWithTitle:@"暂无预设"];
        self.presetMenu.enabled = NO;
    }
}

- (void)savePreset:(id)sender {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"保存拍摄与硬件预设";
    alert.informativeText = @"将同时保存当前 UVC 硬件参数、分辨率、格式与防抖配置：";
    [alert addButtonWithTitle:@"保存"];
    [alert addButtonWithTitle:@"取消"];
    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 240, 24)];
    input.placeholderString = @"例如：白底-环形灯";
    alert.accessoryView = input;
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *name = [input.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!name.length) return;

    NSMutableDictionary *uvc = [NSMutableDictionary dictionary];
    for (CameraControl *c in self.controls) {
        uvc[@(c.address.spec->key)] = @(c.current);
    }
    NSMutableDictionary *presets = load_presets();
    presets[name] = @{
        @"uvc" : uvc,
        @"format" : @(self.formatMenu.indexOfSelectedItem),
        @"delay" : @(self.delayMenu.indexOfSelectedItem),
        @"overlay" : @(self.overlayMenu.indexOfSelectedItem),
        @"rotation" : @(self.rotationMenu.indexOfSelectedItem),
        @"flipH" : @(self.flipHCheck.state == NSControlStateValueOn),
        @"flipV" : @(self.flipVCheck.state == NSControlStateValueOn),
        @"stabilize" : @(self.stabilizeCheck.state == NSControlStateValueOn),
        @"label" : self.labelField.stringValue ?: @"",
        @"directory" : self.singlePhotoDirectory.path ?: @"",
    };
    save_presets(presets);
    [self reloadPresetsMenu];
    [self.presetMenu selectItemWithTitle:name];
    self.parameterStatus.stringValue = [NSString stringWithFormat:@"已保存预设「%@」。", name];
}

- (void)applyPreset:(id)sender {
    if (!self.presetMenu.enabled) return;
    NSString *name = self.presetMenu.titleOfSelectedItem;
    NSDictionary *preset = load_presets()[name];
    if (![preset isKindOfClass:[NSDictionary class]]) return;

    if (preset[@"format"]) [self.formatMenu selectItemAtIndex:[preset[@"format"] integerValue]];
    if (preset[@"delay"]) [self.delayMenu selectItemAtIndex:[preset[@"delay"] integerValue]];
    if (preset[@"overlay"]) {
        [self.overlayMenu selectItemAtIndex:[preset[@"overlay"] integerValue]];
        [self overlayChanged:nil];
    }
    if (preset[@"rotation"]) {
        [self.rotationMenu selectItemAtIndex:[preset[@"rotation"] integerValue]];
    }
    if (preset[@"flipH"]) {
        self.flipHCheck.state = [preset[@"flipH"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (preset[@"flipV"]) {
        self.flipVCheck.state = [preset[@"flipV"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
    [self orientationChanged:nil];
    if (preset[@"stabilize"]) {
        self.stabilizeCheck.state = [preset[@"stabilize"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if ([preset[@"label"] isKindOfClass:[NSString class]]) {
        self.labelField.stringValue = preset[@"label"];
    }
    NSString *dir = preset[@"directory"];
    if ([dir isKindOfClass:[NSString class]] && dir.length &&
        [NSFileManager.defaultManager fileExistsAtPath:dir]) {
        [self setSinglePhotoFolder:[NSURL fileURLWithPath:dir isDirectory:YES]];
    }
    [self updateLabelCount];

    NSDictionary *uvc = preset[@"uvc"];
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    if (device && [uvc isKindOfClass:[NSDictionary class]] && uvc.count) {
        NSInteger generation = self.generation;
        self.parameterStatus.stringValue = [NSString stringWithFormat:@"正在应用预设「%@」…", name];
        dispatch_async(self.cameraQueue, ^{
            apply_control_map(device, uvc);
            NSArray *controls = read_controls(device);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.generation) return;
                [self setHardwareControls:controls];
                self.parameterStatus.stringValue = [NSString stringWithFormat:@"已加载预设「%@」。", name];
            });
        });
    } else {
        self.parameterStatus.stringValue = [NSString stringWithFormat:@"已加载预设「%@」。", name];
    }
}

- (void)deletePreset:(id)sender {
    if (!self.presetMenu.enabled) return;
    NSString *name = self.presetMenu.titleOfSelectedItem;
    NSMutableDictionary *presets = load_presets();
    [presets removeObjectForKey:name];
    save_presets(presets);
    [self reloadPresetsMenu];
    self.parameterStatus.stringValue = [NSString stringWithFormat:@"已删除预设「%@」。", name];
}

static NSDictionary *normalize_imported_preset(NSDictionary *raw) {
    NSMutableDictionary *out = [raw mutableCopy];
    // Map Windows format_key ("jpg95"/"jpg98"/"png") -> macOS index (0/1/2)
    if (!out[@"format"] && [out[@"format_key"] isKindOfClass:[NSString class]]) {
        NSString *fk = out[@"format_key"];
        if ([fk isEqualToString:@"jpg98"]) out[@"format"] = @1;
        else if ([fk isEqualToString:@"png"]) out[@"format"] = @2;
        else out[@"format"] = @0;
    }
    // Map Windows overlay label -> macOS index (0..3)
    if ([out[@"overlay"] isKindOfClass:[NSString class]]) {
        NSArray *names = @[ @"无", @"中心十字", @"九宫格", @"1:1 方框" ];
        NSUInteger idx = [names indexOfObject:out[@"overlay"]];
        out[@"overlay"] = @(idx == NSNotFound ? 1 : (NSInteger)idx);
    }
    // Map Windows rotation string ("0°"/"90°"/"180°"/"270°") or degrees -> index (0..3)
    id rot = out[@"rotation"];
    if ([rot isKindOfClass:[NSString class]]) {
        NSInteger deg = [rot integerValue];
        out[@"rotation"] = @((deg / 90) % 4);
    } else if ([rot isKindOfClass:[NSNumber class]] && [rot integerValue] >= 90) {
        out[@"rotation"] = @(([rot integerValue] / 90) % 4);
    }
    if (!out[@"flipH"] && out[@"flip_h"]) out[@"flipH"] = out[@"flip_h"];
    if (!out[@"flipV"] && out[@"flip_v"]) out[@"flipV"] = out[@"flip_v"];
    if (!out[@"directory"] && [out[@"single_folder"] isKindOfClass:[NSString class]]) {
        out[@"directory"] = out[@"single_folder"];
    }
    if ([out[@"delay"] isKindOfClass:[NSString class]]) {
        out[@"delay"] = @([out[@"delay"] integerValue]);
    }
    return out;
}

- (void)exportPresets:(id)sender {
    NSDictionary *presets = load_presets();
    if (!presets.count) {
        self.parameterStatus.stringValue = @"当前没有可导出的预设，请先保存预设。";
        return;
    }
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.title = @"导出预设";
    panel.nameFieldStringValue = @"camdeck-presets.json";
    panel.canCreateDirectories = YES;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                      if (response != NSModalResponseOK || !panel.URL) return;
                      NSDateFormatter *iso = [NSDateFormatter new];
                      iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                      iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss";
                      NSDictionary *envelope = @{
                          @"schema" : @"camdeck-presets-v1",
                          @"exported_at" : [iso stringFromDate:[NSDate date]],
                          @"presets" : presets,
                      };
                      NSError *error = nil;
                      NSData *data =
                          [NSJSONSerialization dataWithJSONObject:envelope
                                                          options:NSJSONWritingPrettyPrinted
                                                            error:&error];
                      if (!data || ![data writeToURL:panel.URL options:NSDataWritingAtomic error:&error]) {
                          self.parameterStatus.stringValue =
                              [@"导出预设失败：" stringByAppendingString:error.localizedDescription ?: @"未知错误"];
                          return;
                      }
                      self.parameterStatus.stringValue =
                          [NSString stringWithFormat:@"已导出 %lu 个预设至 %@。",
                                                     (unsigned long)presets.count,
                                                     panel.URL.lastPathComponent];
                  }];
}

- (void)importPresets:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"导入预设";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                      if (response != NSModalResponseOK || !panel.URL) return;
                      NSError *error = nil;
                      NSData *data = [NSData dataWithContentsOfURL:panel.URL options:0 error:&error];
                      id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
                      if (![obj isKindOfClass:[NSDictionary class]]) {
                          self.parameterStatus.stringValue = @"预设文件格式无效。";
                          return;
                      }
                      NSDictionary *rootDict = (NSDictionary *)obj;
                      NSDictionary *incoming =
                          [rootDict[@"schema"] isEqual:@"camdeck-presets-v1"] ? rootDict[@"presets"] : rootDict;
                      if (![incoming isKindOfClass:[NSDictionary class]]) {
                          self.parameterStatus.stringValue = @"预设文件缺少有效的 presets 数据。";
                          return;
                      }
                      NSMutableDictionary *existing = load_presets();
                      NSUInteger imported = 0;
                      for (id key in incoming) {
                          if (![key isKindOfClass:[NSString class]]) continue;
                          NSString *name = [key stringByTrimmingCharactersInSet:
                              NSCharacterSet.whitespaceAndNewlineCharacterSet];
                          id val = incoming[key];
                          if (!name.length || ![val isKindOfClass:[NSDictionary class]]) continue;
                          existing[name] = normalize_imported_preset((NSDictionary *)val);
                          imported++;
                      }
                      if (imported) {
                          save_presets(existing);
                          [self reloadPresetsMenu];
                          self.parameterStatus.stringValue =
                              [NSString stringWithFormat:@"已导入 %lu 个预设。", (unsigned long)imported];
                      } else {
                          self.parameterStatus.stringValue = @"文件中未找到有效预设。";
                      }
                  }];
}

// ============================================================================
// Preview & Stream Lifecycle
// ============================================================================

- (void)attachPreview:(AVSampleBufferDisplayLayer *)layer {
    [self.previewLayer removeFromSuperlayer];
    self.previewLayer = layer;
    self.preview.videoLayer = layer;
    if (!layer) return;
    self.previewLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    [self.preview.layer insertSublayer:self.previewLayer atIndex:0];
    [self.preview applyVideoTransform];
}

- (void)start:(id)sender {
    self.photoReady = NO;
    self.peakSharpness = 0.0;
    [self.autoTrigger reset];
    self.photoStatus.stringValue = @"";
    [self updatePhotoActions];
    NSInteger generation = ++self.generation;
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    NSString *size = self.sizeMenu.titleOfSelectedItem;
    double fps = [self.fpsMenu.selectedItem.representedObject doubleValue];
    CMVideoDimensions dimensions = photo_dimensions(size);
    self.refreshButton.enabled = NO;
    [self setHardwareControls:@[]];
    [self attachPreview:nil];

    if (!device || !size || !fps) {
        self.status.stringValue = @"未找到可用摄像头。连接后点击「刷新设备」。";
    } else {
        self.status.stringValue = @"正在启动预览…";
    }
    AVAuthorizationStatus authorization =
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (device && authorization == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                                 completionHandler:^(BOOL granted) {
                                     dispatch_async(dispatch_get_main_queue(), ^{
                                         if (generation == self.generation) [self start:nil];
                                     });
                                 }];
        return;
    }
    if (device && authorization != AVAuthorizationStatusAuthorized) {
        self.status.stringValue =
            @"请在「系统设置 → 隐私与安全性 → 摄像头」授权，然后点击「刷新设备」。";
    }

    AVSampleBufferDisplayLayer *previewLayer =
        device && size && fps && authorization == AVAuthorizationStatusAuthorized
            ? [AVSampleBufferDisplayLayer layer]
            : nil;
    [self attachPreview:previewLayer];
    __weak CameraWindow *weakSelf = self;
    dispatch_async(self.cameraQueue, ^{
        [self.session stop];
        self.session = nil;
        NSError *error = nil;
        if (previewLayer) {
            FrameMonitor *monitor = [FrameMonitor new];
            monitor.report = ^(int width, int height, double rate) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    CameraWindow *window = weakSelf;
                    if (window && generation == window.generation) {
                        window.status.stringValue =
                            [NSString stringWithFormat:@"采集 %d × %d · 实测 %.1f fps（设定 %.4g fps）",
                                                       width, height, rate, fps];
                        BOOL ready = same_dimensions(dimensions, (CMVideoDimensions){width, height});
                        if (window.photoReady != ready) {
                            window.photoReady = ready;
                            [window updatePhotoActions];
                        }
                    }
                });
            };
            void (^onMetrics)(double, double) = ^(double sharpness, double motion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    CameraWindow *window = weakSelf;
                    if (!window || generation != window.generation) return;
                    if (sharpness > window.peakSharpness) window.peakSharpness = sharpness;
                    BOOL autoOn = (window.autoTriggerCheck.state == NSControlStateValueOn);
                    NSString *tag = autoOn ? (window.autoTrigger.moving ? @" · 检测稳定中…" : @" · 等待目标") : @"";
                    window.focusStatus.stringValue =
                        [NSString stringWithFormat:@"清晰度 %.0f（峰值 %.0f）· 抖动 %.1f%@",
                                                   sharpness, window.peakSharpness, motion, tag];
                    if (autoOn && [window canTakePhoto] && window.singlePhotoDirectory) {
                        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                        if ([window.autoTrigger updateWithMotion:motion now:now]) {
                            [window takeSinglePhotoWithAuto:YES];
                        }
                    }
                });
            };
            self.session = start_camera(device, size, fps, monitor, previewLayer, onMetrics, &error);
        }
        BOOL running = self.session != nil;
        NSArray *controls = device ? read_controls(device) : @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            [self setHardwareControls:controls];
            self.refreshButton.enabled = device != nil;
            if (error) {
                self.status.stringValue = error.localizedDescription;
            } else if (running && [self.status.stringValue isEqualToString:@"正在启动预览…"]) {
                self.status.stringValue = @"预览已启动，正在等待画面…";
            }
        });
        if (running) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                               if (generation == self.generation &&
                                   [self.status.stringValue hasPrefix:@"预览已启动"]) {
                                   self.status.stringValue =
                                       @"还没收到画面。可切换分辨率或帧率，再检查摄像头连接。";
                               }
                           });
        }
    });
}

// ============================================================================
// Auto-Updater (GitHub Releases + SHA256 Verification + Self-Replace)
// ============================================================================

static NSArray<NSNumber *> *parse_version_parts(NSString *version) {
    NSString *trimmed = [version stringByTrimmingCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"vV \t\r\n"]];
    NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
    for (NSString *chunk in [trimmed componentsSeparatedByString:@"."]) {
        [parts addObject:@(chunk.integerValue)];
    }
    return parts;
}

static BOOL is_newer_version(NSString *latest, NSString *current) {
    NSArray<NSNumber *> *a = parse_version_parts(latest);
    NSArray<NSNumber *> *b = parse_version_parts(current);
    NSUInteger count = MAX(a.count, b.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSInteger av = i < a.count ? a[i].integerValue : 0;
        NSInteger bv = i < b.count ? b[i].integerValue : 0;
        if (av != bv) return av > bv;
    }
    return NO;
}

static NSString *sha256_of_file(NSURL *fileURL) {
    NSData *data = [NSData dataWithContentsOfURL:fileURL options:NSDataReadingMappedIfSafe error:nil];
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString *find_expected_sha256(NSString *sumsText, NSString *filename) {
    for (NSString *rawLine in [sumsText componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (line.length < 66) continue;
        NSString *hash = [[line substringToIndex:64] lowercaseString];
        NSString *rest = [[line substringFromIndex:64] stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@" \t*"]];
        if ([rest isEqualToString:filename]) return hash;
    }
    return nil;
}

static void cleanup_update_temp_dirs(void) {
    NSString *tmp = NSTemporaryDirectory();
    NSArray<NSString *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtPath:tmp error:nil];
    for (NSString *name in items) {
        if ([name hasPrefix:@"camdeck-update-"]) {
            [NSFileManager.defaultManager removeItemAtPath:[tmp stringByAppendingPathComponent:name]
                                                     error:nil];
        }
    }
}

- (void)checkUpdatesManually:(id)sender {
    [self checkUpdatesSilent:NO];
}

- (void)presentUpdateResultWithTag:(NSString *)tag
                              body:(NSString *)body
                           htmlURL:(NSString *)htmlURL
                         assetName:(NSString *)assetName
                          assetURL:(NSString *)assetURL
                       checksumURL:(NSString *)checksumURL
                            silent:(BOOL)silent {
    NSString *current = @(CAMDECK_VERSION);
    if (!tag.length || !is_newer_version(tag, current)) {
        if (!silent) {
            self.photoStatus.stringValue =
                [NSString stringWithFormat:@"当前已是最新版本（v%@）。", current];
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"当前已是最新版本";
            alert.informativeText =
                [NSString stringWithFormat:@"CamDeck v%@ 已是最新版本。", current];
            [alert runModal];
        }
        return;
    }
    if (!assetURL.length) return;
    NSString *summary = body ?: @"";
    if (summary.length > 400) summary = [[summary substringToIndex:400] stringByAppendingString:@"…"];

    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"发现新版本 CamDeck %@", tag];
    alert.informativeText =
        [NSString stringWithFormat:@"当前版本 v%@。\n\n%@", current,
                                   summary.length ? summary : @"包含最新稳定性与功能优化。"];
    [alert addButtonWithTitle:@"立即下载并更新"];
    [alert addButtonWithTitle:@"前往下载页"];
    [alert addButtonWithTitle:@"稍后再说"];
    NSModalResponse choice = [alert runModal];
    if (choice == NSAlertFirstButtonReturn) {
        [self downloadAndInstallAsset:assetName
                              fromURL:assetURL
                          checksumURL:checksumURL
                              version:tag];
    } else if (choice == NSAlertSecondButtonReturn) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:htmlURL]];
    }
}

- (void)checkUpdatesFallbackSilent:(BOOL)silent {
    NSURL *webURL = [NSURL URLWithString:@"https://github.com/LightKing2007/camdeck/releases/latest"];
    NSMutableURLRequest *req =
        [NSMutableURLRequest requestWithURL:webURL
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:10.0];
    req.HTTPMethod = @"HEAD";
    [req setValue:[NSString stringWithFormat:@"CamDeck/%s", CAMDECK_VERSION]
forHTTPHeaderField:@"User-Agent"];

    __weak CameraWindow *weakSelf = self;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession
        dataTaskWithRequest:req
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
              dispatch_async(dispatch_get_main_queue(), ^{
                  CameraWindow *w = weakSelf;
                  if (!w) return;
                  NSString *finalURL = response.URL.absoluteString ?: @"";
                  NSRange marker = [finalURL rangeOfString:@"/releases/tag/"];
                  if (error || marker.location == NSNotFound) {
                      if (!silent) {
                          w.photoStatus.stringValue = @"检查更新失败，请检查网络连接。";
                      }
                      return;
                  }
                  NSString *tag = [finalURL substringFromIndex:NSMaxRange(marker)];
                  NSRange queryPos = [tag rangeOfCharacterFromSet:
                      [NSCharacterSet characterSetWithCharactersInString:@"/?#"]];
                  if (queryPos.location != NSNotFound) tag = [tag substringToIndex:queryPos.location];
                  NSString *ver = [tag stringByTrimmingCharactersInSet:
                      [NSCharacterSet characterSetWithCharactersInString:@"vV"]];
                  NSString *assetName = [NSString stringWithFormat:@"CamDeck-%@-macos-universal.zip", ver];
                  NSString *baseDL =
                      [NSString stringWithFormat:@"https://github.com/LightKing2007/camdeck/releases/download/%@", tag];
                  [w presentUpdateResultWithTag:tag
                                           body:@""
                                        htmlURL:finalURL
                                      assetName:assetName
                                       assetURL:[baseDL stringByAppendingFormat:@"/%@", assetName]
                                    checksumURL:[baseDL stringByAppendingString:@"/SHA256SUMS.txt"]
                                         silent:silent];
              });
          }];
    [task resume];
}

- (void)checkUpdatesSilent:(BOOL)silent {
    if (!silent) self.photoStatus.stringValue = @"正在检查新版本…";
    NSURL *apiURL = [NSURL URLWithString:@"https://api.github.com/repos/LightKing2007/camdeck/releases/latest"];
    NSMutableURLRequest *req =
        [NSMutableURLRequest requestWithURL:apiURL
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:10.0];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [req setValue:[NSString stringWithFormat:@"CamDeck/%s", CAMDECK_VERSION]
forHTTPHeaderField:@"User-Agent"];

    __weak CameraWindow *weakSelf = self;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession
        dataTaskWithRequest:req
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
              dispatch_async(dispatch_get_main_queue(), ^{
                  CameraWindow *w = weakSelf;
                  if (!w) return;
                  NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                                         ? ((NSHTTPURLResponse *)response).statusCode
                                         : 0;
                  NSDictionary *json = (!error && status == 200 && data)
                                           ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
                                           : nil;
                  NSString *tag = ([json isKindOfClass:[NSDictionary class]] &&
                                   [json[@"tag_name"] isKindOfClass:[NSString class]])
                                      ? json[@"tag_name"]
                                      : @"";
                  if (!tag.length) {
                      // Fallback to rate-limit-free GitHub web redirect
                      [w checkUpdatesFallbackSilent:silent];
                      return;
                  }

                  NSString *assetName = nil, *assetURL = nil, *checksumURL = nil;
                  NSArray *assets = [json[@"assets"] isKindOfClass:[NSArray class]] ? json[@"assets"] : @[];
                  for (NSDictionary *asset in assets) {
                      if (![asset isKindOfClass:[NSDictionary class]]) continue;
                      NSString *name = asset[@"name"];
                      NSString *url = asset[@"browser_download_url"];
                      if (![name isKindOfClass:[NSString class]] || ![url isKindOfClass:[NSString class]]) continue;
                      if ([name hasSuffix:@"-macos-universal.zip"]) {
                          assetName = name;
                          assetURL = url;
                      } else if ([name isEqualToString:@"SHA256SUMS.txt"]) {
                          checksumURL = url;
                      }
                  }
                  NSString *htmlURL = [json[@"html_url"] isKindOfClass:[NSString class]]
                                          ? json[@"html_url"]
                                          : @"https://github.com/LightKing2007/camdeck/releases";
                  NSString *body = [json[@"body"] isKindOfClass:[NSString class]] ? json[@"body"] : @"";
                  [w presentUpdateResultWithTag:tag
                                           body:body
                                        htmlURL:htmlURL
                                      assetName:assetName
                                       assetURL:assetURL
                                    checksumURL:checksumURL
                                         silent:silent];
              });
          }];
    [task resume];
}

- (void)downloadAndInstallAsset:(NSString *)assetName
                        fromURL:(NSString *)assetURL
                    checksumURL:(NSString *)checksumURL
                        version:(NSString *)tag {
    self.photoStatus.stringValue = [NSString stringWithFormat:@"正在下载 %@ 并校验 SHA256…", tag];
    NSURL *url = [NSURL URLWithString:assetURL];
    __weak CameraWindow *weakSelf = self;

    NSURLSessionDownloadTask *task = [NSURLSession.sharedSession
        downloadTaskWithURL:url
          completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
              if (error || !location) {
                  dispatch_async(dispatch_get_main_queue(), ^{
                      weakSelf.photoStatus.stringValue = @"下载更新失败，请稍后重试。";
                  });
                  return;
              }
              NSString *stagePath =
                  [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"camdeck-update-" stringByAppendingString:NSUUID.UUID.UUIDString]];
              NSURL *stageURL = [NSURL fileURLWithPath:stagePath isDirectory:YES];
              [NSFileManager.defaultManager createDirectoryAtURL:stageURL
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil];
              NSURL *zipURL = [stageURL URLByAppendingPathComponent:assetName];
              [NSFileManager.defaultManager moveItemAtURL:location toURL:zipURL error:nil];

              // Verify SHA256 against SHA256SUMS.txt if available
              if (checksumURL.length) {
                  NSData *sumsData = [NSData dataWithContentsOfURL:[NSURL URLWithString:checksumURL]];
                  if (sumsData) {
                      NSString *sumsText = [[NSString alloc] initWithData:sumsData encoding:NSUTF8StringEncoding];
                      NSString *expected = find_expected_sha256(sumsText ?: @"", assetName);
                      NSString *actual = sha256_of_file(zipURL);
                      if (expected.length && ![expected isEqualToString:actual]) {
                          [NSFileManager.defaultManager removeItemAtURL:stageURL error:nil];
                          dispatch_async(dispatch_get_main_queue(), ^{
                              weakSelf.photoStatus.stringValue = @"安装包 SHA256 校验失败，已中止更新。";
                          });
                          return;
                      }
                  }
              }

              // Extract .app via ditto
              NSTask *unzip = [NSTask new];
              unzip.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
              unzip.arguments = @[ @"-x", @"-k", zipURL.path, stagePath ];
              [unzip launchAndReturnError:nil];
              [unzip waitUntilExit];
              NSURL *extractedApp = [stageURL URLByAppendingPathComponent:@"CamDeck.app"];
              if (unzip.terminationStatus != 0 ||
                  ![NSFileManager.defaultManager fileExistsAtPath:extractedApp.path]) {
                  [NSFileManager.defaultManager removeItemAtURL:stageURL error:nil];
                  dispatch_async(dispatch_get_main_queue(), ^{
                      weakSelf.photoStatus.stringValue = @"解压更新包失败。";
                  });
                  return;
              }

              NSString *currentBundle = NSBundle.mainBundle.bundlePath;
              NSString *parentDir = currentBundle.stringByDeletingLastPathComponent;
              BOOL canReplace = [currentBundle hasSuffix:@".app"] &&
                                [NSFileManager.defaultManager isWritableFileAtPath:parentDir];
              dispatch_async(dispatch_get_main_queue(), ^{
                  if (!canReplace) {
                      weakSelf.photoStatus.stringValue = @"已下载新版 CamDeck.app，请在访达中拖入「应用程序」。";
                      [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ extractedApp ]];
                      return;
                  }
                  NSString *script =
                      @"pid=$1; src=$2; dst=$3; stage=$4; "
                       "while kill -0 \"$pid\" 2>/dev/null; do sleep 0.2; done; "
                       "rm -rf \"$dst\" && mv \"$src\" \"$dst\" && "
                       "xattr -dr com.apple.quarantine \"$dst\" 2>/dev/null; "
                       "open \"$dst\"; rm -rf \"$stage\"";
                  NSTask *swap = [NSTask new];
                  swap.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
                  swap.arguments = @[
                      @"-c", script, @"camdeck-updater",
                      [NSString stringWithFormat:@"%d", getpid()],
                      extractedApp.path, currentBundle, stagePath
                  ];
                  [swap launchAndReturnError:nil];
                  [NSApp terminate:nil];
              });
          }];
    [task resume];
}
@end

// ============================================================================
// CLI Entrypoint (list / check / --version / GUI)
// ============================================================================

static void print_json(id value) {
    NSData *data =
        [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingPrettyPrinted error:NULL];
    fwrite(data.bytes, 1, data.length, stdout);
    puts("");
}

static int list_cameras(void) {
    NSMutableArray *result = [NSMutableArray array];
    for (AVCaptureDevice *device in cameras()) {
        NSMutableDictionary *modes = [NSMutableDictionary dictionary];
        NSMutableArray *controls = [NSMutableArray array];
        for (AVCaptureDeviceFormat *format in device.formats) modes[resolution(format)] = @[];
        for (NSString *size in [modes allKeys]) modes[size] = frame_rates(device, size);
        for (CameraControl *control in read_controls(device)) {
            NSMutableDictionary *entry = [@{
                @"name" : @(control.address.spec->label),
                @"value" : control_value(control, control.current),
                @"writable" : @(control.writable)
            } mutableCopy];
            if (control.choices) {
                entry[@"choices"] = [control.choices allValues];
            } else {
                entry[@"range"] = @[
                    control_value(control, control.minimum),
                    control_value(control, control.maximum),
                    control_value(control, control.step),
                ];
            }
            [controls addObject:entry];
        }
        [result addObject:@{
            @"name" : device.localizedName,
            @"modes" : modes,
            @"controls" : controls,
        }];
    }
    print_json(result);
    return result.count ? 0 : 1;
}

static int check_capture(AVCaptureDevice *device, NSString *size, double fps) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] !=
        AVAuthorizationStatusAuthorized) {
        fputs("应用还没有摄像头权限。请先运行预览窗口并允许访问。\n", stderr);
        return 2;
    }
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block int width = 0, height = 0;
    __block double measured = 0;
    __block NSUInteger measurementWindows = 0;
    FrameMonitor *monitor = [FrameMonitor new];
    monitor.report = ^(int w, int h, double rate) {
        if (++measurementWindows >= 2 && !width) {
            width = w;
            height = h;
            measured = rate;
            dispatch_semaphore_signal(ready);
        }
    };
    NSError *error = nil;
    CameraStream *session = start_camera(device, size, fps, monitor, nil, nil, &error);
    if (!session) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    long timedOut =
        dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC));
    [session stop];
    if (timedOut) {
        fputs("摄像头已启动，8 秒内没有收到可供测量的视频帧。\n", stderr);
        return 1;
    }
    print_json(@{
        @"name" : device.localizedName,
        @"width" : @(width),
        @"height" : @(height),
        @"fps" : @(measured),
        @"requested_fps" : @(fps),
    });
    return [size isEqualToString:[NSString stringWithFormat:@"%dx%d", width, height]] ? 0 : 1;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && (strcmp(argv[1], "--version") == 0 || strcmp(argv[1], "-V") == 0)) {
            printf("CamDeck %s\n", CAMDECK_VERSION);
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "list") == 0) return list_cameras();
        if (argc == 5 && strcmp(argv[1], "check") == 0) {
            AVCaptureDevice *device = find_camera(cameras(), @(argv[2]));
            if (!device) {
                fputs("未找到所选摄像头。请运行 --list。\n", stderr);
                return 1;
            }
            return check_capture(device, @(argv[3]), strtod(argv[4], NULL));
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        CameraWindow *application = [CameraWindow new];
        NSApp.delegate = application;
        [NSApp run];
    }
    return 0;
}
