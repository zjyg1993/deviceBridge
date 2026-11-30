#pragma once

#import <Cocoa/Cocoa.h>

typedef struct {
    NSRect information;
    NSRect metrics;
    NSRect actions;
} BBDeviceRowColumns;

static inline BBDeviceRowColumns BBDeviceRowColumnsForWidth(CGFloat width) {
    const CGFloat inset = 16;
    const CGFloat gap = 12;
    CGFloat columnWidth = MAX(0, (width - 2 * inset - 2 * gap) / 3);
    CGFloat stride = columnWidth + gap;
    return (BBDeviceRowColumns){
        .information = NSMakeRect(inset, 0, columnWidth, 0),
        .metrics = NSMakeRect(inset + stride, 0, columnWidth, 0),
        .actions = NSMakeRect(inset + 2 * stride, 0, columnWidth, 0),
    };
}

enum {
    BBDeviceRowSwitchWidth = 44,
    BBDeviceRowRefreshGap = 18,
    BBDeviceRowRefreshWidth = 30,
};

static inline CGFloat BBDeviceRowSwitchX(NSRect actions) {
    return NSMaxX(actions) - BBDeviceRowRefreshWidth - BBDeviceRowRefreshGap - BBDeviceRowSwitchWidth;
}
