//
//  OpenMTManager.m
//  OpenMultitouchSupport
//
//  Created by Takuto Nakamura on 2019/07/11.
//  Copyright © 2019 Takuto Nakamura. All rights reserved.
//

#import <Cocoa/Cocoa.h>

#import "OpenMTManagerInternal.h"
#import "OpenMTListenerInternal.h"
#import "OpenMTTouchInternal.h"
#import "OpenMTEventInternal.h"
#import "OpenMTInternal.h"

@interface OpenMTManager()

@property (strong, readwrite) NSMutableArray *listeners;
@property (assign, readwrite) MTDeviceRef device;
@property (atomic, assign, readwrite) BOOL isPausedForSleep;
@property (atomic, assign, readwrite) uint64_t sleepGeneration;

@end

@implementation OpenMTManager

+ (BOOL)systemSupportsMultitouch {
    return MTDeviceIsAvailable();
}

+ (OpenMTManager *)sharedManager {
    static OpenMTManager *sharedManager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedManager = self.new;
    });
    return sharedManager;
}

- (instancetype)init {
    if (self = [super init]) {
        self.listeners = NSMutableArray.new;
        
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(didWakeUp:) name:NSWorkspaceDidWakeNotification object:nil];
    }
    return self;
}

- (void)makeDevice {
    if (MTDeviceIsAvailable()) {
        self.device = MTDeviceCreateDefault();
        if (!self.device) {
            return;
        }
        
        uuid_t guid;
        OSStatus err = MTDeviceGetGUID(self.device, &guid);
        if (!err) {
            uuid_string_t val;
            uuid_unparse(guid, val);
            NSLog(@"GUID: %s", val);
        }
        
        int type;
        err = MTDeviceGetDriverType(self.device, &type);
        if (!err) NSLog(@"Driver Type: %d", type);
        
        uint64_t deviceID;
        err = MTDeviceGetDeviceID(self.device, &deviceID);
        if (!err) NSLog(@"DeviceID: %llu", deviceID);
        
        int familyID;
        err = MTDeviceGetFamilyID(self.device, &familyID);
        if (!err) NSLog(@"FamilyID: %d", familyID);
        
        int width, height;
        err = MTDeviceGetSensorSurfaceDimensions(self.device, &width, &height);
        if (!err) NSLog(@"Surface Dimensions: %d x %d ", width, height);
        
        int rows, cols;
        err = MTDeviceGetSensorDimensions(self.device, &rows, &cols);
        if (!err) NSLog(@"Dimensions: %d x %d ", rows, cols);
        
        bool isOpaque = MTDeviceIsOpaqueSurface(self.device);
        NSLog(isOpaque ? @"Opaque: true" : @"Opaque: false");
        
        // MTPrintImageRegionDescriptors(self.device); work
    }
}

//- (void)handlePathEvent:(OpenMTTouch *)touch {
//    NSLog(@"%@", touch.description);
//}

- (void)handleMultitouchEvent:(OpenMTEvent *)event {
    for (int i = 0; i < (int)self.listeners.count; i++) {
        OpenMTListener *listener = self.listeners[i];
        if (listener.dead) {
            [self removeListener:listener];
            continue;
        }
        if (!listener.listening) {
            continue;
        }
        dispatchResponse(^{
            [listener listenToEvent:event];
        });
    }
}

- (void)startHandlingMultitouchEvents {
    self.isPausedForSleep = NO;
    if (self.device != NULL) {
        @try {
            MTRegisterContactFrameCallback(self.device, contactEventHandler);
            if (!MTDeviceIsRunning(self.device)) {
                MTDeviceStart(self.device, 0);
            }
        } @catch (NSException *exception) {
            NSLog(@"Failed Start Handling Multitouch Events");
        }
        return;
    }

    [self makeDevice];
    if (!self.device) {
        return;
    }
    @try {
        MTRegisterContactFrameCallback(self.device, contactEventHandler); // work
        // MTEasyInstallPrintCallbacks(self.device, YES, NO, NO, NO, NO, NO); // work
        // MTRegisterPathCallback(self.device, pathEventHandler); // work
        // MTRegisterMultitouchImageCallback(self.device, MTImagePrintCallback); // not work
        MTDeviceStart(self.device, 0);
    } @catch (NSException *exception) {
        NSLog(@"Failed Start Handling Multitouch Events");
    }
}

- (void)stopHandlingMultitouchEvents {
    MTDeviceRef dev = self.device;
    if (!dev) { return; }
    // Clear immediately to prevent dangling pointer / double-release across sleep or repeated stops.
    self.device = NULL;
    self.isPausedForSleep = NO;
    @try {
        MTUnregisterContactFrameCallback(dev, contactEventHandler); // work
        // MTUnregisterPathCallback(dev, pathEventHandler); // work
        // MTUnregisterImageCallback(dev, MTImagePrintCallback); // not work
    } @catch (NSException *exception) {
        NSLog(@"Failed Unregistering Multitouch Callback");
    }

    // Give internal MultitouchSupport threads a brief drain window before stopping/releasing.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            if (MTDeviceIsRunning(dev)) {
                MTDeviceStop(dev);
            }
            MTDeviceRelease(dev);
        } @catch (NSException *exception) {
            NSLog(@"Failed Stop Handling Multitouch Events");
        }
    });
}

- (void)willSleep:(NSNotification *)note {
    self.sleepGeneration += 1;
    self.isPausedForSleep = YES;
    // Unregister synchronously without calling MTDeviceStop/MTDeviceRelease during sleep teardown,
    // which can trigger CFRunLoopSourceInvalidate / _CFAssertMismatchedTypeID SIGILL crashes.
    MTDeviceRef dev = self.device;
    if (dev) {
        MTUnregisterContactFrameCallback(dev, contactEventHandler);
    }
}

- (void)didWakeUp:(NSNotification *)note {
    uint64_t generation = self.sleepGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation != self.sleepGeneration || self.listeners.count == 0) {
            self.isPausedForSleep = NO;
            return;
        }

        if (self.device != NULL) {
            MTRegisterContactFrameCallback(self.device, contactEventHandler);
            if (!MTDeviceIsRunning(self.device)) {
                OSStatus status = MTDeviceStart(self.device, 0);
                if (status != 0) {
                    // Replace sleep-invalidated handle without calling MTDeviceStop on it.
                    self.device = NULL;
                    [self startHandlingMultitouchEvents];
                    return;
                }
            }
            self.isPausedForSleep = NO;
        } else {
            [self startHandlingMultitouchEvents];
        }
    });
}

// Public Function
- (OpenMTListener *)addListenerWithTarget:(id)target selector:(SEL)selector {
    __block OpenMTListener *listener = nil;
    dispatchSync(dispatch_get_main_queue(), ^{
        if (!self.class.systemSupportsMultitouch) { return; }
        listener = [[OpenMTListener alloc] initWithTarget:target selector:selector];
        if (self.listeners.count == 0) {
            [self startHandlingMultitouchEvents];
        }
        [self.listeners addObject:listener];
    });
    return listener;
}

- (void)removeListener:(OpenMTListener *)listener {
    dispatchSync(dispatch_get_main_queue(), ^{
        [self.listeners removeObject:listener];
        if (self.listeners.count == 0) {
            [self stopHandlingMultitouchEvents];
        }
    });
}

// Utility Tools C Language
static void dispatchSync(dispatch_queue_t queue, dispatch_block_t block) {
    if (!strcmp(dispatch_queue_get_label(queue), dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL))) {
        block();
        return;
    }
    dispatch_sync(queue, block);
}

static void dispatchResponse(dispatch_block_t block) {
    static dispatch_queue_t responseQueue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        responseQueue = dispatch_queue_create("com.kyome.openmt", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_sync(responseQueue, block);
}

static int contactEventHandler(MTDeviceRef eventDevice, MTTouch eventTouches[], int numTouches, double timestamp, int frame) {
    OpenMTManager *manager = OpenMTManager.sharedManager;
    if (manager.isPausedForSleep) {
        return 0;
    }

    NSMutableArray *touches = [NSMutableArray array];
    
    for (int i = 0; i < numTouches; i++) {
        OpenMTTouch *touch = [[OpenMTTouch alloc] initWithMTTouch:&eventTouches[i]];
        [touches addObject:touch];
    }
    
    OpenMTEvent *event = OpenMTEvent.new;
    event.touches = touches;
    event.deviceID = *(int *)eventDevice;
    event.frameID = frame;
    event.timestamp = timestamp;
    
    [manager handleMultitouchEvent:event];
    // Return 0 so frames pass through to macOS system gesture recognizers (required on macOS 27+).
    return 0;
}

@end
