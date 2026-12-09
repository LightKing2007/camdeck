#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMediaIO/CMIOHardware.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>
#import <ImageIO/ImageIO.h>
#import <math.h>
#import <string.h>

#ifndef CAMDECK_VERSION
#define CAMDECK_VERSION "1.1.0"
#endif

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

typedef enum { CameraTerminal = 2, ProcessingUnit = 5 } UnitType;

typedef struct {
    const char *label;
    UnitType type;
    uint8_t bit, selector, length;
    BOOL signedValue;
    double scale;
} UVCSpec;

// UVC 1.x VideoControl selectors and descriptor bitmap indexes.
static const UVCSpec specs[] = {
    {"曝光模式", CameraTerminal, 1, 0x02, 1, NO, 1},
    {"曝光时间（ms）", CameraTerminal, 3, 0x04, 4, NO, 0.1},
    {"增益", ProcessingUnit, 9, 0x04, 2, NO, 1},
    {"亮度", ProcessingUnit, 0, 0x02, 2, YES, 1},
    {"对比度", ProcessingUnit, 1, 0x03, 2, NO, 1},
    {"饱和度", ProcessingUnit, 3, 0x07, 2, NO, 1},
    {"锐度", ProcessingUnit, 4, 0x08, 2, NO, 1},
    {"伽马", ProcessingUnit, 5, 0x09, 2, NO, 1},
    {"白平衡模式", ProcessingUnit, 12, 0x0b, 1, NO, 1},
    {"色温（K）", ProcessingUnit, 6, 0x0a, 2, NO, 1},
    {"对焦模式", CameraTerminal, 17, 0x08, 1, NO, 1},
    {"焦点位置", CameraTerminal, 5, 0x06, 2, NO, 1},
};

typedef struct {
    uint8_t unit, interfaceNumber;
    const UVCSpec *spec;
} UVCAddress;

@interface CameraControl : NSObject
@property UVCAddress address;
@property int64_t current, minimum, maximum, step;
@property BOOL writable;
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
    GetInfo = 0x86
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
    int64_t info = 0, current = 0, minimum = 0, maximum = 0, step = 1;
    if (!transfer(usb, address, GetInfo, &info) || !(info & 1) ||
        !transfer(usb, address, GetCurrent, &current)) {
        return nil;
    }
    CameraControl *control = [CameraControl new];
    control.address = address;
    control.current = current;
    control.choices = control_choices(usb, address, current);
    control.writable = (info & 2) && !(info & 4);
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
        error = @"设备当前禁止写入。请检查对应的自动模式。";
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

static NSString *save_photo(CMSampleBufferRef sample, CIContext *context, CMVideoDimensions capture,
                            NSURL *file) {
    CVImageBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (!pixels || !same_dimensions(capture, (CMVideoDimensions){(int)CVPixelBufferGetWidth(pixels),
                                                                 (int)CVPixelBufferGetHeight(pixels)})) {
        return @"采集帧的像素尺寸发生变化。";
    }
    CIImage *image = [CIImage imageWithCVPixelBuffer:pixels];
    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef jpegImage =
        [context createCGImage:image fromRect:image.extent format:kCIFormatRGBA8 colorSpace:sRGB];
    CGColorSpaceRelease(sRGB);
    if (!jpegImage) return @"无法转换视频帧。";
    if (!same_dimensions(capture, (CMVideoDimensions){(int)CGImageGetWidth(jpegImage),
                                                      (int)CGImageGetHeight(jpegImage)})) {
        CGImageRelease(jpegImage);
        return @"转换后的照片尺寸与采集分辨率不一致。";
    }

    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, NULL);
    if (destination) {
        NSDictionary *settings = @{
            (__bridge NSString *)kCGImageDestinationLossyCompressionQuality : @0.93
        };
        CGImageDestinationAddImage(destination, jpegImage, (__bridge CFDictionaryRef)settings);
    }
    CGImageRelease(jpegImage);
    BOOL encoded = destination && CGImageDestinationFinalize(destination);
    if (destination) CFRelease(destination);
    if (!encoded) return @"无法编码 JPEG。";

    NSError *error = nil;
    if (![data writeToURL:file options:NSDataWritingAtomic error:&error]) {
        return error.localizedDescription;
    }
    return nil;
}

// The capture queue owns the batch state. The writer only encodes and commits one photo at a time.
@interface PhotoBatch : NSObject
@property CMVideoDimensions captureSize;
@property NSUInteger total, saved;
@property NSTimeInterval interval, nextShot;
@property BOOL writing, cancelling, finished;
@property NSURL *directory;
@property NSURL *singleFile;
@property dispatch_queue_t frames, writer;
@property CIContext *context;
@property(copy) void (^progress)(NSUInteger saved, BOOL done, NSString *message);
- (void)processFrame:(CMSampleBufferRef)sample now:(NSTimeInterval)now;
- (void)cancel;
@end

@implementation PhotoBatch
- (void)finish:(NSString *)message {
    if (self.finished) return;
    self.finished = YES;
    if (self.progress) self.progress(self.saved, YES, message);
}

- (void)cancel {
    if (self.finished) return;
    self.cancelling = YES;
    if (!self.writing) [self finish:@"已停止"];
}

- (void)processFrame:(CMSampleBufferRef)sample now:(NSTimeInterval)now {
    if (self.finished || self.writing || self.cancelling || now < self.nextShot) return;
    CVImageBufferRef pixels = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (!pixels || !same_dimensions(self.captureSize,
                                    (CMVideoDimensions){(int)CVPixelBufferGetWidth(pixels),
                                                        (int)CVPixelBufferGetHeight(pixels)})) {
        if (now - self.nextShot >= 8) [self finish:@"等待同尺寸画面超时"];
        return;
    }
    self.writing = YES;
    self.nextShot = now + self.interval;
    NSString *name = [NSString stringWithFormat:@"photo_%04lu.jpg", (unsigned long)(self.saved + 1)];
    NSURL *file = self.singleFile ?: [self.directory URLByAppendingPathComponent:name isDirectory:NO];
    CFRetain(sample);
    dispatch_async(self.writer, ^{
        @autoreleasepool {
            NSString *error = save_photo(sample, self.context, self.captureSize, file);
            CFRelease(sample);
            dispatch_async(self.frames, ^{
                self.writing = NO;
                if (error) {
                    [self finish:[@"保存失败：" stringByAppendingString:error]];
                    return;
                }
                self.saved++;
                if (self.saved == self.total) {
                    [self finish:@"拍摄完成"];
                } else if (self.cancelling) {
                    [self finish:@"已停止"];
                } else if (self.progress) {
                    self.progress(self.saved, NO, @"正在拍摄");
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

static NSURL *make_photo_directory(NSURL *parent, NSError **error) {
    NSString *name = [@"Photos-" stringByAppendingString:photo_stamp()];
    NSURL *directory = [parent URLByAppendingPathComponent:name isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory
                                withIntermediateDirectories:NO
                                                 attributes:nil
                                                      error:error]) {
        return nil;
    }
    return directory;
}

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

// Event-driven wakeup from CoreMediaIO when a new frame enters the buffer queue.
static void buffer_queued(CMIOStreamID stream, void *token, void *context) {
    if (context) {
        dispatch_source_merge_data((__bridge dispatch_source_t)context, 1);
    }
}

static CameraStream *start_camera(AVCaptureDevice *device, NSString *size, double fps,
                                  FrameMonitor *monitor, AVSampleBufferDisplayLayer *preview,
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

    __weak CameraStream *weakStream = stream;
    dispatch_source_set_event_handler(frameSignal, ^{
        CMSampleBufferRef latest = NULL, sample;
        while ((sample = (CMSampleBufferRef)CMSimpleQueueDequeue(buffers))) {
            [monitor receive:sample];
            if (latest) CFRelease(latest);
            latest = sample;
        }
        PhotoBatch *batch = weakStream.batch;
        if (batch && !batch.finished) {
            [batch processFrame:latest now:NSProcessInfo.processInfo.systemUptime];
        }
        if (latest) {
            display_sample(preview, latest);
            CFRelease(latest);
        }
    });
    dispatch_resume(frameSignal);

    // Low-frequency watchdog (2 Hz) to enforce batch capture timeout even if frames stall.
    stream.batchWatchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, framesQueue);
    dispatch_source_set_timer(stream.batchWatchdog, DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC,
                              50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(stream.batchWatchdog, ^{
        PhotoBatch *batch = weakStream.batch;
        if (batch && !batch.finished) {
            [batch processFrame:NULL now:NSProcessInfo.processInfo.systemUptime];
        }
    });
    dispatch_resume(stream.batchWatchdog);
    return stream;
}

static NSButton *button(NSString *title, id target, SEL action) {
    return [NSButton buttonWithTitle:title target:target action:action];
}

static void setup_main_menu(void) {
    NSMenu *mainMenu = [NSMenu new];

    // Application menu
    NSMenuItem *appItem = [NSMenuItem new];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"CamDeck"];
    [appMenu addItemWithTitle:@"关于 CamDeck"
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"隐藏 CamDeck" action:@selector(hide:) keyEquivalent:@"h"];
    [appMenu addItemWithTitle:@"退出 CamDeck" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [mainMenu addItem:appItem];

    // Edit menu (enables Cmd+C/V/X/A/Z in text fields)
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

    // Window menu
    NSMenuItem *windowItem = [NSMenuItem new];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    [windowMenu addItemWithTitle:@"关闭窗口" action:@selector(performClose:) keyEquivalent:@"w"];
    [windowMenu addItemWithTitle:@"最小化" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    windowItem.submenu = windowMenu;
    [mainMenu addItem:windowItem];

    NSApp.mainMenu = mainMenu;
}

typedef enum { PhotoIdle, PhotoSingle, PhotoMultiple, PhotoStopping } PhotoOperation;

@interface CameraWindow : NSObject <NSApplicationDelegate>
@property NSWindow *window;
@property NSView *preview;
@property NSTextField *status, *parameterStatus, *value;
@property NSPopUpButton *cameraMenu, *sizeMenu, *fpsMenu, *parameterMenu, *choiceMenu;
@property NSSlider *slider;
@property NSButton *applyButton, *refreshButton, *reloadButton;
@property NSButton *photoButton, *singlePhotoButton, *singleFolderButton, *openPhotosButton;
@property NSTextField *photoCount, *photoInterval, *photoStatus;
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
@end

@implementation CameraWindow
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    setup_main_menu();
    self.cameraQueue = dispatch_queue_create("camdeck.configuration", DISPATCH_QUEUE_SERIAL);
    self.photoContext = [CIContext contextWithOptions:nil];
    self.window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 1000, 655)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    self.window.title = @"CamDeck";
    self.window.minSize = NSMakeSize(810, 540);
    [self.window center];

    self.cameraMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.sizeMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.fpsMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.parameterMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.choiceMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    NSArray *menus = @[ self.cameraMenu, self.sizeMenu, self.fpsMenu, self.parameterMenu ];
    SEL actions[] = {@selector(cameraChanged:), @selector(sizeChanged:), @selector(start:),
                     @selector(showControl:)};
    for (NSUInteger i = 0; i < menus.count; i++) {
        [menus[i] setTarget:self];
        [menus[i] setAction:actions[i]];
    }
    self.refreshButton = button(@"读取参数", self, @selector(refreshControls:));
    self.applyButton = button(@"应用参数", self, @selector(applyControl:));
    self.reloadButton = button(@"刷新设备", self, @selector(reloadCameras:));
    self.photoButton = button(@"批量拍照…", self, @selector(takePhotos:));
    self.singlePhotoButton = button(@"拍一张", self, @selector(takeSinglePhoto:));
    self.singleFolderButton = button(@"设置单张保存位置…", self, @selector(chooseSinglePhotoDirectory:));
    self.openPhotosButton = button(@"打开照片文件夹", self, @selector(openPhotos:));
    self.photoCount = [NSTextField textFieldWithString:@"10"];
    self.photoInterval = [NSTextField textFieldWithString:@"1"];
    self.photoStatus = [NSTextField labelWithString:@""];
    self.photoStatus.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.photoCount.widthAnchor constraintEqualToConstant:56].active = YES;
    [self.photoInterval.widthAnchor constraintEqualToConstant:56].active = YES;
    [self updatePhotoActions];
    self.status = [NSTextField labelWithString:@"正在查找摄像头…"];
    self.parameterStatus = [NSTextField labelWithString:@""];
    self.parameterStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    self.value = [NSTextField textFieldWithString:@""];
    self.value.target = self;
    self.value.action = @selector(applyControl:);
    [self.value.widthAnchor constraintEqualToConstant:85].active = YES;
    self.slider = [NSSlider sliderWithValue:0
                                   minValue:0
                                   maxValue:1
                                     target:self
                                     action:@selector(sliderChanged:)];
    [self.slider.widthAnchor constraintEqualToConstant:155].active = YES;

    NSStackView *top = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"摄像头"], self.cameraMenu,
        [NSTextField labelWithString:@"采集分辨率"], self.sizeMenu,
        [NSTextField labelWithString:@"帧率"], self.fpsMenu, self.reloadButton
    ]];
    top.spacing = 8;
    NSStackView *settings = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"硬件参数"], self.parameterMenu, self.choiceMenu, self.slider,
        self.value, self.applyButton, self.refreshButton
    ]];
    settings.spacing = 8;
    NSStackView *single =
        [NSStackView stackViewWithViews:@[ self.singlePhotoButton, self.singleFolderButton ]];
    single.spacing = 8;
    NSStackView *photos = [NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"张数"], self.photoCount,
        [NSTextField labelWithString:@"间隔（秒）"], self.photoInterval, self.photoButton,
        self.openPhotosButton
    ]];
    photos.spacing = 8;
    self.preview = [NSView new];
    self.preview.wantsLayer = YES;
    self.preview.layer = [CALayer layer];
    self.preview.layer.backgroundColor = NSColor.blackColor.CGColor;
    self.preview.layer.masksToBounds = YES;
    [self.preview setContentHuggingPriority:NSLayoutPriorityDefaultLow
                             forOrientation:NSLayoutConstraintOrientationVertical];

    NSStackView *layout = [NSStackView stackViewWithViews:@[
        top, self.preview, self.status, settings, self.parameterStatus, single, photos,
        self.photoStatus
    ]];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 10;
    layout.edgeInsets = NSEdgeInsetsMake(12, 14, 12, 14);
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *content = self.window.contentView;
    [content addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:content.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [self.preview.widthAnchor constraintEqualToAnchor:layout.widthAnchor constant:-28],
        [self.parameterStatus.widthAnchor constraintLessThanOrEqualToAnchor:self.preview.widthAnchor],
        [self.photoStatus.widthAnchor constraintLessThanOrEqualToAnchor:self.preview.widthAnchor],
    ]];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self reloadCameras:nil];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    dispatch_sync(self.cameraQueue, ^{
        [self.session stop];
        self.session = nil;
    });
}

- (BOOL)canTakePhoto {
    return self.photoOperation == PhotoIdle && self.photoReady;
}

- (void)updatePhotoActions {
    BOOL editable = self.photoOperation == PhotoIdle;
    self.cameraMenu.enabled = self.sizeMenu.enabled = self.fpsMenu.enabled =
        self.reloadButton.enabled = editable;
    self.photoCount.enabled = self.photoInterval.enabled = editable;
    self.singleFolderButton.enabled = editable;
    self.singlePhotoButton.enabled = [self canTakePhoto];
    self.photoButton.enabled =
        self.singlePhotoButton.enabled || self.photoOperation == PhotoMultiple;
    self.photoButton.title =
        (self.photoOperation == PhotoMultiple || self.photoOperation == PhotoStopping)
            ? @"停止拍摄"
            : @"批量拍照…";
    self.openPhotosButton.enabled = self.lastPhotoDirectory != nil;
}

- (void)openPhotos:(id)sender {
    if (self.lastPhotoDirectory) [NSWorkspace.sharedWorkspace openURL:self.lastPhotoDirectory];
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
    self.photoStatus.stringValue = [@"单张保存位置：" stringByAppendingString:directory.path];
    [self updatePhotoActions];
}

- (void)chooseSinglePhotoDirectory:(id)sender {
    [self choosePhotoDirectory:@"选择单张照片的保存位置"
                    completion:^(NSURL *directory) {
                        [self setSinglePhotoFolder:directory];
                    }];
}

- (void)takeSinglePhoto:(id)sender {
    if (![self canTakePhoto]) return;
    if (self.singlePhotoDirectory) {
        [self capturePhotosIn:self.singlePhotoDirectory count:1 interval:0 single:YES];
        return;
    }
    [self choosePhotoDirectory:@"选择单张照片的保存位置"
                    completion:^(NSURL *directory) {
                        [self setSinglePhotoFolder:directory];
                        [self capturePhotosIn:directory count:1 interval:0 single:YES];
                    }];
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
    [self choosePhotoDirectory:@"选择这批照片的保存位置"
                    completion:^(NSURL *parent) {
                        [self capturePhotosIn:parent
                                        count:(NSUInteger)count
                                     interval:interval
                                       single:NO];
                    }];
}

- (void)capturePhotosIn:(NSURL *)parent
                  count:(NSUInteger)count
               interval:(NSTimeInterval)interval
                 single:(BOOL)single {
    if (![self canTakePhoto]) return;
    CMVideoDimensions capture = photo_dimensions(self.sizeMenu.titleOfSelectedItem);
    self.photoOperation = single ? PhotoSingle : PhotoMultiple;
    self.photoStatus.stringValue = @"正在准备保存位置…";
    [self updatePhotoActions];
    CIContext *sharedContext = self.photoContext;
    dispatch_async(self.cameraQueue, ^{
        CameraStream *session = self.session;
        NSError *error = nil;
        NSURL *directory =
            session ? (single ? parent : make_photo_directory(parent, &error)) : nil;
        if (!directory) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.photoOperation = PhotoIdle;
                self.photoStatus.stringValue = error.localizedDescription ?: @"请先启动摄像头预览。";
                [self updatePhotoActions];
            });
            return;
        }

        PhotoBatch *batch = [PhotoBatch new];
        batch.directory = directory;
        if (single) {
            NSString *name = [NSString stringWithFormat:@"photo_%@.jpg", photo_stamp()];
            batch.singleFile = [directory URLByAppendingPathComponent:name isDirectory:NO];
        }
        batch.captureSize = capture;
        batch.total = count;
        batch.interval = interval;
        batch.frames = session.frames;
        batch.writer = dispatch_queue_create("camdeck.photos", DISPATCH_QUEUE_SERIAL);
        batch.context = sharedContext;
        __weak CameraWindow *weakSelf = self;
        NSString *filename = batch.singleFile.lastPathComponent;
        batch.progress = ^(NSUInteger saved, BOOL done, NSString *message) {
            dispatch_async(dispatch_get_main_queue(), ^{
                CameraWindow *window = weakSelf;
                if (!window || (!done && window.photoOperation == PhotoStopping)) return;
                if (single && saved == 1) {
                    window.photoStatus.stringValue =
                        [NSString stringWithFormat:@"已保存 %@ · %d × %d", filename, capture.width,
                                                   capture.height];
                } else {
                    window.photoStatus.stringValue =
                        [NSString stringWithFormat:@"%@ · %lu / %lu 张 · %d × %d", message,
                                                   (unsigned long)saved, (unsigned long)count,
                                                   capture.width, capture.height];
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
            if (self.photoOperation != PhotoStopping) {
                self.photoStatus.stringValue = @"正在等待画面…";
            }
        });
        dispatch_async(session.frames, ^{
            batch.nextShot = NSProcessInfo.processInfo.systemUptime;
            session.batch = batch;
        });
    });
}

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
    const UVCSpec *previous = NULL;
    NSInteger index = self.parameterMenu.indexOfSelectedItem;
    if (index >= 0 && index < (NSInteger)self.controls.count) {
        previous = self.controls[index].address.spec;
    }
    [self.parameterMenu removeAllItems];
    self.controls = controls;
    for (CameraControl *control in controls) {
        [self.parameterMenu addItemWithTitle:@(control.address.spec->label)];
        if (control.address.spec == previous) {
            [self.parameterMenu selectItem:self.parameterMenu.lastItem];
        }
    }
    if (!controls.count) [self.parameterMenu addItemWithTitle:@"无可调参数"];
    self.parameterMenu.enabled = controls.count > 0;
    [self showControl:nil];
}

- (CameraControl *)selectedControl {
    NSInteger index = self.parameterMenu.indexOfSelectedItem;
    return index >= 0 && index < (NSInteger)self.controls.count ? self.controls[index] : nil;
}

- (void)showControl:(id)sender {
    CameraControl *control = [self selectedControl];
    self.choiceMenu.hidden = !control.choices.count;
    self.slider.hidden = self.value.hidden = !control || control.choices.count;
    self.applyButton.enabled = control.writable;
    self.choiceMenu.enabled = self.slider.enabled = self.value.enabled = control.writable;
    [self.choiceMenu removeAllItems];
    for (NSNumber *key in [[control.choices allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [self.choiceMenu addItemWithTitle:control.choices[key]];
        self.choiceMenu.lastItem.representedObject = key;
        if (key.longLongValue == control.current) {
            [self.choiceMenu selectItem:self.choiceMenu.lastItem];
        }
    }
    self.parameterStatus.stringValue = control ? @"" : @"此设备未提供可读取的 USB 硬件参数。";
    if (control && !control.choices) {
        self.slider.minValue = control.minimum;
        self.slider.maxValue = MAX(control.minimum + 1, control.maximum);
        self.slider.doubleValue = control.current;
        self.value.stringValue = control_value(control, control.current);
        self.parameterStatus.stringValue =
            [NSString stringWithFormat:@"当前 %@   范围 %@–%@   步进 %@%@",
                                       control_value(control, control.current),
                                       control_value(control, control.minimum),
                                       control_value(control, control.maximum),
                                       control_value(control, control.step),
                                       control.writable ? @"" : @"   当前只读"];
    }
}

- (void)sliderChanged:(id)sender {
    CameraControl *control = [self selectedControl];
    if (!control) return;
    int64_t value =
        control.minimum +
        llround((self.slider.doubleValue - control.minimum) / control.step) * control.step;
    value = MIN(value, control.minimum + (control.maximum - control.minimum) / control.step *
                                             control.step);
    self.value.stringValue = control_value(control, value);
}

- (void)performHardwareUpdate:(CameraControl *)control value:(int64_t)value {
    AVCaptureDevice *device = self.cameraMenu.selectedItem.representedObject;
    if (!device) return;
    NSInteger generation = self.generation;
    self.refreshButton.enabled = self.applyButton.enabled = self.parameterMenu.enabled = NO;
    self.parameterStatus.stringValue = control ? @"正在应用并读回参数…" : @"正在读取设备参数…";
    dispatch_async(self.cameraQueue, ^{
        NSString *error = control ? write_control(device, control, value) : nil;
        NSArray *controls = read_controls(device);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            [self setHardwareControls:controls];
            if (control) {
                self.parameterStatus.stringValue =
                    error ?: [NSString stringWithFormat:@"已读回 %@：%@",
                                                        @(control.address.spec->label),
                                                        control_value(control, value)];
            }
            self.refreshButton.enabled = YES;
        });
    });
}

- (void)refreshControls:(id)sender {
    [self performHardwareUpdate:nil value:0];
}

- (void)applyControl:(id)sender {
    CameraControl *control = [self selectedControl];
    if (!control.writable) return;
    int64_t value = 0;
    if (control.choices.count) {
        value = [self.choiceMenu.selectedItem.representedObject longLongValue];
    } else {
        NSScanner *scanner = [NSScanner scannerWithString:self.value.stringValue];
        double number = 0;
        if (![scanner scanDouble:&number] || !scanner.isAtEnd || !isfinite(number)) {
            self.parameterStatus.stringValue = @"请输入范围内的数字。";
            return;
        }
        double raw = number / control.address.spec->scale;
        if (raw < control.minimum - 0.00001 || raw > control.maximum + 0.00001 ||
            fabs(raw - round(raw)) > 0.00001) {
            self.parameterStatus.stringValue = @"请输入范围内且符合步进的数字。";
            return;
        }
        value = llround(raw);
    }
    [self performHardwareUpdate:control value:value];
}

- (void)attachPreview:(AVSampleBufferDisplayLayer *)layer {
    [self.previewLayer removeFromSuperlayer];
    self.previewLayer = layer;
    if (!layer) return;
    self.previewLayer.frame = self.preview.bounds;
    self.previewLayer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    self.previewLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    [self.preview.layer addSublayer:self.previewLayer];
}

- (void)start:(id)sender {
    self.photoReady = NO;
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
            self.session = start_camera(device, size, fps, monitor, previewLayer, &error);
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
@end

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
        // Skip the first observation window while the camera starts streaming.
        if (++measurementWindows >= 2 && !width) {
            width = w;
            height = h;
            measured = rate;
            dispatch_semaphore_signal(ready);
        }
    };
    NSError *error = nil;
    CameraStream *session = start_camera(device, size, fps, monitor, nil, &error);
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
