// USB SMART port of SSD Scope for Mac (MIT). See ThirdParty/SSDScope/UPSTREAM.md.
#import "USBSmartTool.h"
#import <DiskArbitration/DiskArbitration.h>
#import <IOKit/IOKitLib.h>
#import <sys/mount.h>
#import <unistd.h>

volatile sig_atomic_t DBSmartCancelled;

static void DBCancel(int signalNumber) {
    (void)signalNumber;
    DBSmartCancelled = 1;
}

static NSFileHandle *DBTemporaryFile(void) {
    char path[PATH_MAX];
    int length = snprintf(path, sizeof path, "%s/devicebridge-smart.XXXXXX", NSTemporaryDirectory().fileSystemRepresentation);
    if (length < 0 || (size_t)length >= sizeof path)
        return nil;
    int descriptor = mkstemp(path);
    if (descriptor < 0) return nil;
    if (unlink(path)) {
        close(descriptor);
        return nil;
    }
    return [[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES];
}

static NSData *DBReadBounded(NSFileHandle *file, NSUInteger limit) {
    NSMutableData *data = [NSMutableData new];
    while (data.length <= limit) {
        NSUInteger nextLength = MIN(16384, limit + 1 - data.length);
        NSData *chunk = [file readDataUpToLength:nextLength error:nil];
        if (!chunk) return nil;
        if (!chunk.length) return data;
        [data appendData:chunk];
    }
    return nil;
}

NSData *DBSmartRunCommand(NSString *path, NSArray<NSString *> *args, NSData *input,
                          NSTimeInterval timeout, int *status) {
    *status = -1;
    if (input.length > 32768) return nil;
    NSFileHandle *output = DBTemporaryFile(), *source = input ? DBTemporaryFile() : NSFileHandle.fileHandleWithNullDevice;
    if (!output || !source) return nil;
    if (input && (![source writeData:input error:nil] || ![source seekToOffset:0 error:nil])) return nil;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = args;
    task.currentDirectoryURL = [NSURL fileURLWithPath:@"/" isDirectory:YES];
    NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
    environment[@"LC_ALL"] = @"C";
    environment[@"LANG"] = @"en_US.UTF-8";
    task.environment = environment;
    task.standardInput = source;
    task.standardOutput = output;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return nil;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + timeout;
    while (task.running && !DBSmartCancelled && NSProcessInfo.processInfo.systemUptime < deadline)
        [NSThread sleepForTimeInterval:0.05];
    if (task.running) {
        kill(task.processIdentifier, SIGKILL);
        [task waitUntilExit];
        return nil;
    }
    if (task.terminationReason != NSTaskTerminationReasonExit || ![output seekToOffset:0 error:nil]) return nil;
    *status = task.terminationStatus;
    return DBReadBounded(output, 16 * 1024 * 1024);
}

static NSString *DBString(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSNumber *DBNumber(id value) {
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

static NSArray *DBArray(id value) {
    return [value isKindOfClass:NSArray.class] ? value : nil;
}

static BOOL DBDiskID(NSString *name) {
    return DBString(name) && [name rangeOfString:@"^disk[0-9]{1,8}(s[0-9]{1,8})*$" options:NSRegularExpressionSearch].location != NSNotFound &&
        [name rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound;
}

BOOL DBPhysicalDiskID(NSString *name) {
    return DBDiskID(name) && [name rangeOfString:@"s" options:0 range:NSMakeRange(4, name.length - 4)].location == NSNotFound;
}

static BOOL DBDescendant(NSString *disk, NSString *root) {
    return DBDiskID(disk) && ([disk isEqual:root] || [disk hasPrefix:[root stringByAppendingString:@"s"]]);
}

static NSDictionary *DBDiskutil(NSArray<NSString *> *args) {
    int status = -1;
    NSData *data = DBSmartRunCommand(@"/usr/sbin/diskutil", args, nil, 40, &status);
    if (!data.length || status) return nil;
    id result = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    return [result isKindOfClass:NSDictionary.class] ? result : nil;
}

static NSDictionary *DBDiskDescription(NSString *name) {
    if (!DBDiskID(name)) return nil;
    DASessionRef session = DASessionCreate(kCFAllocatorDefault);
    if (!session) return nil;
    DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, name.UTF8String);
    NSDictionary *description = disk ? CFBridgingRelease(DADiskCopyDescription(disk)) : nil;
    if (disk) CFRelease(disk);
    CFRelease(session);
    if (![description[(__bridge NSString *)kDADiskDescriptionMediaBSDNameKey] isEqual:name]) return nil;
    NSMutableDictionary *fields = [NSMutableDictionary new];
    fields[@"MediaName"] = description[(__bridge NSString *)kDADiskDescriptionMediaNameKey];
    fields[@"TotalSize"] = description[(__bridge NSString *)kDADiskDescriptionMediaSizeKey];
    fields[@"WholeDisk"] = description[(__bridge NSString *)kDADiskDescriptionMediaWholeKey];
    fields[@"Internal"] = description[(__bridge NSString *)kDADiskDescriptionDeviceInternalKey];
    fields[@"BusProtocol"] = description[(__bridge NSString *)kDADiskDescriptionDeviceProtocolKey];
    return fields;
}

static NSDictionary *DBSystemHealth(NSDictionary *details) {
    NSMutableDictionary *raw = [NSMutableDictionary new];
    id entries = details[@"SMARTDeviceSpecificKeysMayVaryNotGuaranteed"];
    if ([entries isKindOfClass:NSDictionary.class]) {
        for (NSString *key in entries) if (DBNumber(entries[key])) raw[key] = entries[key];
    }
    NSMutableDictionary *health = [@{@"status":DBString(details[@"SMARTStatus"]) ?: @"Unknown", @"raw":raw} mutableCopy];
    if ([raw[@"TEMPERATURE"] doubleValue] > 0) health[@"temperature_c"] = @([raw[@"TEMPERATURE"] doubleValue] - 273.15);
    NSNumber *used = raw[@"PERCENTAGE_USED"];
    if (used && used.doubleValue >= 0 && used.doubleValue <= 255) health[@"percentage_used"] = used;
    NSDictionary *keys = @{@"POWER_ON_HOURS":@"power_on_hours", @"POWER_CYCLES":@"power_cycles",
                           @"UNSAFE_SHUTDOWNS":@"unsafe_shutdowns", @"MEDIA_ERRORS":@"media_errors",
                           @"DATA_UNITS_READ":@"bytes_read", @"DATA_UNITS_WRITTEN":@"bytes_written"};
    for (NSString *key in keys) {
        NSNumber *count = raw[key], *low = raw[[key stringByAppendingString:@"_0"]];
        if (low) count = @(low.doubleValue + [raw[[key stringByAppendingString:@"_1"]] doubleValue] * 18446744073709551616.0);
        if (count) health[keys[key]] = [key hasPrefix:@"DATA_UNITS"] ? @(count.doubleValue * 512000) : count;
    }
    return health;
}

static NSNumber *DBPhysicalUsed(NSDictionary *disk, NSArray *containers, NSArray *volumes) {
    NSArray *partitions = DBArray(disk[@"Partitions"]);
    uint64_t used = 0;
    BOOL found = NO;
    for (NSDictionary *part in partitions.count ? partitions : @[disk]) {
        NSString *id = DBString(part[@"DeviceIdentifier"]), *content = DBString(part[@"Content"]);
        if (!id) return nil;
        if ([content isEqual:@"EFI"]) continue;
        NSNumber *capacity = nil, *free = nil;
        for (NSDictionary *container in containers) {
            NSArray *stores = DBArray(container[@"PhysicalStores"]);
            for (NSDictionary *store in stores) {
                if (![store[@"DeviceIdentifier"] isEqual:id]) continue;
                if (stores.count != 1 || capacity) return nil;
                capacity = DBNumber(container[@"CapacityCeiling"]);
                free = DBNumber(container[@"CapacityFree"]);
            }
        }
        if (!capacity) {
            if ([content hasPrefix:@"Apple_APFS"]) return nil;
            for (NSDictionary *volume in volumes) {
                if (![volume[@"id"] isEqual:id]) continue;
                capacity = volume[@"capacity"];
                free = volume[@"free"];
                break;
            }
        }
        if (!capacity || !free || free.unsignedLongLongValue > capacity.unsignedLongLongValue) return nil;
        uint64_t partUsed = capacity.unsignedLongLongValue - free.unsignedLongLongValue;
        if (__builtin_add_overflow(used, partUsed, &used)) return nil;
        found = YES;
    }
    return found ? @(used) : nil;
}

static NSDictionary *DBDrive(NSDictionary *physical, NSArray *all, NSArray *containers, NSMutableArray *warnings) {
    NSString *name = DBString(physical[@"DeviceIdentifier"]);
    NSDictionary *cached = DBDiskDescription(name);
    if (!cached) return nil;
    NSDictionary *details = [cached[@"BusProtocol"] isEqual:@"USB"] ? cached : DBDiskutil(@[@"info", @"-plist", name]);
    if (!details) return nil;
    NSMutableArray *related = [NSMutableArray arrayWithObject:physical];
    for (NSDictionary *node in all) {
        for (NSDictionary *store in DBArray(node[@"APFSPhysicalStores"])) {
            if (DBDescendant(store[@"DeviceIdentifier"], name)) {
                [related addObject:node];
                break;
            }
        }
    }
    NSMutableSet *seen = [NSMutableSet new];
    NSMutableArray *volumes = [NSMutableArray new];
    for (NSDictionary *node in related) {
        NSMutableArray *children = [NSMutableArray arrayWithObject:node];
        [children addObjectsFromArray:DBArray(node[@"Partitions"]) ?: @[]];
        [children addObjectsFromArray:DBArray(node[@"APFSVolumes"]) ?: @[]];
        for (NSDictionary *child in children) {
            NSString *volume = DBString(child[@"DeviceIdentifier"]), *mount = DBString(child[@"MountPoint"]);
            if (!DBDiskID(volume) || !mount.length || [seen containsObject:volume] ||
                ([mount hasPrefix:@"/System/"] && ![mount isEqual:@"/System/Volumes/Data"])) continue;
            [seen addObject:volume];
            NSDictionary *info = DBDiskutil(@[@"info", @"-plist", volume]);
            if (!info) {
                [warnings addObject:[NSString stringWithFormat:@"%@: volume information unavailable", volume]];
                continue;
            }
            NSMutableDictionary *row = [@{@"id":volume, @"mount":mount,
                @"name":DBString(info[@"VolumeName"]) ?: volume,
                @"filesystem":DBString(info[@"FilesystemName"]) ?: DBString(info[@"Content"]) ?: @"Unknown",
                @"capacity":DBNumber(info[@"TotalSize"]) ?: @0,
                @"writable":DBNumber(info[@"WritableVolume"]) ?: @NO} mutableCopy];
            row[@"uuid"] = DBString(info[@"VolumeUUID"]);
            row[@"free"] = DBNumber(info[@"APFSContainerFree"]) ?: DBNumber(info[@"VolumeFreeSpace"]);
            [volumes addObject:row];
        }
    }
    NSNumber *capacity = DBNumber(details[@"TotalSize"]) ?: @0;
    NSMutableDictionary *drive = [@{@"id":name, @"name":DBString(details[@"MediaName"]) ?: name,
        @"capacity":capacity, @"internal":DBNumber(details[@"Internal"]) ?: @NO,
        @"bus":DBString(details[@"BusProtocol"]) ?: @"Unknown", @"health":DBSystemHealth(details),
        @"captured_unix":@((uint64_t)NSDate.date.timeIntervalSince1970), @"volumes":volumes} mutableCopy];
    drive[@"ssd"] = DBNumber(details[@"SolidState"]);
    NSNumber *used = containers ? DBPhysicalUsed(physical, containers, volumes) : nil;
    if (used.unsignedLongLongValue <= capacity.unsignedLongLongValue) drive[@"used"] = used;
    return drive;
}

static NSDictionary *DBInventory(NSArray *physical, NSArray *containers) {
    NSArray *all = DBArray(DBDiskutil(@[@"list", @"-plist"])[@"AllDisksAndPartitions"]);
    if (!physical || !all) return nil;
    NSMutableArray *drives = [NSMutableArray new], *warnings = [NSMutableArray new];
    for (NSDictionary *node in physical) {
        NSString *name = DBString(node[@"DeviceIdentifier"]);
        if (!DBDiskID(name)) continue;
        NSDictionary *drive = DBDrive(node, all, containers, warnings);
        if (drive) [drives addObject:drive];
        else [warnings addObject:[NSString stringWithFormat:@"%@: disk information unavailable", name]];
    }
    return @{@"drives":drives, @"warnings":warnings};
}

// Independent mount check: physical partitions, APFS stores and kernel mounts.
static NSArray *DBMountedPaths(NSString *name, NSArray *physical, NSArray *containers) {
    if (!physical || !containers) return nil;
    NSDictionary *target = nil;
    for (NSDictionary *node in physical) {
        if (![node isKindOfClass:NSDictionary.class] || !DBString(node[@"DeviceIdentifier"])) return nil;
        if (![node[@"DeviceIdentifier"] isEqual:name]) continue;
        if (target) return nil;
        target = node;
    }
    if (!target) return nil;
    NSArray *partitions = DBArray(target[@"Partitions"]);
    if (target[@"Partitions"] && !partitions) return nil;
    BOOL needsAPFS = NO;
    for (NSDictionary *partition in partitions) {
        if (![partition isKindOfClass:NSDictionary.class] || !DBDescendant(partition[@"DeviceIdentifier"], name) ||
            !DBString(partition[@"Content"])) return nil;
        needsAPFS |= [partition[@"Content"] hasPrefix:@"Apple_APFS"];
    }
    NSMutableSet *roots = [NSMutableSet setWithObject:name];
    for (NSDictionary *container in containers) {
        NSArray *stores = [container isKindOfClass:NSDictionary.class] ? DBArray(container[@"PhysicalStores"]) : nil;
        if (!stores) return nil;
        for (NSDictionary *store in stores) {
            if (![store isKindOfClass:NSDictionary.class] || !DBDiskID(store[@"DeviceIdentifier"])) return nil;
            if (!DBDescendant(store[@"DeviceIdentifier"], name)) continue;
            NSString *root = container[@"ContainerReference"];
            if (!DBPhysicalDiskID(root) || [root isEqual:name]) return nil;
            [roots addObject:root];
        }
    }
    if (needsAPFS && roots.count < 2) return nil;
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count <= 0 || count >= 2048) return nil;
    size_t capacity = count + 16;
    NSMutableData *buffer = [NSMutableData dataWithLength:capacity * sizeof(struct statfs)];
    struct statfs *rows = buffer.mutableBytes;
    count = getfsstat(rows, (int)buffer.length, MNT_NOWAIT);
    if (count <= 0 || (size_t)count >= capacity) return nil;
    NSMutableSet *paths = [NSMutableSet new];
    for (int i = 0; i < count; i++) {
        struct statfs *row = &rows[i];
        if (!memchr(row->f_mntfromname, 0, sizeof row->f_mntfromname) ||
            !memchr(row->f_mntonname, 0, sizeof row->f_mntonname) ||
            !memchr(row->f_fstypename, 0, sizeof row->f_fstypename)) return nil;
        NSString *source = [NSString stringWithUTF8String:row->f_mntfromname];
        NSString *device = [source hasPrefix:@"/dev/"] ? [source substringFromIndex:5] : nil;
        if (!source || (!strcmp(row->f_fstypename, "apfs") && !DBDiskID(device))) return nil;
        for (NSString *root in roots) {
            if (!DBDescendant(device, root)) continue;
            NSString *path = [NSString stringWithUTF8String:row->f_mntonname];
            if (!path) return nil;
            [paths addObject:path];
            break;
        }
    }
    return paths.allObjects;
}

static NSDictionary *DBUSBBridge(NSString *name) {
    io_registry_entry_t node = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name.UTF8String));
    NSDictionary *bridge = nil;
    for (NSUInteger depth = 0; node && depth < 64; depth++) {
        if (IOObjectConformsTo(node, "IOUSBHostDevice")) {
            CFMutableDictionaryRef properties = NULL;
            uint64_t identity = 0;
            if (!IORegistryEntryCreateCFProperties(node, &properties, kCFAllocatorDefault, 0)) {
                NSDictionary *p = CFBridgingRelease(properties);
                NSNumber *vendor = DBNumber(p[@"idVendor"]), *product = DBNumber(p[@"idProduct"]);
                NSNumber *location = DBNumber(p[@"locationID"]), *address = DBNumber(p[@"USB Address"]);
                if (vendor.unsignedIntValue == 0x152d && product.unsignedIntValue == 0x0580 &&
                    location.unsignedIntValue && address.unsignedIntValue > 0 && address.unsignedIntValue < 256 &&
                    !IORegistryEntryGetRegistryEntryID(node, &identity) && identity) {
                    bridge = @{@"registry_id":@(identity), @"vendor_id":vendor, @"product_id":product,
                               @"location_id":location, @"device_address":address,
                               @"product":DBString(p[@"USB Product Name"]) ?: @"USB storage"};
                }
            }
            break;
        }
        io_registry_entry_t parent = IO_OBJECT_NULL;
        IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent);
        IOObjectRelease(node);
        node = parent;
    }
    if (node) IOObjectRelease(node);
    return bridge;
}

static libusb_device *DBFindUSB(libusb_context *context, NSDictionary *bridge) {
    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(context, &list);
    if (count < 0) return NULL;
    libusb_device *match = NULL;
    for (ssize_t i = 0; i < count; i++) {
        struct libusb_device_descriptor descriptor;
        if (libusb_get_device_descriptor(list[i], &descriptor)) {
            match = NULL;
            break;
        }
        if (descriptor.idVendor != 0x152d || descriptor.idProduct != 0x0580 ||
            libusb_get_bus_number(list[i]) != ([bridge[@"location_id"] unsignedIntValue] >> 24) ||
            libusb_get_device_address(list[i]) != [bridge[@"device_address"] unsignedIntValue]) continue;
        if (match) {
            match = NULL;
            break;
        }
        match = list[i];
    }
    if (match) libusb_ref_device(match);
    libusb_free_device_list(list, 1);
    return match;
}

static BOOL DBReviewedBOT(libusb_device *device) {
    struct libusb_config_descriptor *configuration = NULL;
    if (libusb_get_active_config_descriptor(device, &configuration)) return NO;
    BOOL match = NO;
    if (configuration->bConfigurationValue == 1) {
        for (int i = 0; i < configuration->bNumInterfaces; i++) {
            const struct libusb_interface *interface = &configuration->interface[i];
            for (int j = 0; j < interface->num_altsetting; j++) {
                const struct libusb_interface_descriptor *d = &interface->altsetting[j];
                if (d->bInterfaceNumber || d->bAlternateSetting || d->bInterfaceClass != 8 ||
                    d->bInterfaceSubClass != 6 || d->bInterfaceProtocol != 0x50 || d->bNumEndpoints != 2) continue;
                BOOL in = NO, out = NO;
                for (int k = 0; k < 2; k++) {
                    const struct libusb_endpoint_descriptor *ep = &d->endpoint[k];
                    if ((ep->bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) != LIBUSB_TRANSFER_TYPE_BULK) continue;
                    in |= ep->bEndpointAddress == 0x81;
                    out |= ep->bEndpointAddress == 0x02;
                }
                match |= in && out;
            }
        }
    }
    libusb_free_config_descriptor(configuration);
    return match;
}

static NSDictionary *DBPlan(NSString *name, libusb_context *context) {
    if (!DBPhysicalDiskID(name)) return nil;
    NSDictionary *cached = DBDiskDescription(name);
    if (![cached[@"WholeDisk"] isEqual:@YES] || ![cached[@"Internal"] isEqual:@NO] ||
        ![cached[@"BusProtocol"] isEqual:@"USB"]) return nil;
    NSDictionary *bridge = DBUSBBridge(name);
    if (!bridge) return nil;
    NSArray *physical = DBArray(DBDiskutil(@[@"list", @"-plist", @"physical"])[@"AllDisksAndPartitions"]);
    NSArray *containers = DBArray(DBDiskutil(@[@"apfs", @"list", @"-plist"])[@"Containers"]);
    NSArray *mounted = DBMountedPaths(name, physical, containers);
    NSDictionary *inventory = mounted ? DBInventory(physical, nil) : nil;
    NSDictionary *target = nil;
    for (NSDictionary *drive in inventory[@"drives"]) if ([drive[@"id"] isEqual:name]) target = drive;
    if (!target || [target[@"internal"] boolValue] || ![target[@"bus"] isEqual:@"USB"]) return nil;
    NSMutableSet *paths = [NSMutableSet setWithArray:mounted];
    for (NSDictionary *volume in target[@"volumes"]) [paths addObject:volume[@"mount"]];
    libusb_device *device = DBFindUSB(context, bridge);
    if (!device) return nil;
    BOOL bot = DBReviewedBOT(device);
    libusb_unref_device(device);
    const struct libusb_version *version = libusb_get_version();
    return @{@"device":name, @"model":target[@"name"], @"capacity":target[@"capacity"], @"usb":bridge,
             @"mounted_paths":[paths.allObjects sortedArrayUsingSelector:@selector(compare:)],
             @"warnings":inventory[@"warnings"], @"bot_available":@(bot),
             @"libusb_version":[NSString stringWithFormat:@"%u.%u.%u", version->major, version->minor, version->micro]};
}

static BOOL DBMayCapture(NSDictionary *plan, NSNumber *registry) {
    return plan && registry.unsignedLongLongValue && [plan[@"usb"][@"registry_id"] isEqual:registry] &&
        ![plan[@"mounted_paths"] count] && ![plan[@"warnings"] count] &&
        [plan[@"bot_available"] boolValue] && [plan[@"capacity"] unsignedLongLongValue] && !DBSmartCancelled;
}

static NSDictionary *DBCapture(NSString *name, NSNumber *registry, libusb_context *context) {
    const struct libusb_version *version = libusb_get_version();
    if (geteuid() != 0 || version->major < 1 ||
        (version->major == 1 && version->minor == 0 && version->micro < 30)) return nil;
    NSDictionary *before = DBPlan(name, context);
    if (!DBMayCapture(before, registry)) return nil;
    libusb_device *device = DBFindUSB(context, before[@"usb"]);
    if (!device) return nil;
    libusb_device_handle *handle = NULL;
    BOOL opened = DBReviewedBOT(device) && !libusb_open(device, &handle);
    libusb_unref_device(device);
    if (!opened) return nil;

    // Revalidate both mount sources and registry identity just before capture.
    NSDictionary *fresh = DBPlan(name, context);
    if (!DBMayCapture(fresh, registry) || ![fresh[@"usb"] isEqual:before[@"usb"]] ||
        ![DBUSBBridge(name) isEqual:fresh[@"usb"]] || libusb_detach_kernel_driver(handle, 0)) {
        libusb_close(handle);
        return nil;
    }

    BOOL claimed = NO;
    for (int attempt = 0; attempt <= 10 && !DBSmartCancelled; attempt++) {
        if (!libusb_claim_interface(handle, 0)) {
            claimed = YES;
            break;
        }
        if (attempt < 10) [NSThread sleepForTimeInterval:0.3];
    }
    NSDictionary *result = claimed && !DBSmartCancelled && !libusb_set_interface_alt_setting(handle, 0, 0)
        ? DBReadUSBSmart(handle, name, registry) : nil;
    int release = claimed ? libusb_release_interface(handle, 0) : 0;
    // On macOS every attach call consumes a capture count, so call it once.
    int restore = libusb_attach_kernel_driver(handle, 0);
    libusb_close(handle);
    if (release || restore) fprintf(stderr, "USB driver restoration failed (release=%d, attach=%d); reconnect the drive.\n", release, restore);
    if (!result) return nil;
    NSMutableDictionary *report = [result mutableCopy];
    report[@"driver_reattached"] = !release && !restore ? @YES : @NO;
    return report;
}

static NSNumber *DBRegistryArgument(const char *value) {
    if (!value[0] || strlen(value) > 20 || strspn(value, "0123456789") != strlen(value)) return nil;
    errno = 0;
    unsigned long long registry = strtoull(value, NULL, 10);
    return errno || !registry ? nil : @(registry);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSDictionary *result = nil;
        if (argc == 2 && !strcmp(argv[1], "inventory")) {
            NSArray *physical = DBArray(DBDiskutil(@[@"list", @"-plist", @"physical"])[@"AllDisksAndPartitions"]);
            NSArray *containers = DBArray(DBDiskutil(@[@"apfs", @"list", @"-plist"])[@"Containers"]);
            result = DBInventory(physical, containers);
        } else if (argc == 2 && !strcmp(argv[1], "decode") && geteuid() != 0) {
            NSData *data = DBReadBounded(NSFileHandle.fileHandleWithStandardInput, 65536);
            if (data.length) {
                id report = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                NSString *helper = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"smartctl"];
                result = DBDecodeUSBSmart(report, helper);
            }
        } else if ((argc == 3 && !strcmp(argv[1], "probe")) || (argc == 4 && !strcmp(argv[1], "capture"))) {
            libusb_context *context = NULL;
            if (!libusb_init(&context)) {
                NSString *disk = [NSString stringWithUTF8String:argv[2]];
                if (argc == 3) result = DBPlan(disk, context);
                else if (geteuid() == 0) {
                    BOOL loaderOverride = NO;
                    for (NSString *key in NSProcessInfo.processInfo.environment) loaderOverride |= [key hasPrefix:@"DYLD_"];
                    NSNumber *registry = DBRegistryArgument(argv[3]);
                    if (registry && !loaderOverride) {
                        signal(SIGINT, DBCancel);
                        signal(SIGTERM, DBCancel);
                        libusb_set_option(context, LIBUSB_OPTION_LOG_LEVEL, LIBUSB_LOG_LEVEL_INFO);
                        result = DBCapture(disk, registry, context);
                    }
                }
                libusb_exit(context);
            }
        }
        NSData *json = result ? [NSJSONSerialization dataWithJSONObject:result options:0 error:nil] : nil;
        if (!json) {
            fprintf(stderr, "USB SMART request failed (inventory, probe DISK, capture DISK REGISTRY, or decode).\n");
            return 1;
        }
        return fwrite(json.bytes, 1, json.length, stdout) == json.length && putchar('\n') != EOF ? 0 : 1;
    }
}
