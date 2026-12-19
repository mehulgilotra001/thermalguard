// SensorBridge.c - see SensorBridge.h. Read-only: no SMC writes, no NVMe
// commands other than reading the SMART health log.
#include "SensorBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <string.h>

// MARK: - AppleSMC

typedef struct { char major, minor, build, reserved; uint16_t release; } SMCVersion;
typedef struct { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { uint32_t dataSize, dataType; uint8_t dataAttributes; } SMCKeyInfo;
typedef struct {
    uint32_t key;
    SMCVersion vers;
    SMCPLimit pLimitData;
    SMCKeyInfo keyInfo;
    uint8_t result, status, data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCParam;

enum { kSMCUserClientCall = 2, kSMCReadKey = 5, kSMCGetKeyInfo = 9 };

static int smc_call(io_connect_t conn, SMCParam *in, SMCParam *out) {
    size_t size = sizeof(*out);
    kern_return_t kr = IOConnectCallStructMethod(conn, kSMCUserClientCall,
                                                 in, sizeof(*in), out, &size);
    return (kr == KERN_SUCCESS && out->result == 0) ? 0 : 1;
}

int tg_smc_read(const char *key, TGSMCValue *out) {
    if (!key || strlen(key) != 4 || !out) return 1;
    memset(out, 0, sizeof(*out));
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                       IOServiceMatching("AppleSMC"));
    if (service == IO_OBJECT_NULL) return 2;
    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) return 3;

    SMCParam in, res;
    memset(&in, 0, sizeof(in));
    memset(&res, 0, sizeof(res));
    in.key = ((uint32_t)(uint8_t)key[0] << 24) | ((uint32_t)(uint8_t)key[1] << 16) |
             ((uint32_t)(uint8_t)key[2] << 8) | (uint32_t)(uint8_t)key[3];
    in.data8 = kSMCGetKeyInfo;
    int status = 4;
    if (smc_call(conn, &in, &res) == 0 && res.keyInfo.dataSize <= sizeof(res.bytes)) {
        out->dataType = res.keyInfo.dataType;
        out->dataSize = res.keyInfo.dataSize;
        in.keyInfo.dataSize = res.keyInfo.dataSize;
        in.data8 = kSMCReadKey;
        memset(&res, 0, sizeof(res));
        if (smc_call(conn, &in, &res) == 0) {
            memcpy(out->bytes, res.bytes, sizeof(out->bytes));
            status = 0;
        }
    }
    IOServiceClose(conn);
    return status;
}

// MARK: - NVMe SMART

// Only a service's OWN capability property qualifies (same rule as SSD Probe).
static int own_smart_capability(CFTypeRef value) {
    return value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)value);
}

static void copy_model(io_service_t service, char *dst, size_t len) {
    dst[0] = 0;
    CFTypeRef chars = IORegistryEntryCreateCFProperty(service, CFSTR("Device Characteristics"),
                                                      kCFAllocatorDefault, 0);
    if (chars && CFGetTypeID(chars) == CFDictionaryGetTypeID()) {
        CFTypeRef model = CFDictionaryGetValue((CFDictionaryRef)chars, CFSTR("Product Name"));
        if (model && CFGetTypeID(model) == CFStringGetTypeID())
            CFStringGetCString((CFStringRef)model, dst, (CFIndex)len, kCFStringEncodingUTF8);
    }
    if (chars) CFRelease(chars);
}

int tg_nvme_temperatures(TGNVMeTemp *out, int max) {
    if (!out || max <= 0) return 0;
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDevice"),
                                     &it) != KERN_SUCCESS) return -1;
    int filled = 0;
    io_service_t service;
    while ((service = IOIteratorNext(it))) {
        CFTypeRef own = IORegistryEntryCreateCFProperty(service, CFSTR("NVMe SMART Capable"),
                                                        kCFAllocatorDefault, 0);
        int eligible = own_smart_capability(own);
        if (own) CFRelease(own);
        if (!eligible || filled >= max) { IOObjectRelease(service); continue; }

        IOCFPlugInInterface **plugin = NULL;
        IONVMeSMARTInterface **smart = NULL;
        SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(service, kIONVMeSMARTUserClientTypeID,
                                              kIOCFPlugInInterfaceID, &plugin, &score) == KERN_SUCCESS && plugin) {
            HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                                                   (LPVOID *)&smart);
            if (hr == S_OK && smart && (*smart)->SMARTReadData) {
                NVMeSMARTData data;
                memset(&data, 0, sizeof(data));
                if ((*smart)->SMARTReadData(smart, &data) == KERN_SUCCESS) {
                    const uint8_t *raw = (const uint8_t *)&data;
                    out[filled].kelvin = (int)raw[1] | ((int)raw[2] << 8); // little-endian, bytes 1-2
                    copy_model(service, out[filled].model, sizeof(out[filled].model));
                    filled++;
                }
            }
        }
        if (smart) (*smart)->Release(smart);
        if (plugin) IODestroyPlugInInterface(plugin);
        IOObjectRelease(service);
    }
    IOObjectRelease(it);
    return filled;
}
