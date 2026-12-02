// USB SMART port of SSD Scope for Mac (MIT). See ThirdParty/SSDScope/UPSTREAM.md.
#import <Foundation/Foundation.h>
#import <signal.h>
#import <libusb.h>

extern volatile sig_atomic_t DBSmartCancelled;
NSData *DBSmartRunCommand(NSString *path, NSArray<NSString *> *args, NSData *input,
                          NSTimeInterval timeout, int *status);
BOOL DBPhysicalDiskID(NSString *name);
NSDictionary *DBReadUSBSmart(libusb_device_handle *handle, NSString *disk, NSNumber *registry);
NSDictionary *DBDecodeUSBSmart(NSDictionary *report, NSString *smartctl);
