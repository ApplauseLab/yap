#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int createdImages;
static int destroyedImages;

@interface TrackedImage : NSImage
@end
@implementation TrackedImage
- (instancetype)initWithSize:(NSSize)size {
    self = [super initWithSize:size];
    if (self) createdImages++;
    return self;
}
- (void)dealloc {
    destroyedImages++;
    [super dealloc];
}
@end

// These substitutes suppress only external side effects. Production rendering,
// NSImageView retention, dispatch to the main queue, and timer setup stay real.
@interface HiddenPanel : NSPanel
@end
@implementation HiddenPanel
- (void)orderFrontRegardless {}
@end

@interface NoInputMonitor : NSEvent
@end
@implementation NoInputMonitor
+ (id)addGlobalMonitorForEventsMatchingMask:(NSEventMask)mask handler:(void (^)(NSEvent *))handler {
    return nil;
}
@end

// AppKit can autorelease a replaced image. Give every queued operation a pool
// so the test observes ownership after those temporary retains have drained,
// rather than depending on when the application's event pool next drains.
static void dispatchWithPool(dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_async(queue, ^{
        @autoreleasepool {
            block();
        }
    });
}

#define NSImage TrackedImage
#define NSPanel HiddenPanel
#define dispatch_async dispatchWithPool
#include "overlay_native.h"

void goOverlayStopClicked(void) {}
void goOverlayCancelClicked(void) {}

static void checkLiveImages(int expected, const char *stage) {
    int live = createdImages - destroyedImages;
    if (live != expected) {
        fprintf(stderr, "%s: created=%d destroyed=%d live=%d expected=%d\n",
                stage, createdImages, destroyedImages, live, expected);
        exit(1);
    }
}

static uint64_t footprint(void) {
    struct task_vm_info info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) {
        fputs("cannot read physical footprint\n", stderr);
        exit(1);
    }
    return info.phys_footprint;
}

static void checkRenderedFrame(void) {
    id image = [gWaveformImageView image];
    NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:[image TIFFRepresentation]];
    if (bitmap == nil || bitmap.pixelsWide < 340 || bitmap.pixelsHigh < 35) {
        fputs("waveform frame is missing or has the wrong size\n", stderr);
        exit(1);
    }
    NSInteger y = bitmap.pixelsHigh / 2;
    NSColor *bar = [[bitmap colorAtX:(NSInteger)(1.5 * bitmap.pixelsWide / 340.0) y:y]
                   colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]];
    NSColor *gap = [bitmap colorAtX:(NSInteger)(4.5 * bitmap.pixelsWide / 340.0) y:y];
    if (bar.alphaComponent < 0.9 || bar.greenComponent < 0.9 || bar.redComponent > 0.1 || gap.alphaComponent > 0.1) {
        fputs("waveform green bars or transparent gaps changed\n", stderr);
        exit(1);
    }
}

static void runAnimation(void) {
    @autoreleasepool {
        gWaveformImageView = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 340, 35)];
        // Avoid the separate, already-known upstream negative waveform index.
        // This test must isolate image ownership from that parallel fix.
        gLevelHistoryIndex = 6;
        uint64_t warmFootprint = 0;
        for (int i = 0; i < 10000; i++) {
            @autoreleasepool {
                animationTick();
            }
            checkLiveImages(1, "animation frame");
            if (i == 999) warmFootprint = footprint();
        }
        uint64_t finalFootprint = footprint();
        @autoreleasepool {
            checkRenderedFrame();
        }
        @autoreleasepool {
            [gWaveformImageView setImage:nil];
        }
        checkLiveImages(0, "clear final frame");
        [gWaveformImageView release];
        gWaveformImageView = nil;
        animationTick();
        checkLiveImages(0, "tick without image view");
        printf("PASS animation: frames=%d destroyed=%d live=0 footprint_after_1000=%llu footprint_after_10000=%llu\n",
               createdImages, destroyedImages, (unsigned long long)warmFootprint, (unsigned long long)finalFootprint);
    }
}

static void runShowHide(int cycle) {
    showOverlay();
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            checkLiveImages(1, "initial show");
            if (gAnimationTimer == nil || ![gAnimationTimer isValid]) {
                fputs("show did not start animation timer\n", stderr);
                exit(1);
            }
            // Exercise a second show while already visible as well.
            showOverlay();
            dispatch_async(dispatch_get_main_queue(), ^{
                checkLiveImages(1, "repeated show");
                hideOverlay();
                dispatch_async(dispatch_get_main_queue(), ^{
                    checkLiveImages(0, "hide");
                    if (gAnimationTimer != nil) {
                        fputs("hide did not invalidate animation timer\n", stderr);
                        exit(1);
                    }
                    if (cycle < 99) {
                        runShowHide(cycle + 1);
                    } else {
                        // Destroy directly after showing: cleanup must also release
                        // the last frame when no preceding hide took place.
                        showOverlay();
                        destroyOverlay();
                        dispatch_async(dispatch_get_main_queue(), ^{
                            checkLiveImages(0, "destroy");
                            if (gWaveformImageView != nil || gOverlayPanel != nil || gAnimationTimer != nil) {
                                fputs("destroy did not clear overlay state\n", stderr);
                                exit(1);
                            }
                            printf("PASS show-hide: cycles=100 images=%d destroyed=%d live=0 timer_stopped=yes\n",
                                   createdImages, destroyedImages);
                            exit(0);
                        });
                    }
                });
            });
        }
    });
}

static void runTimedAnimation(void) {
    showOverlay();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (createdImages < 2) {
            fputs("scheduled animation timer did not render frames\n", stderr);
            exit(1);
        }
        hideOverlay();
        dispatch_async(dispatch_get_main_queue(), ^{
            checkLiveImages(0, "timed hide");
            int stoppedAt = createdImages;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{
                checkLiveImages(0, "after timer stopped");
                if (createdImages != stoppedAt || gAnimationTimer != nil) {
                    fputs("animation continued after hiding\n", stderr);
                    exit(1);
                }
                printf("PASS timed: images=%d destroyed=%d live=0 no_frames_after_hide=yes\n",
                       createdImages, destroyedImages);
                exit(0);
            });
        });
    });
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        SEL monitor = @selector(addGlobalMonitorForEventsMatchingMask:handler:);
        method_setImplementation(class_getClassMethod([NSEvent class], monitor),
                                 method_getImplementation(class_getClassMethod([NoInputMonitor class], monitor)));
        if (argc == 2 && strcmp(argv[1], "animation") == 0) {
            runAnimation();
            return 0;
        }
        if (argc == 2 && strcmp(argv[1], "show-hide") == 0) {
            runShowHide(0);
            [NSApp run];
        }
        if (argc == 2 && strcmp(argv[1], "timed") == 0) {
            runTimedAnimation();
            [NSApp run];
        }
        return 2;
    }
}
