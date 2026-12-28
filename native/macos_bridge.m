// Native macOS bridge & adaptive popover UI for Telemetry 1.1.
// Reads raw Mach/IOKit/BSD counters and renders a lightweight accessory-only
// black-and-white ECG menu bar icon (left-click: popover, right-click: Quit).
// All metric math, pressure classification, and text formatting live in Blood.

#import <Cocoa/Cocoa.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <QuartzCore/QuartzCore.h>

#include <ifaddrs.h>
#include <mach/mach.h>
#include <net/if.h>
#include <stdint.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define TELEMETRY_LAUNCH_AGENT_LABEL @"local.telemetry.app"
#define TELEMETRY_DEFAULTS_INTERVAL_KEY @"TelemetryRefreshInterval"

// Must match @repr(C) RawSample in metrics.blood.
typedef struct {
    uint64_t timestamp_ms;
    uint64_t cpu_user;
    uint64_t cpu_system;
    uint64_t cpu_nice;
    uint64_t cpu_idle;
    int32_t  gpu_percent;
    uint64_t mem_used_bytes;
    uint64_t mem_total_bytes;
    uint64_t mem_compressed_bytes;
    uint64_t mem_cached_bytes;
    uint64_t mem_swap_used_bytes;
    uint64_t net_rx_bytes;
    uint64_t net_tx_bytes;
    uint64_t uptime_secs;
    uint32_t has_battery;
    int32_t  battery_percent;
    uint32_t battery_charging;
    uint32_t battery_plugged;
    int64_t  battery_power_mw;
    int32_t  battery_time_mins;
} TelemetryRawSample;

// Must match @repr(C) Sampler in metrics.blood.
typedef struct {
    uint32_t initialized;
    uint64_t prev_timestamp_ms;
    uint64_t prev_cpu_active;
    uint64_t prev_cpu_total;
    uint64_t prev_net_rx;
    uint64_t prev_net_tx;
    uint64_t last_cpu_percent;
    uint64_t last_net_down_bps;
    uint64_t last_net_up_bps;
} TelemetrySampler;

// Must match @repr(C) UiMetrics in metrics.blood.
typedef struct {
    uint32_t cpu_percent;
    int32_t  gpu_percent;
    uint32_t mem_percent;
    uint32_t mem_pressure;
    uint32_t has_battery;
    int32_t  battery_percent;
    uint32_t battery_charging;
    uint32_t battery_plugged;
    int64_t  battery_power_mw;
} TelemetryUiMetrics;

// Exported from Blood (@export("telemetry_tick") in main.blood).
extern int32_t telemetry_tick(
    TelemetrySampler *sampler,
    const TelemetryRawSample *raw,
    TelemetryUiMetrics *out_metrics,
    uint8_t *labels_ptr,
    size_t labels_len,
    uint64_t *out_labels_len
);

// ---------------------------------------------------------------------------
// Kernel / IOKit Raw Counter Readers & Mac Specs
// ---------------------------------------------------------------------------

static uint64_t monotonic_ms(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL;
}

static NSString *read_mac_chip_name(void) {
    char buf[256];
    size_t sz = sizeof(buf);
    if (sysctlbyname("machdep.cpu.brand_string", buf, &sz, NULL, 0) == 0 && buf[0] != '\0') {
        NSString *raw = [[NSString stringWithUTF8String:buf]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (raw.length > 0) return raw;
    }
    return @"Apple Silicon";
}

static NSString *read_mac_ram_label(void) {
    uint64_t total_bytes = 0;
    size_t sz = sizeof(total_bytes);
    if (sysctlbyname("hw.memsize", &total_bytes, &sz, NULL, 0) == 0 && total_bytes > 0) {
        uint64_t gb = (total_bytes + (512ULL * 1024ULL * 1024ULL)) / (1024ULL * 1024ULL * 1024ULL);
        return [NSString stringWithFormat:@"%llu GB", (unsigned long long)gb];
    }
    return @"--";
}

static NSString *format_decimal_storage(uint64_t bytes) {
    double tb = (double)bytes / 1e12;
    if (tb >= 0.95) {
        double rounded = round(tb * 10.0) / 10.0;
        if (fabs(rounded - round(rounded)) < 0.05) {
            return [NSString stringWithFormat:@"%.0f TB", round(rounded)];
        }
        return [NSString stringWithFormat:@"%.1f TB", rounded];
    }
    uint64_t gb = (uint64_t)llround((double)bytes / 1e9);
    return [NSString stringWithFormat:@"%llu GB", (unsigned long long)gb];
}

static NSString *read_mac_storage_label(void) {
    NSURL *rootURL = [NSURL fileURLWithPath:@"/"];
    NSNumber *totalNum = nil;
    NSNumber *availNum = nil;
    [rootURL getResourceValue:&totalNum forKey:NSURLVolumeTotalCapacityKey error:nil];
    [rootURL getResourceValue:&availNum forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (!availNum) {
        [rootURL getResourceValue:&availNum forKey:NSURLVolumeAvailableCapacityKey error:nil];
    }
    if (!totalNum || !availNum) {
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/" error:nil];
        if (!totalNum) totalNum = attrs[NSFileSystemSize];
        if (!availNum) availNum = attrs[NSFileSystemFreeSize];
    }
    if (totalNum) {
        uint64_t total = [totalNum unsignedLongLongValue];
        if (availNum) {
            uint64_t avail = [availNum unsignedLongLongValue];
            uint64_t used = total > avail ? (total - avail) : 0;
            return [NSString stringWithFormat:@"%@ / %@",
                format_decimal_storage(used),
                format_decimal_storage(total)];
        }
        return format_decimal_storage(total);
    }
    return @"--";
}

static void read_cpu(TelemetryRawSample *out) {
    natural_t num_cpus = 0;
    processor_info_array_t cpu_info = NULL;
    mach_msg_type_number_t num_cpu_info = 0;
    kern_return_t kr = host_processor_info(
        mach_host_self(),
        PROCESSOR_CPU_LOAD_INFO,
        &num_cpus,
        &cpu_info,
        &num_cpu_info
    );
    if (kr != KERN_SUCCESS || cpu_info == NULL) return;

    uint64_t user = 0, sys = 0, nice = 0, idle = 0;
    for (natural_t i = 0; i < num_cpus; i++) {
        size_t base = (size_t)i * CPU_STATE_MAX;
        user += (uint64_t)(uint32_t)cpu_info[base + CPU_STATE_USER];
        sys  += (uint64_t)(uint32_t)cpu_info[base + CPU_STATE_SYSTEM];
        nice += (uint64_t)(uint32_t)cpu_info[base + CPU_STATE_NICE];
        idle += (uint64_t)(uint32_t)cpu_info[base + CPU_STATE_IDLE];
    }

    vm_deallocate(
        mach_task_self(),
        (vm_address_t)cpu_info,
        sizeof(integer_t) * (vm_size_t)num_cpu_info
    );

    out->cpu_user = user;
    out->cpu_system = sys;
    out->cpu_nice = nice;
    out->cpu_idle = idle;
}

static int32_t read_gpu_percent(void) {
    int32_t result = -1;
    io_iterator_t iter = IO_OBJECT_NULL;
    CFMutableDictionaryRef matching = IOServiceMatching("IOAccelerator");
    if (!matching) return -1;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return -1;
    }

    io_registry_entry_t entry;
    while ((entry = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            CFDictionaryRef stats = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR("PerformanceStatistics"));
            if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
                CFTypeRef val = CFDictionaryGetValue(stats, CFSTR("Device Utilization %"));
                if (!val) val = CFDictionaryGetValue(stats, CFSTR("Renderer Utilization %"));
                if (!val) val = CFDictionaryGetValue(stats, CFSTR("Tiler Utilization %"));
                if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
                    int64_t num = 0;
                    if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &num)) {
                        if (num < 0) num = 0;
                        if (num > 100) num = 100;
                        result = (int32_t)num;
                    }
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(entry);
        if (result >= 0) break;
    }
    IOObjectRelease(iter);
    return result;
}

static void read_memory(TelemetryRawSample *out) {
    uint64_t total_bytes = 0;
    size_t sz = sizeof(total_bytes);
    if (sysctlbyname("hw.memsize", &total_bytes, &sz, NULL, 0) == 0) {
        out->mem_total_bytes = total_bytes;
    }

    vm_size_t page_size = 0;
    host_page_size(mach_host_self(), &page_size);
    if (page_size == 0) page_size = 16384;

    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
        uint64_t app_pages = vm.internal_page_count > vm.purgeable_count
            ? (uint64_t)(vm.internal_page_count - vm.purgeable_count)
            : (uint64_t)vm.active_count;
        uint64_t used_pages = app_pages + (uint64_t)vm.wire_count + (uint64_t)vm.compressor_page_count;
        out->mem_used_bytes = used_pages * (uint64_t)page_size;
        out->mem_compressed_bytes = (uint64_t)vm.compressor_page_count * (uint64_t)page_size;
        out->mem_cached_bytes = ((uint64_t)vm.external_page_count + (uint64_t)vm.purgeable_count) * (uint64_t)page_size;
    }

    struct xsw_usage swap_info;
    size_t swap_sz = sizeof(swap_info);
    if (sysctlbyname("vm.swapusage", &swap_info, &swap_sz, NULL, 0) == 0) {
        out->mem_swap_used_bytes = (uint64_t)swap_info.xsu_used;
    }
}

static void read_network(TelemetryRawSample *out) {
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return;

    uint64_t rx = 0, tx = 0;
    for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || !ifa->ifa_data || !ifa->ifa_name) continue;
        if (ifa->ifa_addr->sa_family != AF_LINK) continue;
        unsigned int flags = ifa->ifa_flags;
        if ((flags & IFF_LOOPBACK) || !(flags & IFF_UP)) continue;
        if (strncmp(ifa->ifa_name, "en", 2) != 0 && strncmp(ifa->ifa_name, "pdp_ip", 6) != 0) continue;
        const struct if_data *data = (const struct if_data *)ifa->ifa_data;
        rx += (uint64_t)data->ifi_ibytes;
        tx += (uint64_t)data->ifi_obytes;
    }
    freeifaddrs(ifap);
    out->net_rx_bytes = rx;
    out->net_tx_bytes = tx;
}

static void read_uptime(TelemetryRawSample *out) {
    int mib[2] = { CTL_KERN, KERN_BOOTTIME };
    struct timeval boottime;
    size_t sz = sizeof(boottime);
    if (sysctl(mib, 2, &boottime, &sz, NULL, 0) == 0) {
        time_t now = time(NULL);
        if (now > boottime.tv_sec) {
            out->uptime_secs = (uint64_t)(now - boottime.tv_sec);
        }
    }
}

static BOOL cf_dict_get_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val || CFGetTypeID(val) != CFNumberGetTypeID()) return NO;
    return CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, out);
}

static BOOL cf_dict_get_bool(CFDictionaryRef dict, CFStringRef key, BOOL *out) {
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val || CFGetTypeID(val) != CFBooleanGetTypeID()) return NO;
    *out = CFBooleanGetValue((CFBooleanRef)val);
    return YES;
}

static void read_battery(TelemetryRawSample *out) {
    out->has_battery = 0;
    out->battery_percent = -1;
    out->battery_charging = 0;
    out->battery_plugged = 0;
    out->battery_power_mw = 0;
    out->battery_time_mins = -1;

    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (service != IO_OBJECT_NULL) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            out->has_battery = 1;

            int64_t cur_cap = 0, max_cap = 0;
            if (cf_dict_get_i64(props, CFSTR("CurrentCapacity"), &cur_cap) &&
                cf_dict_get_i64(props, CFSTR("MaxCapacity"), &max_cap) &&
                max_cap > 0) {
                int64_t pct = (cur_cap * 100 + max_cap / 2) / max_cap;
                if (pct < 0) pct = 0;
                if (pct > 100) pct = 100;
                out->battery_percent = (int32_t)pct;
            }

            BOOL is_charging = NO;
            if (cf_dict_get_bool(props, CFSTR("IsCharging"), &is_charging)) {
                out->battery_charging = is_charging ? 1u : 0u;
            }
            BOOL ext_connected = NO;
            if (cf_dict_get_bool(props, CFSTR("ExternalConnected"), &ext_connected)) {
                out->battery_plugged = ext_connected ? 1u : 0u;
            }

            int64_t voltage_mv = 0, amperage_ma = 0;
            BOOL has_v = cf_dict_get_i64(props, CFSTR("Voltage"), &voltage_mv);
            BOOL has_a = cf_dict_get_i64(props, CFSTR("InstantAmperage"), &amperage_ma);
            if (!has_a) has_a = cf_dict_get_i64(props, CFSTR("Amperage"), &amperage_ma);
            if (has_v && has_a) {
                out->battery_power_mw = (voltage_mv * amperage_ma) / 1000;
            }

            int64_t time_rem = -1;
            if (out->battery_charging) {
                if (cf_dict_get_i64(props, CFSTR("AvgTimeToFull"), &time_rem) && time_rem > 0 && time_rem < 65535) {
                    out->battery_time_mins = (int32_t)time_rem;
                }
            } else {
                if (cf_dict_get_i64(props, CFSTR("TimeRemaining"), &time_rem) && time_rem > 0 && time_rem < 65535) {
                    out->battery_time_mins = (int32_t)time_rem;
                } else if (cf_dict_get_i64(props, CFSTR("AvgTimeToEmpty"), &time_rem) && time_rem > 0 && time_rem < 65535) {
                    out->battery_time_mins = (int32_t)time_rem;
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(service);
    }

    CFTypeRef ps_info = IOPSCopyPowerSourcesInfo();
    if (ps_info) {
        CFArrayRef list = IOPSCopyPowerSourcesList(ps_info);
        if (list) {
            CFIndex count = CFArrayGetCount(list);
            for (CFIndex i = 0; i < count; i++) {
                CFDictionaryRef desc = IOPSGetPowerSourceDescription(ps_info, CFArrayGetValueAtIndex(list, i));
                if (!desc) continue;
                CFStringRef type = (CFStringRef)CFDictionaryGetValue(desc, CFSTR(kIOPSTypeKey));
                if (type && CFEqual(type, CFSTR(kIOPSInternalBatteryType))) {
                    out->has_battery = 1;
                    if (out->battery_percent < 0) {
                        int64_t cur = 0, max = 0;
                        if (cf_dict_get_i64(desc, CFSTR(kIOPSCurrentCapacityKey), &cur) &&
                            cf_dict_get_i64(desc, CFSTR(kIOPSMaxCapacityKey), &max) &&
                            max > 0) {
                            out->battery_percent = (int32_t)((cur * 100 + max / 2) / max);
                        }
                    }
                    if (out->battery_time_mins < 0) {
                        int64_t mins = -1;
                        CFStringRef key = out->battery_charging ? CFSTR(kIOPSTimeToFullChargeKey) : CFSTR(kIOPSTimeToEmptyKey);
                        if (cf_dict_get_i64(desc, key, &mins) && mins > 0) {
                            out->battery_time_mins = (int32_t)mins;
                        }
                    }
                    break;
                }
            }
            CFRelease(list);
        }
        CFRelease(ps_info);
    }
}

int32_t telemetry_read_sample(TelemetryRawSample *out) {
    if (!out) return -1;
    memset(out, 0, sizeof(*out));
    out->timestamp_ms = monotonic_ms();
    out->gpu_percent = read_gpu_percent();
    read_cpu(out);
    read_memory(out);
    read_network(out);
    read_uptime(out);
    read_battery(out);
    return 0;
}

void telemetry_sleep_ms(uint32_t ms) {
    usleep((useconds_t)ms * 1000u);
}

// ---------------------------------------------------------------------------
// Launch at Login (User LaunchAgent plist)
// ---------------------------------------------------------------------------

static NSString *launch_agent_path(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", TELEMETRY_LAUNCH_AGENT_LABEL]];
}

static BOOL is_launch_at_login_enabled(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:launch_agent_path()];
}

static BOOL set_launch_at_login_enabled(BOOL enabled) {
    NSString *path = launch_agent_path();
    NSFileManager *fm = [NSFileManager defaultManager];

    if (!enabled) {
        if ([fm fileExistsAtPath:path]) {
            return [fm removeItemAtPath:path error:nil];
        }
        return YES;
    }

    NSString *dir = [path stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *execPath = [[NSBundle mainBundle] executablePath];
    if (!execPath || execPath.length == 0) {
        NSString *appsExec = @"/Applications/Telemetry.app/Contents/MacOS/Telemetry";
        if ([fm isExecutableFileAtPath:appsExec]) execPath = appsExec;
    }
    if (!execPath || execPath.length == 0) return NO;

    NSDictionary *plist = @{
        @"Label": TELEMETRY_LAUNCH_AGENT_LABEL,
        @"ProgramArguments": @[ execPath ],
        @"RunAtLoad": @YES,
        @"KeepAlive": @NO,
        @"ProcessType": @"Interactive"
    };
    return [plist writeToFile:path atomically:YES];
}

// ---------------------------------------------------------------------------
// Adaptive Light/Dark Color Helpers & Monochrome ECG Vector Icon
// ---------------------------------------------------------------------------

static BOOL is_dark_appearance(NSAppearance *appearance) {
    NSAppearanceName best = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua,
        NSAppearanceNameDarkAqua
    ]];
    return [best isEqualToString:NSAppearanceNameDarkAqua];
}

static NSColor *adaptive_color(NSColor *lightColor, NSColor *darkColor) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        return is_dark_appearance(appearance) ? darkColor : lightColor;
    }];
}

static NSBezierPath *ecg_wave_path(NSRect rect) {
    CGFloat x = rect.origin.x;
    CGFloat y = rect.origin.y;
    CGFloat w = rect.size.width;
    CGFloat h = rect.size.height;
    CGFloat mid = y + h * 0.48;

    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(x + w * 0.04, mid)];
    [p lineToPoint:NSMakePoint(x + w * 0.24, mid)];
    [p lineToPoint:NSMakePoint(x + w * 0.30, y + h * 0.62)];
    [p lineToPoint:NSMakePoint(x + w * 0.36, mid)];
    [p lineToPoint:NSMakePoint(x + w * 0.42, y + h * 0.34)];
    [p lineToPoint:NSMakePoint(x + w * 0.51, y + h * 0.92)];
    [p lineToPoint:NSMakePoint(x + w * 0.60, y + h * 0.12)];
    [p lineToPoint:NSMakePoint(x + w * 0.67, mid)];
    [p lineToPoint:NSMakePoint(x + w * 0.76, y + h * 0.66)];
    [p lineToPoint:NSMakePoint(x + w * 0.83, mid)];
    [p lineToPoint:NSMakePoint(x + w * 0.96, mid)];
    return p;
}

static NSImage *make_monochrome_ecg_icon(NSSize size, CGFloat lineWidth) {
    NSImage *img = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        NSBezierPath *p = ecg_wave_path(NSInsetRect(dstRect, 1.5, 1.5));
        p.lineWidth = lineWidth;
        p.lineCapStyle = NSLineCapStyleRound;
        p.lineJoinStyle = NSLineJoinStyleRound;
        [[NSColor blackColor] setStroke];
        [p stroke];
        return YES;
    }];
    img.template = YES;
    return img;
}

// ---------------------------------------------------------------------------
// Adaptive Progress Bar & Pressure Pill
// ---------------------------------------------------------------------------

@interface TelemetryMeterView : NSView
@property (assign, nonatomic) CGFloat fraction;
@property (strong, nonatomic) NSColor *barColor;
@end

@implementation TelemetryMeterView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _fraction = 0.0;
        _barColor = [NSColor systemBlueColor];
    }
    return self;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat radius = bounds.size.height * 0.5;

    NSColor *trackColor = adaptive_color(
        [NSColor colorWithWhite:0.0 alpha:0.12],
        [NSColor colorWithWhite:1.0 alpha:0.15]
    );
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:radius yRadius:radius];
    [trackColor setFill];
    [track fill];

    CGFloat clamped = fmax(0.0, fmin(1.0, self.fraction));
    if (clamped > 0.005) {
        CGFloat fillW = fmax(bounds.size.height, bounds.size.width * clamped);
        if (fillW > bounds.size.width) fillW = bounds.size.width;
        NSRect fillRect = NSMakeRect(0, 0, fillW, bounds.size.height);
        NSBezierPath *fill = [NSBezierPath bezierPathWithRoundedRect:fillRect xRadius:radius yRadius:radius];
        [self.barColor setFill];
        [fill fill];
    }
}

@end

@interface TelemetryPillView : NSView
@property (strong, nonatomic) NSColor *pillColor;
@property (strong, nonatomic) NSColor *dotColor;
@end

@implementation TelemetryPillView

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:b.size.height * 0.5 yRadius:b.size.height * 0.5];
    [self.pillColor setFill];
    [bg fill];

    NSRect dotRect = NSMakeRect(7.0, (b.size.height - 6.5) * 0.5, 6.5, 6.5);
    NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:dotRect];
    [self.dotColor setFill];
    [dot fill];
}

@end

static NSTextField *make_label(NSRect frame, NSString *text, NSFont *font, NSColor *color, NSTextAlignment align) {
    NSTextField *tf = [[NSTextField alloc] initWithFrame:frame];
    tf.stringValue = text ?: @"";
    tf.font = font;
    tf.textColor = color;
    tf.alignment = align;
    tf.bezeled = NO;
    tf.drawsBackground = NO;
    tf.editable = NO;
    tf.selectable = NO;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    return tf;
}

// ---------------------------------------------------------------------------
// Adaptive Popover View Controller (Dashboard + Minimal Settings)
// ---------------------------------------------------------------------------

@interface TelemetryPopoverVC : NSViewController
@property (strong, nonatomic) NSView *dashboardView;
@property (strong, nonatomic) NSView *settingsView;
@property (strong, nonatomic) NSButton *gearBtn;

// Hardware
@property (strong, nonatomic) TelemetryMeterView *cpuBar;
@property (strong, nonatomic) NSTextField *cpuValueLabel;
@property (strong, nonatomic) TelemetryMeterView *gpuBar;
@property (strong, nonatomic) NSTextField *gpuValueLabel;

// Memory
@property (strong, nonatomic) TelemetryPillView *pressurePill;
@property (strong, nonatomic) NSTextField *pressureLabel;
@property (strong, nonatomic) NSTextField *memRatioLabel;
@property (strong, nonatomic) NSTextField *memCompressedLabel;
@property (strong, nonatomic) NSTextField *memCachedLabel;
@property (strong, nonatomic) NSTextField *memSwapLabel;

// Internet & Battery
@property (strong, nonatomic) NSTextField *netDownLabel;
@property (strong, nonatomic) NSTextField *netUpLabel;
@property (strong, nonatomic) NSTextField *batPctLabel;
@property (strong, nonatomic) NSTextField *batStateLabel;
@property (strong, nonatomic) TelemetryMeterView *batBar;
@property (strong, nonatomic) NSTextField *batPowerLabel;
@property (strong, nonatomic) NSTextField *batEtaLabel;

// Uptime
@property (strong, nonatomic) NSTextField *uptimeLabel;

// Settings
@property (strong, nonatomic) NSTextField *storageValueLabel;
@property (strong, nonatomic) NSSwitch *loginSwitch;
@property (strong, nonatomic) NSTextField *loginStatusLabel;
@property (strong, nonatomic) NSSegmentedControl *intervalControl;
@property (strong, nonatomic) NSTextField *versionValueLabel;

@property (assign, nonatomic) BOOL showingSettings;
@property (copy, nonatomic) void (^onIntervalChanged)(NSTimeInterval newInterval);
@end

@implementation TelemetryPopoverVC

- (void)loadView {
    const CGFloat W = 296.0;
    const CGFloat H = 336.0;

    // Follow macOS Light / Dark Mode automatically with native frosted popover material.
    NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    root.material = NSVisualEffectMaterialPopover;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;
    self.view = root;

    NSColor *textPrimary = [NSColor labelColor];
    NSColor *textSecondary = [NSColor secondaryLabelColor];
    NSColor *textMuted = [NSColor tertiaryLabelColor];
    NSFont *fontSection = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    NSFont *fontRow = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    NSFont *fontMonoBold = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightSemibold];
    NSFont *fontMono = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];

    // ---- Top Bar: Centered monochrome ECG icon + compact gear icon ----
    NSImageView *logoView = [[NSImageView alloc] initWithFrame:NSMakeRect((W - 34.0) * 0.5, H - 32.0, 34.0, 20.0)];
    logoView.image = make_monochrome_ecg_icon(NSMakeSize(34.0, 20.0), 2.0);
    logoView.contentTintColor = textPrimary;
    [root addSubview:logoView];

    self.gearBtn = [[NSButton alloc] initWithFrame:NSMakeRect(W - 38.0, H - 34.0, 24.0, 24.0)];
    self.gearBtn.bordered = NO;
    self.gearBtn.bezelStyle = NSBezelStyleInline;
    self.gearBtn.target = self;
    self.gearBtn.action = @selector(toggleSettings:);
    self.gearBtn.toolTip = @"Settings";
    [self setGearButtonSymbol:@"gearshape"];
    [root addSubview:self.gearBtn];

    // ---- Swappable Open Content Area ----
    NSRect contentFrame = NSMakeRect(0, 0, W, H - 42.0);
    self.dashboardView = [[NSView alloc] initWithFrame:contentFrame];
    self.settingsView = [[NSView alloc] initWithFrame:contentFrame];
    self.settingsView.hidden = YES;
    [root addSubview:self.dashboardView];
    [root addSubview:self.settingsView];

    CGFloat pad = 18.0;
    CGFloat innerW = W - pad * 2.0;

    // ==================== DASHBOARD VIEW ====================
    // CPU & GPU
    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 266, 36, 16), @"CPU", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.cpuBar = [[TelemetryMeterView alloc] initWithFrame:NSMakeRect(pad + 40, 271, innerW - 86, 6)];
    self.cpuBar.barColor = [NSColor systemBlueColor];
    [self.dashboardView addSubview:self.cpuBar];
    self.cpuValueLabel = make_label(NSMakeRect(W - pad - 42, 266, 42, 16), @"--%", fontMonoBold, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.cpuValueLabel];

    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 242, 36, 16), @"GPU", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.gpuBar = [[TelemetryMeterView alloc] initWithFrame:NSMakeRect(pad + 40, 247, innerW - 86, 6)];
    self.gpuBar.barColor = [NSColor systemTealColor];
    [self.dashboardView addSubview:self.gpuBar];
    self.gpuValueLabel = make_label(NSMakeRect(W - pad - 42, 242, 42, 16), @"--%", fontMonoBold, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.gpuValueLabel];

    // Memory
    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 206, 54, 16), @"Memory", fontSection, textPrimary, NSTextAlignmentLeft)];

    self.pressurePill = [[TelemetryPillView alloc] initWithFrame:NSMakeRect(pad + 58, 205, 72, 18)];
    [self.dashboardView addSubview:self.pressurePill];

    self.pressureLabel = make_label(NSMakeRect(17, 1.5, 50, 15), @"Normal", [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold], [NSColor systemGreenColor], NSTextAlignmentLeft);
    [self.pressurePill addSubview:self.pressureLabel];

    self.memRatioLabel = make_label(NSMakeRect(pad + 132, 206, innerW - 132, 16), @"-- / --", fontMonoBold, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.memRatioLabel];

    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 184, 100, 15), @"Compressed", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.memCompressedLabel = make_label(NSMakeRect(pad + 110, 184, innerW - 110, 15), @"--", fontMono, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.memCompressedLabel];

    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 166, 100, 15), @"Cached files", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.memCachedLabel = make_label(NSMakeRect(pad + 110, 166, innerW - 110, 15), @"--", fontMono, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.memCachedLabel];

    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 148, 100, 15), @"Swap used", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.memSwapLabel = make_label(NSMakeRect(pad + 110, 148, innerW - 110, 15), @"--", fontMono, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.memSwapLabel];

    // Internet (high-contrast adaptive systemBlue & systemIndigo)
    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 114, 56, 16), @"Internet", fontSection, textPrimary, NSTextAlignmentLeft)];
    self.netDownLabel = make_label(NSMakeRect(pad + 60, 114, 98, 16), @"↓ --", fontMono, [NSColor systemBlueColor], NSTextAlignmentRight);
    [self.dashboardView addSubview:self.netDownLabel];
    self.netUpLabel = make_label(NSMakeRect(pad + 162, 114, innerW - 162, 16), @"↑ --", fontMono, [NSColor systemIndigoColor], NSTextAlignmentRight);
    [self.dashboardView addSubview:self.netUpLabel];

    // Battery
    [self.dashboardView addSubview:make_label(NSMakeRect(pad, 80, 52, 16), @"Battery", fontSection, textPrimary, NSTextAlignmentLeft)];
    self.batStateLabel = make_label(NSMakeRect(pad + 56, 80, 120, 15), @"--", [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium], textSecondary, NSTextAlignmentLeft);
    [self.dashboardView addSubview:self.batStateLabel];
    self.batPctLabel = make_label(NSMakeRect(W - pad - 44, 80, 44, 16), @"--%", fontMonoBold, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.batPctLabel];

    self.batBar = [[TelemetryMeterView alloc] initWithFrame:NSMakeRect(pad, 69, innerW, 5)];
    self.batBar.barColor = [NSColor systemGreenColor];
    [self.dashboardView addSubview:self.batBar];

    self.batPowerLabel = make_label(NSMakeRect(pad, 48, 126, 15), @"Power --", fontMono, textSecondary, NSTextAlignmentLeft);
    [self.dashboardView addSubview:self.batPowerLabel];
    self.batEtaLabel = make_label(NSMakeRect(pad + 130, 48, innerW - 130, 15), @"--", fontMono, textPrimary, NSTextAlignmentRight);
    [self.dashboardView addSubview:self.batEtaLabel];

    // Uptime
    if (@available(macOS 11.0, *)) {
        NSImageView *clockIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(pad, 17, 13, 13)];
        clockIcon.image = [NSImage imageWithSystemSymbolName:@"clock" accessibilityDescription:@"Uptime"];
        clockIcon.contentTintColor = textSecondary;
        [self.dashboardView addSubview:clockIcon];
    }
    self.uptimeLabel = make_label(NSMakeRect(pad + 18, 16, innerW - 18, 15), @"Up for --", fontRow, textSecondary, NSTextAlignmentLeft);
    [self.dashboardView addSubview:self.uptimeLabel];

    // ==================== SETTINGS VIEW ====================
    [self.settingsView addSubview:make_label(
        NSMakeRect(pad, 266, innerW, 14),
        @"THIS MAC",
        [NSFont systemFontOfSize:10.0 weight:NSFontWeightSemibold],
        textMuted,
        NSTextAlignmentLeft
    )];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 242, 66, 16), @"Chip", fontRow, textSecondary, NSTextAlignmentLeft)];
    [self.settingsView addSubview:make_label(NSMakeRect(pad + 68, 242, innerW - 68, 16), read_mac_chip_name(), fontMonoBold, textPrimary, NSTextAlignmentRight)];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 220, 66, 16), @"Memory", fontRow, textSecondary, NSTextAlignmentLeft)];
    [self.settingsView addSubview:make_label(NSMakeRect(pad + 68, 220, innerW - 68, 16), read_mac_ram_label(), fontMono, textPrimary, NSTextAlignmentRight)];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 198, 66, 16), @"Storage", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.storageValueLabel = make_label(NSMakeRect(pad + 68, 198, innerW - 68, 16), read_mac_storage_label(), fontMono, textPrimary, NSTextAlignmentRight);
    [self.settingsView addSubview:self.storageValueLabel];

    [self.settingsView addSubview:make_label(
        NSMakeRect(pad, 158, innerW, 14),
        @"PREFERENCES",
        [NSFont systemFontOfSize:10.0 weight:NSFontWeightSemibold],
        textMuted,
        NSTextAlignmentLeft
    )];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 130, 140, 17), @"Launch at Login", fontRow, textPrimary, NSTextAlignmentLeft)];
    self.loginSwitch = [[NSSwitch alloc] initWithFrame:NSMakeRect(W - pad - 42, 126, 42, 24)];
    self.loginSwitch.state = is_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    self.loginSwitch.target = self;
    self.loginSwitch.action = @selector(toggleLaunchAtLogin:);
    [self.settingsView addSubview:self.loginSwitch];

    self.loginStatusLabel = make_label(
        NSMakeRect(pad, 111, innerW, 14),
        self.loginSwitch.state == NSControlStateValueOn ? @"Starts automatically on login" : @"Off — launch from Applications",
        [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular],
        textSecondary,
        NSTextAlignmentLeft
    );
    [self.settingsView addSubview:self.loginStatusLabel];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 74, 110, 16), @"Refresh Rate", fontRow, textPrimary, NSTextAlignmentLeft)];
    self.intervalControl = [NSSegmentedControl segmentedControlWithLabels:@[@"1s", @"2s", @"5s"]
                                                             trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                   target:self
                                                                   action:@selector(intervalSegmentChanged:)];
    self.intervalControl.frame = NSMakeRect(W - pad - 118, 70, 118, 24);
    double savedInterval = [[NSUserDefaults standardUserDefaults] doubleForKey:TELEMETRY_DEFAULTS_INTERVAL_KEY];
    if (savedInterval > 0.5 && savedInterval <= 1.2) {
        self.intervalControl.selectedSegment = 0;
    } else if (savedInterval >= 4.0) {
        self.intervalControl.selectedSegment = 2;
    } else {
        self.intervalControl.selectedSegment = 1;
    }
    [self.settingsView addSubview:self.intervalControl];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 34, 120, 15), @"Version", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.versionValueLabel = make_label(NSMakeRect(pad + 120, 34, innerW - 120, 15), @"1.1", fontMono, textPrimary, NSTextAlignmentRight);
    [self.settingsView addSubview:self.versionValueLabel];

    [self.settingsView addSubview:make_label(
        NSMakeRect(pad, 13, innerW, 14),
        @"Right-click the menu bar icon to quit",
        [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular],
        textSecondary,
        NSTextAlignmentLeft
    )];
}

- (void)setGearButtonSymbol:(NSString *)symbolName {
    if (@available(macOS 11.0, *)) {
        NSImage *sym = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:@"Settings"];
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:13.0 weight:NSFontWeightMedium];
        self.gearBtn.image = [sym imageWithSymbolConfiguration:cfg];
        self.gearBtn.contentTintColor = [NSColor secondaryLabelColor];
    }
}

- (void)showDashboard {
    self.showingSettings = NO;
    self.dashboardView.hidden = NO;
    self.settingsView.hidden = YES;
    self.gearBtn.toolTip = @"Settings";
    [self setGearButtonSymbol:@"gearshape"];
}

- (void)showSettings {
    self.showingSettings = YES;
    self.dashboardView.hidden = YES;
    self.settingsView.hidden = NO;
    self.storageValueLabel.stringValue = read_mac_storage_label();
    self.loginSwitch.state = is_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    self.gearBtn.toolTip = @"Back";
    [self setGearButtonSymbol:@"chevron.left"];
}

- (void)toggleSettings:(id)sender {
    (void)sender;
    if (self.showingSettings) {
        [self showDashboard];
    } else {
        [self showSettings];
    }
}

- (void)toggleLaunchAtLogin:(id)sender {
    (void)sender;
    BOOL want = (self.loginSwitch.state == NSControlStateValueOn);
    BOOL ok = set_launch_at_login_enabled(want);
    if (!ok) {
        self.loginSwitch.state = is_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
        self.loginStatusLabel.stringValue = @"Could not update LaunchAgents";
    } else {
        self.loginStatusLabel.stringValue = want
            ? @"Starts automatically on login"
            : @"Off — launch from Applications";
    }
}

- (void)intervalSegmentChanged:(id)sender {
    (void)sender;
    NSTimeInterval iv = 2.0;
    if (self.intervalControl.selectedSegment == 0) iv = 1.0;
    else if (self.intervalControl.selectedSegment == 2) iv = 5.0;
    [[NSUserDefaults standardUserDefaults] setDouble:iv forKey:TELEMETRY_DEFAULTS_INTERVAL_KEY];
    if (self.onIntervalChanged) self.onIntervalChanged(iv);
}

- (void)applyMetrics:(const TelemetryUiMetrics *)m labels:(NSDictionary<NSString *, NSString *> *)kv {
    self.cpuValueLabel.stringValue = kv[@"cpu"] ?: @"--%";
    self.cpuBar.fraction = (CGFloat)m->cpu_percent / 100.0;
    if (m->cpu_percent >= 80) {
        self.cpuBar.barColor = [NSColor systemRedColor];
    } else if (m->cpu_percent >= 55) {
        self.cpuBar.barColor = [NSColor systemOrangeColor];
    } else {
        self.cpuBar.barColor = [NSColor systemBlueColor];
    }
    [self.cpuBar setNeedsDisplay:YES];

    self.gpuValueLabel.stringValue = kv[@"gpu"] ?: @"--";
    self.gpuBar.fraction = m->gpu_percent >= 0 ? ((CGFloat)m->gpu_percent / 100.0) : 0.0;
    if (m->gpu_percent >= 75) {
        self.gpuBar.barColor = [NSColor systemOrangeColor];
    } else {
        self.gpuBar.barColor = [NSColor systemTealColor];
    }
    [self.gpuBar setNeedsDisplay:YES];

    self.pressureLabel.stringValue = kv[@"mem_pressure"] ?: @"Normal";
    if (m->mem_pressure == 2) {
        self.pressurePill.pillColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.86 green:0.15 blue:0.15 alpha:0.16],
            [NSColor colorWithSRGBRed:0.95 green:0.25 blue:0.25 alpha:0.26]
        );
        self.pressurePill.dotColor = [NSColor systemRedColor];
        self.pressureLabel.textColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.72 green:0.11 blue:0.11 alpha:1.0],
            [NSColor colorWithSRGBRed:1.0 green:0.46 blue:0.46 alpha:1.0]
        );
    } else if (m->mem_pressure == 1) {
        self.pressurePill.pillColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.85 green:0.47 blue:0.02 alpha:0.16],
            [NSColor colorWithSRGBRed:0.96 green:0.68 blue:0.12 alpha:0.26]
        );
        self.pressurePill.dotColor = [NSColor systemOrangeColor];
        self.pressureLabel.textColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.68 green:0.35 blue:0.02 alpha:1.0],
            [NSColor colorWithSRGBRed:1.0 green:0.82 blue:0.32 alpha:1.0]
        );
    } else {
        self.pressurePill.pillColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.09 green:0.64 blue:0.29 alpha:0.15],
            [NSColor colorWithSRGBRed:0.16 green:0.76 blue:0.38 alpha:0.24]
        );
        self.pressurePill.dotColor = [NSColor systemGreenColor];
        self.pressureLabel.textColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.08 green:0.50 blue:0.24 alpha:1.0],
            [NSColor colorWithSRGBRed:0.35 green:0.92 blue:0.53 alpha:1.0]
        );
    }
    [self.pressurePill setNeedsDisplay:YES];

    self.memRatioLabel.stringValue = kv[@"mem_ratio"] ?: @"--";
    self.memCompressedLabel.stringValue = kv[@"mem_compressed"] ?: @"--";
    self.memCachedLabel.stringValue = kv[@"mem_cached"] ?: @"--";
    self.memSwapLabel.stringValue = kv[@"mem_swap"] ?: @"--";

    self.netDownLabel.stringValue = [NSString stringWithFormat:@"↓ %@", kv[@"net_down"] ?: @"0 B/s"];
    self.netUpLabel.stringValue = [NSString stringWithFormat:@"↑ %@", kv[@"net_up"] ?: @"0 B/s"];

    self.batPctLabel.stringValue = kv[@"bat_pct"] ?: @"--";
    self.batStateLabel.stringValue = kv[@"bat_state"] ?: @"";
    if (m->has_battery && m->battery_percent >= 0) {
        self.batBar.fraction = (CGFloat)m->battery_percent / 100.0;
        if (m->battery_percent <= 20 && !m->battery_charging) {
            self.batBar.barColor = [NSColor systemRedColor];
        } else {
            self.batBar.barColor = [NSColor systemGreenColor];
        }
    } else {
        self.batBar.fraction = 1.0;
        self.batBar.barColor = [NSColor systemTealColor];
    }
    [self.batBar setNeedsDisplay:YES];

    NSString *powerVal = kv[@"bat_power"] ?: @"0.0 W";
    NSString *powerPrefix = (m->battery_power_mw < 0) ? @"Drain " : (m->battery_power_mw > 0 ? @"Charge " : @"Power ");
    self.batPowerLabel.stringValue = [powerPrefix stringByAppendingString:powerVal];
    self.batEtaLabel.stringValue = kv[@"bat_eta"] ?: @"--";

    self.uptimeLabel.stringValue = kv[@"uptime"] ?: @"Up for --";
    if (kv[@"version"]) {
        self.versionValueLabel.stringValue = kv[@"version"];
    }
}

@end

// ---------------------------------------------------------------------------
// Main Status Item & Popover Controller (Left-Click Popover, Right-Click Quit)
// ---------------------------------------------------------------------------

@interface TelemetryController : NSObject <NSPopoverDelegate>
@property (strong, nonatomic) NSStatusItem *statusItem;
@property (strong, nonatomic) NSPopover *popover;
@property (strong, nonatomic) TelemetryPopoverVC *popoverVC;
@property (strong, nonatomic) NSTimer *timer;
@property (strong, nonatomic) id globalEventMonitor;
@property (assign, nonatomic) TelemetrySampler sampler;
@property (assign, nonatomic) NSTimeInterval interval;
@end

@implementation TelemetryController

- (instancetype)initWithInterval:(NSTimeInterval)interval {
    self = [super init];
    if (self) {
        memset(&_sampler, 0, sizeof(_sampler));
        double saved = [[NSUserDefaults standardUserDefaults] doubleForKey:TELEMETRY_DEFAULTS_INTERVAL_KEY];
        _interval = (saved >= 0.9 && saved <= 10.0) ? saved : (interval > 0.5 ? interval : 2.0);
    }
    return self;
}

- (void)start {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    if (self.statusItem.button) {
        self.statusItem.button.image = make_monochrome_ecg_icon(NSMakeSize(22.0, 18.0), 1.75);
        self.statusItem.button.imagePosition = NSImageOnly;
        self.statusItem.button.toolTip = @"Telemetry";
        self.statusItem.button.target = self;
        self.statusItem.button.action = @selector(statusItemClicked:);
        [self.statusItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }

    self.popoverVC = [[TelemetryPopoverVC alloc] init];
    __weak TelemetryController *weakSelf = self;
    self.popoverVC.onIntervalChanged = ^(NSTimeInterval newInterval) {
        weakSelf.interval = newInterval;
        [weakSelf rescheduleTimer];
    };

    self.popover = [[NSPopover alloc] init];
    self.popover.contentViewController = self.popoverVC;
    self.popover.delegate = self;
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.animates = YES;

    (void)self.popoverVC.view;

    [self refreshTick];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshTick];
    });
    [self rescheduleTimer];
}

- (void)statusItemClicked:(id)sender {
    (void)sender;
    NSEvent *event = [NSApp currentEvent];
    BOOL isRightClick = (event.type == NSEventTypeRightMouseUp) ||
                        ((event.modifierFlags & NSEventModifierFlagControl) != 0);

    if (isRightClick) {
        [self closePopover];
        NSMenu *ctxMenu = [[NSMenu alloc] initWithTitle:@"Telemetry"];
        NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings…"
                                                              action:@selector(openSettingsFromMenu:)
                                                       keyEquivalent:@""];
        settingsItem.target = self;
        [ctxMenu addItem:settingsItem];

        NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Telemetry"
                                                          action:@selector(quitFromMenu:)
                                                   keyEquivalent:@"q"];
        quitItem.target = self;
        [ctxMenu addItem:quitItem];

        [ctxMenu popUpMenuPositioningItem:nil
                               atLocation:NSMakePoint(0, self.statusItem.button.bounds.size.height + 4.0)
                                   inView:self.statusItem.button];
        return;
    }

    if (self.popover.isShown) {
        [self closePopover];
    } else if (self.statusItem.button) {
        [self.popoverVC showDashboard];
        [self openPopover];
    }
}

- (void)openPopover {
    if (!self.statusItem.button) return;
    [self refreshTick];
    [NSApp activateIgnoringOtherApps:YES];
    [self.popover showRelativeToRect:self.statusItem.button.bounds
                              ofView:self.statusItem.button
                       preferredEdge:NSRectEdgeMinY];
    [self startOutsideClickMonitor];
}

- (void)openSettingsFromMenu:(id)sender {
    (void)sender;
    [self.popoverVC showSettings];
    [self openPopover];
}

- (void)quitFromMenu:(id)sender {
    (void)sender;
    [self.timer invalidate];
    [NSApp terminate:nil];
}

- (void)popoverDidClose:(NSNotification *)notification {
    (void)notification;
    if (self.globalEventMonitor) {
        [NSEvent removeMonitor:self.globalEventMonitor];
        self.globalEventMonitor = nil;
    }
}

- (void)closePopover {
    [self.popover performClose:nil];
    if (self.globalEventMonitor) {
        [NSEvent removeMonitor:self.globalEventMonitor];
        self.globalEventMonitor = nil;
    }
}

- (void)startOutsideClickMonitor {
    if (self.globalEventMonitor) return;
    __weak TelemetryController *weakSelf = self;
    self.globalEventMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                     handler:^(NSEvent *event) {
        (void)event;
        if (weakSelf.popover.isShown) {
            [weakSelf closePopover];
        }
    }];
}

- (void)rescheduleTimer {
    [self.timer invalidate];
    self.timer = [NSTimer timerWithTimeInterval:self.interval
                                         target:self
                                       selector:@selector(refreshTick)
                                       userInfo:nil
                                        repeats:YES];
    self.timer.tolerance = self.interval * 0.25;
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)refreshTick {
    @autoreleasepool {
        TelemetryRawSample raw;
        telemetry_read_sample(&raw);

        TelemetryUiMetrics ui;
        memset(&ui, 0, sizeof(ui));
        uint8_t labels_buf[2048];
        uint64_t labels_len = 0;

        telemetry_tick(&_sampler, &raw, &ui, labels_buf, sizeof(labels_buf), &labels_len);
        if (labels_len > sizeof(labels_buf)) labels_len = sizeof(labels_buf);

        NSString *text = [[NSString alloc] initWithBytes:labels_buf
                                                  length:(NSUInteger)labels_len
                                                encoding:NSUTF8StringEncoding];
        NSMutableDictionary<NSString *, NSString *> *kv = [NSMutableDictionary dictionary];
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            NSRange eq = [line rangeOfString:@"="];
            if (eq.location != NSNotFound) {
                NSString *k = [line substringToIndex:eq.location];
                NSString *v = [line substringFromIndex:eq.location + 1];
                kv[k] = v;
            }
        }

        [self.popoverVC applyMetrics:&ui labels:kv];
    }
}

@end

int32_t telemetry_run_menubar(double interval_secs) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        TelemetryController *controller = [[TelemetryController alloc] initWithInterval:interval_secs];
        [controller start];
        [app run];
        return 0;
    }
}
