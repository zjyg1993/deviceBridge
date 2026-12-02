// USB SMART port of SSD Scope for Mac (MIT). See ThirdParty/SSDScope/UPSTREAM.md.
#import "USBSmartTool.h"
#import <libkern/OSByteOrder.h>
#import <unistd.h>

typedef NS_ENUM(uint8_t, DBATACommand) { DBIdentify, DBAttributes, DBThresholds, DBStatus, DBSense };

typedef struct {
    libusb_device_handle *handle;
    uint32_t tag;
    NSTimeInterval deadline;
} DBBOTSession;

static BOOL DBSessionActive(DBBOTSession *session) {
    return !DBSmartCancelled && NSProcessInfo.processInfo.systemUptime < session->deadline;
}

// The caller can only select one of the five read-only CDBs below.
static NSData *DBBOTRead(DBBOTSession *session, DBATACommand command, BOOL sat16, BOOL *passed) {
    if (!DBSessionActive(session)) return nil;
    BOOL sector = command < DBStatus;
    uint32_t length = sector ? 512 : (command == DBSense ? 64 : 0);
    uint32_t tag = ++session->tag;
    uint8_t cbw[31] = {'U', 'S', 'B', 'C'};
    OSWriteLittleInt32(cbw, 4, tag);
    OSWriteLittleInt32(cbw, 8, length);
    cbw[12] = 0x80;
    uint8_t *cdb = cbw + 15;
    if (command == DBSense) {
        cbw[14] = 6;
        cdb[0] = 3; cdb[1] = 1; cdb[4] = 64;
    } else {
        cbw[14] = sat16 ? 16 : 12;
        cdb[0] = sat16 ? 0x85 : 0xa1;
        cdb[1] = sector ? 8 : 6;
        cdb[2] = sector ? 0x0e : 0x20;
        const uint8_t features[] = {0, 0xd0, 0xd1, 0xda};
        cdb[sat16 ? 4 : 3] = features[command];
        cdb[sat16 ? 6 : 4] = sector;
        cdb[sat16 ? 10 : 6] = command == DBIdentify ? 0 : 0x4f;
        cdb[sat16 ? 12 : 7] = command == DBIdentify ? 0 : 0xc2;
        cdb[sat16 ? 14 : 9] = command == DBIdentify ? 0xec : 0xb0;
    }
    int sent = 0;
    if (libusb_bulk_transfer(session->handle, 0x02, cbw, sizeof cbw, &sent, 5000) || sent != sizeof cbw)
        return nil;

    uint8_t bytes[512] = {0}, status[13] = {0};
    int received = 0, statusLength = 0;
    if (length) {
        if (!DBSessionActive(session)) return nil;
        int error = libusb_bulk_transfer(session->handle, 0x81, bytes, length, &received, 5000);
        if (error == LIBUSB_ERROR_PIPE) {
            if (libusb_clear_halt(session->handle, 0x81)) return nil;
            received = 0;
        } else if (error || received < 0 || received > (int)length) {
            return nil;
        } else if (received == sizeof status && !memcmp(bytes, "USBS", 4)) {
            memcpy(status, bytes, sizeof status);
            statusLength = sizeof status;
            received = 0;
        }
    }
    if (!statusLength) {
        if (!DBSessionActive(session)) return nil;
        int error = libusb_bulk_transfer(session->handle, 0x81, status, sizeof status, &statusLength, 5000);
        if (error == LIBUSB_ERROR_PIPE) {
            if (libusb_clear_halt(session->handle, 0x81) || !DBSessionActive(session)) return nil;
            error = libusb_bulk_transfer(session->handle, 0x81, status, sizeof status, &statusLength, 5000);
        }
        if (error) return nil;
    }
    if (statusLength != sizeof status || memcmp(status, "USBS", 4) ||
        OSReadLittleInt32(status, 4) != tag || OSReadLittleInt32(status, 8) != length - received ||
        status[12] > 1) return nil;
    *passed = status[12] == 0;
    return [NSData dataWithBytes:bytes length:received];
}

static uint8_t DBSum(const uint8_t *bytes, NSUInteger length) {
    uint8_t sum = 0;
    for (NSUInteger i = 0; i < length; i++) sum += bytes[i];
    return sum;
}

static BOOL DBSectorChecksum(NSData *data) {
    return data.length == 512 && DBSum(data.bytes, data.length) == 0;
}

static NSString *DBIdentifyModel(NSData *data) {
    if (data.length != 512) return nil;
    const uint8_t *bytes = data.bytes;
    if ((!bytes[0] && !bytes[1]) || (bytes[0] == 255 && bytes[1] == 255) ||
        (bytes[510] == 0xa5 && !DBSectorChecksum(data))) return nil;
    uint8_t model[40];
    for (NSUInteger i = 0; i < sizeof model; i++) {
        model[i] = bytes[54 + (i ^ 1)];
        if (model[i] && (model[i] < ' ' || model[i] > '~')) return nil;
    }
    NSUInteger start = 0, end = sizeof model;
    while (start < end && (model[start] == 0 || model[start] == ' ')) start++;
    while (end > start && (model[end-1] == 0 || model[end-1] == ' ')) end--;
    return end > start ? [[NSString alloc] initWithBytes:model + start length:end - start encoding:NSASCIIStringEncoding] : nil;
}

static BOOL DBValidAttributes(NSData *data) {
    if (!DBSectorChecksum(data)) return NO;
    const uint8_t *bytes = data.bytes;
    if (!(bytes[0] || bytes[1])) return NO;
    BOOL seen[256] = {0}, found = NO;
    for (NSUInteger offset = 2; offset < 362; offset += 12) {
        uint8_t attribute = bytes[offset];
        if (!attribute) continue;
        if (seen[attribute]) return NO;
        seen[attribute] = found = YES;
    }
    return found;
}

static NSString *DBHex(NSData *data) {
    if (!data) return nil;
    const uint8_t *bytes = data.bytes;
    NSMutableString *text = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) [text appendFormat:@"%02x", bytes[i]];
    return text;
}

static int DBDigit(uint8_t digit) {
    if (digit >= '0' && digit <= '9') return digit - '0';
    digit |= 0x20;
    return digit >= 'a' && digit <= 'f' ? digit - 'a' + 10 : -1;
}

static NSData *DBUnhex(id text, NSUInteger limit) {
    if (![text isKindOfClass:NSString.class]) return nil;
    NSData *ascii = [text dataUsingEncoding:NSASCIIStringEncoding];
    if (!ascii || ascii.length % 2 || ascii.length / 2 > limit) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:ascii.length / 2];
    const uint8_t *source = ascii.bytes;
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        int high = DBDigit(source[i * 2]), low = DBDigit(source[i * 2 + 1]);
        if (high < 0 || low < 0) return nil;
        bytes[i] = (high << 4) | low;
    }
    return data;
}

static NSString *DBSenseHealth(NSData *data) {
    const uint8_t *bytes = data.bytes;
    if (data.length < 8 || (bytes[0] & 0x7f) != 0x72 || (bytes[1] & 0x0f) > 1 ||
        bytes[2] || (bytes[3] && bytes[3] != 0x1d) || 8u + bytes[7] > data.length) return nil;
    NSUInteger end = 8 + bytes[7];
    for (NSUInteger offset = 8; offset + 2 <= end;) {
        const uint8_t *descriptor = bytes + offset;
        NSUInteger length = 2 + descriptor[1];
        if (offset + length > end) return nil;
        if (descriptor[0] == 9 && length >= 14) {
            if (!(descriptor[13] & 0x40) || (descriptor[13] & 0xa9) || descriptor[3]) return nil;
            if (descriptor[9] == 0x4f && descriptor[11] == 0xc2) return @"Verified";
            if (descriptor[9] == 0xf4 && descriptor[11] == 0x2c) return @"Failing";
            return nil;
        }
        offset += length;
    }
    return nil;
}

NSDictionary *DBReadUSBSmart(libusb_device_handle *handle, NSString *disk, NSNumber *registry) {
    DBBOTSession session = {handle, 0, NSProcessInfo.processInfo.systemUptime + 120};
    NSMutableArray *notes = [NSMutableArray new];
    for (int mode = 16; mode >= 12; mode -= 4) {
        BOOL passed = NO;
        NSData *identity = DBBOTRead(&session, DBIdentify, mode == 16, &passed);
        if (!identity) return nil;
        if (!passed) {
            NSData *sense = DBBOTRead(&session, DBSense, mode == 16, &passed);
            if (!sense) return nil;
            [notes addObject:[NSString stringWithFormat:@"SAT%d IDENTIFY failed; sense=%@", mode, passed ? DBHex(sense) : @"unavailable"]];
            continue;
        }
        NSString *model = DBIdentifyModel(identity);
        if (!model) return nil;
        NSData *attributes = DBBOTRead(&session, DBAttributes, mode == 16, &passed);
        if (!attributes) return nil;
        if (!passed) {
            NSData *sense = DBBOTRead(&session, DBSense, mode == 16, &passed);
            if (!sense) return nil;
            [notes addObject:[NSString stringWithFormat:@"SAT%d SMART READ DATA failed; sense=%@", mode, passed ? DBHex(sense) : @"unavailable"]];
            continue;
        }
        if (!DBValidAttributes(attributes)) return nil;
        NSData *thresholds = DBBOTRead(&session, DBThresholds, mode == 16, &passed);
        if (!thresholds) return nil;
        if (!passed) {
            NSData *sense = DBBOTRead(&session, DBSense, mode == 16, &passed);
            if (!sense) return nil;
            [notes addObject:[NSString stringWithFormat:@"SAT%d SMART thresholds unavailable; sense=%@", mode, passed ? DBHex(sense) : @"unavailable"]];
            thresholds = nil;
        } else if (!DBSectorChecksum(thresholds)) {
            return nil;
        }
        if (!DBBOTRead(&session, DBStatus, mode == 16, &passed)) return nil;
        NSData *sense = DBBOTRead(&session, DBSense, mode == 16, &passed);
        if (!sense) return nil;
        if (!passed) sense = nil;
        NSMutableData *redacted = [identity mutableCopy];
        uint8_t *bytes = redacted.mutableBytes;
        memset(bytes + 20, 0, 20);
        memset(bytes + 216, 0, 8);
        if (bytes[510] == 0xa5) bytes[511] = (uint8_t)-DBSum(bytes, 511);
        return @{@"version":@1, @"device":disk, @"usb_registry_id":registry,
                 @"captured_unix":@((uint64_t)NSDate.date.timeIntervalSince1970),
                 @"mode":mode == 16 ? @"Sat16" : @"Sat12", @"model":model,
                 @"identity_redacted_hex":DBHex(redacted), @"smart_data_hex":DBHex(attributes),
                 @"thresholds_hex":DBHex(thresholds) ?: NSNull.null,
                 @"status_sense_hex":DBHex(sense) ?: NSNull.null,
                 @"driver_reattached":@NO, @"notes":notes};
    }
    return nil;
}

static void DBAppendReplay(NSMutableString *replay, NSString *command, NSData *data, NSString *result) {
    [replay appendFormat:@"REPORT-IOCTL: DeviceFD=0 Command=%@\nREPORT-IOCTL: DeviceFD=0 Command=%@ returned %@\n",
     command, command, result];
    if (!data) return;
    [replay appendFormat:@"===== [%@] DATA START (BASE-16) =====\n", command];
    const uint8_t *bytes = data.bytes;
    for (NSUInteger offset = 0; offset < data.length; offset += 16) {
        [replay appendFormat:@"%03lu-%03lu: ", offset, offset + 15];
        for (NSUInteger i = offset; i < offset + 16; i++) [replay appendFormat:@"%02x ", bytes[i]];
        [replay appendString:@"\n"];
    }
    [replay appendFormat:@"===== [%@] DATA END (BASE-16) =====\n", command];
}

NSDictionary *DBDecodeUSBSmart(NSDictionary *report, NSString *smartctl) {
    if (geteuid() == 0 || ![report isKindOfClass:NSDictionary.class] ||
        ![report[@"version"] isEqual:@1] || !DBPhysicalDiskID(report[@"device"]) ||
        ![report[@"captured_unix"] isKindOfClass:NSNumber.class]) return nil;
    // An older native capture service boxed the C logical expression as 0 or 1.
    NSNumber *restored = report[@"driver_reattached"];
    if (![restored isKindOfClass:NSNumber.class] ||
        (![restored isEqualToNumber:@NO] && ![restored isEqualToNumber:@YES])) return nil;
    BOOL driverReattached = restored.boolValue;
    NSSet *fields = [NSSet setWithArray:@[@"version", @"device", @"usb_registry_id", @"captured_unix",
        @"mode", @"model", @"identity_redacted_hex", @"smart_data_hex", @"thresholds_hex",
        @"status_sense_hex", @"driver_reattached", @"notes"]];
    if (![[NSSet setWithArray:report.allKeys] isSubsetOfSet:fields] ||
        ![@[@"Sat16", @"Sat12"] containsObject:report[@"mode"] ?: NSNull.null] ||
        ![report[@"usb_registry_id"] isKindOfClass:NSNumber.class] ||
        ![report[@"usb_registry_id"] unsignedLongLongValue]) return nil;
    NSArray *notes = report[@"notes"];
    if (![notes isKindOfClass:NSArray.class] || notes.count > 16) return nil;
    for (id note in notes) {
        if (![note isKindOfClass:NSString.class] || [note lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 2048) return nil;
    }
    NSData *identity = DBUnhex(report[@"identity_redacted_hex"], 512);
    NSString *model = DBIdentifyModel(identity);
    if (![model isEqual:report[@"model"]]) return nil;
    const uint8_t *bytes = identity.bytes;
    for (NSUInteger i = 20; i < 40; i++) if (bytes[i]) return nil;
    for (NSUInteger i = 216; i < 224; i++) if (bytes[i]) return nil;
    NSData *attributes = DBUnhex(report[@"smart_data_hex"], 512);
    if (!DBValidAttributes(attributes)) return nil;
    NSData *thresholds = DBUnhex(report[@"thresholds_hex"], 512);
    NSData *sense = DBUnhex(report[@"status_sense_hex"], 64);
    if ((report[@"thresholds_hex"] && report[@"thresholds_hex"] != NSNull.null && !DBSectorChecksum(thresholds)) ||
        (report[@"status_sense_hex"] && report[@"status_sense_hex"] != NSNull.null && !sense)) return nil;
    NSString *status = DBSenseHealth(sense);
    NSMutableString *replay = [NSMutableString new];
    DBAppendReplay(replay, @"IDENTIFY DEVICE", identity, @"0");
    DBAppendReplay(replay, @"SMART READ ATTRIBUTE VALUES", attributes, @"0");
    DBAppendReplay(replay, @"SMART READ ATTRIBUTE THRESHOLDS", thresholds, thresholds ? @"0" : @"-1 errno=95");
    DBAppendReplay(replay, @"SMART STATUS", nil, status ? @"0" : @"-1 errno=95");
    DBAppendReplay(replay, @"SMART STATUS CHECK", nil, status ? ([status isEqual:@"Verified"] ? @"0" : @"1") : @"-1 errno=95");

    int exitStatus = -1;
    NSData *result = DBSmartRunCommand(smartctl, @[@"-j", @"-i", @"-A", @"-H", @"-"],
                                       [replay dataUsingEncoding:NSASCIIStringEncoding], 20, &exitStatus);
    if (!result || exitStatus < 0 || (exitStatus & 3)) return nil;
    NSDictionary *response = [NSJSONSerialization JSONObjectWithData:result options:0 error:nil];
    if (![response isKindOfClass:NSDictionary.class] || ![response[@"model_name"] isEqual:model]) return nil;
    NSDictionary *ata = response[@"ata_smart_attributes"];
    if (![ata isKindOfClass:NSDictionary.class]) return nil;
    NSArray *table = ata[@"table"];
    if (![table isKindOfClass:NSArray.class]) return nil;
    NSMutableDictionary *raw = [NSMutableDictionary new];
    NSMutableArray *details = [NSMutableArray new];
    for (NSDictionary *row in table) {
        if (![row isKindOfClass:NSDictionary.class] || ![row[@"name"] isKindOfClass:NSString.class] ||
            ![row[@"id"] isKindOfClass:NSNumber.class] || ![row[@"raw"] isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *rawRow = row[@"raw"];
        if ([rawRow[@"value"] isKindOfClass:NSNumber.class]) raw[row[@"name"]] = rawRow[@"value"];
        if (details.count < 30) {
            [details addObject:@{@"id":row[@"id"], @"name":row[@"name"],
                                 @"normalized":row[@"value"] ?: NSNull.null, @"worst":row[@"worst"] ?: NSNull.null,
                                 @"threshold":row[@"thresh"] ?: NSNull.null,
                                 @"raw":rawRow[@"string"] ?: [rawRow[@"value"] description] ?: @""}];
        }
    }
    NSMutableDictionary *health = [@{@"status":status ?: @"Unknown", @"raw":raw} mutableCopy];
    if ([response[@"temperature"] isKindOfClass:NSDictionary.class]) health[@"temperature_c"] = response[@"temperature"][@"current"];
    if ([response[@"power_on_time"] isKindOfClass:NSDictionary.class]) health[@"power_on_hours"] = response[@"power_on_time"][@"hours"];
    health[@"power_cycles"] = response[@"power_cycle_count"];
    // ATA attribute IDs vary by model. Use the drive database's named counters.
    for (NSString *name in @[@"Unsafe_Shutdown_Count", @"Unclean_Shutdown_Ct", @"Unexpected_Power_Loss",
                             @"Unexpect_Power_Loss_Ct", @"Unexpect_Power_Loss", @"Unexpected_Power_Cycle"]) {
        if (raw[name]) {
            health[@"unsafe_shutdowns"] = raw[name];
            break;
        }
    }
    NSNumber *average = raw[@"Average_Erase_Count"], *rated = raw[@"Max_Erase_Count_of_Spec"];
    if (average && average.doubleValue >= 0 && rated.doubleValue > 0)
        health[@"percentage_used"] = @(MIN(255.0, average.doubleValue / rated.doubleValue * 100));
    if (raw[@"Host_Writes_32MiB"]) health[@"bytes_written"] = @([raw[@"Host_Writes_32MiB"] doubleValue] * 33554432.0);
    if (raw[@"Host_Reads_32MiB"]) health[@"bytes_read"] = @([raw[@"Host_Reads_32MiB"] doubleValue] * 33554432.0);
    NSMutableArray *warnings = [notes mutableCopy];
    if (exitStatus & 4) [warnings addObject:@"Some optional offline decoder commands were unavailable."];
    if (!status) [warnings addObject:@"SMART RETURN STATUS was unavailable; overall health remains Unknown."];
    if (!driverReattached) [warnings addObject:@"USB driver restoration was not confirmed. Reconnect the SSD."];
    [warnings addObject:@"This is a captured snapshot, not live temperature or continuous monitoring."];
    return @{@"version":@1, @"captured_unix":report[@"captured_unix"], @"model":model,
             @"source":@"Direct USB BOT / SAT snapshot", @"health":health,
             @"driver_reattached":@(driverReattached), @"warnings":warnings, @"ata_attributes":details};
}
