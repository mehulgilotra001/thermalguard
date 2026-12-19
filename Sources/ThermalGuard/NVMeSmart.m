// NVMeSmart.m - read-only NVMe SMART composite temperature.
//
// The macOS thermal-status path and the xcpm index on this class of machine do
// not expose a usable temperature series, so the SSD's own NVMe SMART health
// log is the temperature source. Only the composite temperature and the
// critical-warning byte are read; serial numbers and usage history are ignored.
//
// Selection rule: a service qualifies only on its OWN "NVMe SMART Capable"
// property. The property must never be inherited from a controller or child
// and then used to open a different IOService.

#import "NVMeSmart.h"
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <string.h>

static unsigned tg_le16(const uint8_t *p) {
    return (unsigned)p[0] | ((unsigned)p[1] << 8);
}

// Kelvin range that can be a real SSD reading. 0 and 0xffff are "not reported".
static BOOL tg_validKelvin(unsigned k) {
    return k >= 200 && k <= 500;
}

static BOOL tg_ownSMARTCapability(CFTypeRef value) {
    return value && CFGetTypeID(value) == CFBooleanGetTypeID() &&
           CFBooleanGetValue((CFBooleanRef)value);
}

@implementation TGSmartReading
@end

TGSmartReading *TGReadSSDTemperature(void) {
    TGSmartReading *reading = [[TGSmartReading alloc] init];
    reading.available = NO;
    reading.celsius = 0;
    reading.rawKelvin = 0;
    reading.model = @"";
    reading.status = @"no SMART-capable storage service found";

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault,
                                                    IOServiceMatching("IOBlockStorageDevice"),
                                                    &iterator);
    if (kr != KERN_SUCCESS) {
        reading.status = [NSString stringWithFormat:@"storage enumeration failed (0x%08x)", (unsigned)kr];
        return reading;
    }

    io_service_t service;
    unsigned candidates = 0;
    NSString *lastProblem = @"no SMART-capable storage service found";

    while ((service = IOIteratorNext(iterator))) {
        CFTypeRef own = IORegistryEntryCreateCFProperty(service, CFSTR("NVMe SMART Capable"),
                                                        kCFAllocatorDefault, 0);
        BOOL eligible = tg_ownSMARTCapability(own);
        if (own) CFRelease(own);
        if (!eligible) { IOObjectRelease(service); continue; }
        candidates++;

        CFTypeRef characteristics = IORegistryEntryCreateCFProperty(service, CFSTR("Device Characteristics"),
                                                                    kCFAllocatorDefault, 0);
        if (characteristics && CFGetTypeID(characteristics) == CFDictionaryGetTypeID()) {
            CFTypeRef model = CFDictionaryGetValue((CFDictionaryRef)characteristics, CFSTR("Product Name"));
            if (model && CFGetTypeID(model) == CFStringGetTypeID()) {
                reading.model = [(__bridge NSString *)model copy];
            }
        }
        if (characteristics) CFRelease(characteristics);

        IOCFPlugInInterface **plugin = NULL;
        IONVMeSMARTInterface **smart = NULL;
        SInt32 score = 0;
        kr = IOCreatePlugInInterfaceForService(service, kIONVMeSMARTUserClientTypeID,
                                               kIOCFPlugInInterfaceID, &plugin, &score);
        if (kr != KERN_SUCCESS || plugin == NULL) {
            lastProblem = [NSString stringWithFormat:@"SMART interface create failed (0x%08x)", (unsigned)kr];
        } else {
            HRESULT hr = (*plugin)->QueryInterface(plugin,
                                                   CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                                                   (LPVOID *)&smart);
            if (hr != S_OK || smart == NULL || (*smart)->SMARTReadData == NULL) {
                lastProblem = [NSString stringWithFormat:@"SMART interface query failed (0x%08x)", (unsigned)hr];
            } else {
                NVMeSMARTData data;
                memset(&data, 0, sizeof(data));
                kern_return_t readStatus = (*smart)->SMARTReadData(smart, &data);
                if (readStatus != KERN_SUCCESS) {
                    lastProblem = [NSString stringWithFormat:@"SMARTReadData failed (0x%08x)", (unsigned)readStatus];
                } else {
                    const uint8_t *raw = (const uint8_t *)&data;
                    unsigned kelvin = tg_le16(raw + 1);
                    reading.rawKelvin = kelvin;
                    if (tg_validKelvin(kelvin)) {
                        reading.available = YES;
                        reading.celsius = (double)kelvin - 273.15;
                        reading.status = [NSString stringWithFormat:@"NVMe SMART composite %.2f C (raw %u K)", reading.celsius, kelvin];
                    } else {
                        lastProblem = [NSString stringWithFormat:@"SMART returned an unusable temperature (raw %u)", kelvin];
                    }
                }
            }
        }
        if (smart) (*smart)->Release(smart);
        if (plugin) IODestroyPlugInInterface(plugin);
        IOObjectRelease(service);
        if (reading.available) break;
    }
    IOObjectRelease(iterator);

    if (!reading.available) {
        reading.status = candidates > 0
            ? [NSString stringWithFormat:@"%@ (of %u SMART-capable service(s))", lastProblem, candidates]
            : @"no SMART-capable storage service found";
    }
    return reading;
}

BOOL TGSmartDecodeSelfTest(void) {
    // Little-endian Kelvin decode: 345 K = 71.85 C, 346 K = 72.85 C.
    uint8_t below[] = {0x59, 0x01};
    uint8_t above[] = {0x5a, 0x01};
    BOOL decode = tg_le16(below) == 345 && tg_le16(above) == 346 &&
                  tg_validKelvin(345) && tg_validKelvin(346) &&
                  !tg_validKelvin(0) && !tg_validKelvin(65535) && tg_validKelvin(300);

    // Service selection fixture: controller -> SMART child -> non-SMART driver.
    NSArray *nodes = @[
        @{@"class": @"IONVMeController"},
        @{@"class": @"IOBlockStorageDevice", @"NVMe SMART Capable": @YES},
        @{@"class": @"IOBlockStorageDriver"},
        @{@"class": @"IOBlockStorageDevice", @"NVMe SMART Capable": @NO}
    ];
    NSUInteger selected = NSNotFound;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < nodes.count; i++) {
        CFTypeRef own = (__bridge CFTypeRef)nodes[i][@"NVMe SMART Capable"];
        if (tg_ownSMARTCapability(own)) { selected = i; count++; }
    }
    BOOL selection = count == 1 && selected == 1 &&
                     !tg_ownSMARTCapability(NULL) &&
                     !tg_ownSMARTCapability(CFSTR("Yes")) &&
                     !tg_ownSMARTCapability(kCFBooleanFalse) &&
                     tg_ownSMARTCapability(kCFBooleanTrue);
    return decode && selection;
}
