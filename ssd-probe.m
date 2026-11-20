// SSD Probe 0.2: one read-only NVMe SMART snapshot. No device writes or power calls.
// Uses the macOS SDK's public NVMe SMART interface. No third-party headers.
#import <AppKit/AppKit.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <signal.h>
#include <unistd.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

static void timedOut(int sig) {
    (void)sig;
    static const char msg[] = "SSD Probe timeout after 20 seconds. No temperature verified; no settings changed.\n";
    write(STDOUT_FILENO, msg, sizeof(msg)-1);
    _exit(124);
}
static NSString *isolatedSnapshot(void) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:NSBundle.mainBundle.executablePath];
    task.arguments = @[@"--text"];
    NSPipe *pipe = [NSPipe pipe]; task.standardOutput = pipe; task.standardError = pipe;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask *t) { (void)t; dispatch_semaphore_signal(done); };
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) return [NSString stringWithFormat:@"Probe could not start: %@\nNo temperature verified; no settings changed.", error.localizedDescription];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 22*NSEC_PER_SEC)) != 0) {
        if (task.running) [task terminate];
        return @"SSD Probe timeout. No temperature verified; no settings changed. Close this window and report the timeout.";
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"Output could not be decoded.";
    return [NSString stringWithFormat:@"%@\nProbe exit status: %d (0 = usable reading; 2 = unavailable; 124 = timeout)", text, task.terminationStatus];
}

static unsigned le16(const uint8_t *p) { return (unsigned)p[0] | ((unsigned)p[1] << 8); }
static BOOL validKelvin(unsigned k) { return k >= 200 && k <= 500; }
static NSString *temperature(unsigned k) {
    if (k == 0) return @"not reported (raw 0 K)";
    if (!validKelvin(k)) return [NSString stringWithFormat:@"invalid/unexpected raw %u K; not a usable reading", k];
    return [NSString stringWithFormat:@"%.2f C (raw %u K)", (double)k - 273.15, k];
}
// Only a service's OWN capability property qualifies. Never inherit it
// from a controller/child and then open a different IOService.
static BOOL ownSMARTCapability(CFTypeRef value) {
    return value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)value);
}
static BOOL selectionSelftest(void) {
    // Regression fixture: controller -> SMART child -> non-SMART block driver.
    // Names are generic, with no actual device IDs or private registry paths.
    NSArray *nodes = @[
        @{@"class": @"IONVMeController"},
        @{@"class": @"IOBlockStorageDevice", @"NVMe SMART Capable": @YES},
        @{@"class": @"IOBlockStorageDriver"},
        @{@"class": @"IOBlockStorageDevice", @"NVMe SMART Capable": @NO}
    ];
    NSUInteger selected = NSNotFound, count = 0;
    for (NSUInteger i = 0; i < nodes.count; i++) {
        CFTypeRef own = (__bridge CFTypeRef)nodes[i][@"NVMe SMART Capable"];
        if (ownSMARTCapability(own)) { selected = i; count++; }
    }
    return count == 1 && selected == 1 &&
        !ownSMARTCapability(NULL) && !ownSMARTCapability(CFSTR("Yes")) &&
        !ownSMARTCapability((__bridge CFTypeRef)@1) &&
        !ownSMARTCapability(kCFBooleanFalse) && ownSMARTCapability(kCFBooleanTrue);
}
static BOOL selftest(void) {
    uint8_t a[] = {0x59, 0x01}; // 345 K = 71.85 C, below requested >72 C threshold.
    uint8_t b[] = {0x5a, 0x01}; // 346 K = 72.85 C, above threshold.
    return le16(a) == 345 && le16(b) == 346 &&
      ((double)le16(a) - 273.15 <= 72.0) && ((double)le16(b) - 273.15 > 72.0) &&
      !validKelvin(0) && !validKelvin(65535) && validKelvin(300) && selectionSelftest();
}
static NSString *snapshot(int *status) {
    NSMutableString *out = [NSMutableString stringWithString:@"SSD Probe 0.2\nRead-only snapshot. No sleep, heating, installation or settings changes.\n\n"];
    [out appendFormat:@"Timestamp: %@\n", [NSDate date]];
    [out appendString:@"Source: macOS NVMe SMART health data, not CPU/macOS thermal status.\nComposite temperature is the SSD's own summary, not a guaranteed physical hotspot.\n\n"];
    io_iterator_t it = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDevice"), &it);
    [out appendFormat:@"Storage-service enumeration: 0x%08x\n", (unsigned)kr];
    if (kr != KERN_SUCCESS) { *status = 2; return out; }
    unsigned found = 0, good = 0;
    io_service_t service;
    while ((service = IOIteratorNext(it))) {
        CFTypeRef own = IORegistryEntryCreateCFProperty(service, CFSTR("NVMe SMART Capable"), kCFAllocatorDefault, 0);
        BOOL eligible = ownSMARTCapability(own);
        if (own) CFRelease(own);
        if (!eligible) { IOObjectRelease(service); continue; }
        found++;
        io_name_t serviceClass = {0};
        kern_return_t classStatus = IOObjectGetClass(service, serviceClass);
        [out appendFormat:@"\nSMART-capable storage service %u\n", found];
        [out appendFormat:@"Selected service class: %s (status 0x%08x)\n", serviceClass, (unsigned)classStatus];
        [out appendString:@"Own NVMe SMART Capable property: true\n"];
        CFTypeRef characteristics = IORegistryEntryCreateCFProperty(service, CFSTR("Device Characteristics"), kCFAllocatorDefault, 0);
        if (characteristics && CFGetTypeID(characteristics) == CFDictionaryGetTypeID()) {
            CFTypeRef model = CFDictionaryGetValue((CFDictionaryRef)characteristics, CFSTR("Product Name"));
            if (model && CFGetTypeID(model) == CFStringGetTypeID()) [out appendFormat:@"Model: %@\n", (__bridge NSString *)model];
        }
        if (characteristics) CFRelease(characteristics);
        CFTypeRef pluginTypes = IORegistryEntryCreateCFProperty(service, CFSTR("IOCFPlugInTypes"), kCFAllocatorDefault, 0);
        BOOL hasPlugin = pluginTypes && CFGetTypeID(pluginTypes) == CFDictionaryGetTypeID() && CFDictionaryGetCount((CFDictionaryRef)pluginTypes) > 0;
        [out appendFormat:@"Own plug-in mapping dictionary present: %@\n", hasPlugin ? @"yes" : @"no"];
        if (pluginTypes) CFRelease(pluginTypes);
        IOCFPlugInInterface **plugin = NULL;
        IONVMeSMARTInterface **smart = NULL;
        SInt32 score = 0;
        kr = IOCreatePlugInInterfaceForService(service, kIONVMeSMARTUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
        [out appendFormat:@"Create SMART interface: 0x%08x\n", (unsigned)kr];
        if (kr == KERN_SUCCESS && plugin) {
            HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID), (LPVOID *)&smart);
            [out appendFormat:@"Query SMART interface: 0x%08x\n", (unsigned)hr];
            if (hr == S_OK && smart && (*smart)->SMARTReadData) {
                NVMeSMARTData data;
                memset(&data, 0, sizeof(data));
                _Static_assert(sizeof(NVMeSMARTData) == 512, "NVMe health buffer must be 512 bytes");
                kr = (*smart)->SMARTReadData(smart, &data);
                [out appendFormat:@"SMARTReadData: 0x%08x\n", (unsigned)kr];
                // Report only temperature fields and critical-warning byte, never serial or usage history.
                if (kr == KERN_SUCCESS) {
                    const uint8_t *raw = (const uint8_t *)&data;
                    unsigned k = le16(raw + 1);
                    [out appendFormat:@"Critical warning byte: 0x%02x\nComposite SSD temperature: %@\n", raw[0], temperature(k)];
                    [out appendFormat:@"Composite raw bytes [1,2]: %02x %02x (little-endian Kelvin)\n", raw[1], raw[2]];
                    for (unsigned i = 0; i < 8; i++) {
                        unsigned t = le16(raw + 200 + i*2);
                        [out appendFormat:@"Temperature sensor %u: %@\n", i+1, temperature(t)];
                    }
                    if (validKelvin(k)) good++;
                }
            }
        }
        if (smart) (*smart)->Release(smart);
        if (plugin) IODestroyPlugInInterface(plugin);
        IOObjectRelease(service);
    }
    IOObjectRelease(it);
    [out appendFormat:@"\nSMART-capable storage services found: %u; usable composite readings: %u\n", found, good];
    [out appendString:@"No readings are treated as zero C or as proof of cooling when unavailable.\nThis probe does not enable monitoring or a 72 C action.\n"];
    *status = good ? 0 : 2;
    return out;
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--selftest") == 0) {
            BOOL ok = selftest(); puts(ok ? "decode-and-service-selection-selftest=PASS" : "decode-and-service-selection-selftest=FAIL"); return ok ? 0 : 1;
        }
        // Native reads are isolated so a sensor stall becomes a visible error.
        BOOL textMode = argc > 1 && strcmp(argv[1], "--text") == 0;
        signal(SIGALRM, timedOut);
        if (textMode) alarm(20);
        BOOL renderTest = argc > 1 && strcmp(argv[1], "--render-test") == 0;
        int status = 2;
        NSString *report = renderTest ? @"SYNTHETIC UI TEST, not a measured temperature\n\nSMART-capable storage service 1\nSelected service class: IOBlockStorageDevice\nOwn NVMe SMART Capable property: true\nModel: Example SSD\nComposite SSD temperature: 71.85 C (raw 345 K)\nComposite raw bytes [1,2]: 59 01 (little-endian Kelvin)\nTemperature sensor 1: not reported (raw 0 K)\n\nNo monitoring or cooling action enabled." : (textMode ? snapshot(&status) : isolatedSnapshot());
        alarm(0);
        if (argc > 1 && strcmp(argv[1], "--text") == 0) { puts(report.UTF8String); return status; }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"SSD temperature check";
        alert.informativeText = @"Read-only. Copy the results and send them back. No sleep, heating or settings changes.";
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,640,380)];
        scroll.hasVerticalScroller = YES;
        NSTextView *text = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,620,800)];
        text.editable = NO; text.selectable = YES; text.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
        text.string = report; scroll.documentView = text; alert.accessoryView = scroll;
        [alert addButtonWithTitle:@"Copy Results and Close"]; [alert addButtonWithTitle:@"Close"];
        if (renderTest) {
            [alert layout];
            NSView *view = alert.window.contentView;
            NSBitmapImageRep *image = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
            [view cacheDisplayInRect:view.bounds toBitmapImageRep:image];
            NSData *png = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if (!png || ![png writeToFile:@"ssd-probe-ui.png" atomically:YES]) return 1;
            puts("native-ui-render=PASS; synthetic sample only"); return 0;
        }
        if ([alert runModal] == NSAlertFirstButtonReturn) { NSPasteboard *p = [NSPasteboard generalPasteboard]; [p clearContents]; [p setString:report forType:NSPasteboardTypeString]; }
        return status;
    }
}
