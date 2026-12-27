/* main.m - Blanket OS.app
 *
 * One window showing the guest's 1024x640 framebuffer, scaled to fit, with
 * pointer and keyboard forwarded into the guest's input ring, and an Update
 * button that installs a newer guest image from the manifest named in
 * UpdateConfig.plist inside this bundle.
 */
#import <Cocoa/Cocoa.h>
#import <math.h>
#import <stdlib.h>

#import "BOVM.h"
#import "BOUpdater.h"
#import "BOAppUpdate.h"
#import "BOAgentLink.h"

/* macOS virtual key code -> the Set1-derived code the guest maps. US layout.
 * 0 means this key has no guest equivalent. */
/* Where the running image came from, in words: the copy shipped inside this
 * app, the copy a previous drop installed, or the file he just dropped. The
 * window says which, because an image nobody can identify is a defect. */
static NSString *gImageSourceLabel = nil;

static uint16_t BOEventCodeForMacKey(unsigned short kc) {
    switch (kc) {
        case 0:   return 30;  /* A */
        case 1:   return 31;  /* S */
        case 2:   return 32;  /* D */
        case 3:   return 33;  /* F */
        case 4:   return 35;  /* H */
        case 5:   return 34;  /* G */
        case 6:   return 44;  /* Z */
        case 7:   return 45;  /* X */
        case 8:   return 46;  /* C */
        case 9:   return 47;  /* V */
        case 11:  return 48;  /* B */
        case 12:  return 16;  /* Q */
        case 13:  return 17;  /* W */
        case 14:  return 18;  /* E */
        case 15:  return 19;  /* R */
        case 16:  return 21;  /* Y */
        case 17:  return 20;  /* T */
        case 18:  return 2;   /* 1 */
        case 19:  return 3;   /* 2 */
        case 20:  return 4;   /* 3 */
        case 21:  return 5;   /* 4 */
        case 22:  return 7;   /* 6 */
        case 23:  return 6;   /* 5 */
        case 24:  return 13;  /* = */
        case 25:  return 10;  /* 9 */
        case 26:  return 8;   /* 7 */
        case 27:  return 12;  /* - */
        case 28:  return 9;   /* 8 */
        case 29:  return 11;  /* 0 */
        case 30:  return 27;  /* ] */
        case 31:  return 24;  /* O */
        case 32:  return 22;  /* U */
        case 33:  return 26;  /* [ */
        case 34:  return 23;  /* I */
        case 35:  return 25;  /* P */
        case 36:  return 28;  /* Return */
        case 37:  return 38;  /* L */
        case 38:  return 36;  /* J */
        case 39:  return 40;  /* ' */
        case 40:  return 37;  /* K */
        case 41:  return 39;  /* ; */
        case 42:  return 43;  /* \ */
        case 43:  return 51;  /* , */
        case 44:  return 53;  /* / */
        case 45:  return 49;  /* N */
        case 46:  return 50;  /* M */
        case 47:  return 52;  /* . */
        case 48:  return 15;  /* Tab */
        case 49:  return 57;  /* Space */
        case 50:  return 41;  /* ` */
        case 51:  return 14;  /* Delete (backspace) */
        case 53:  return 1;   /* Escape */
        case 55:  return 125; /* Command */
        case 56:  return 42;  /* Shift */
        case 57:  return 58;  /* Caps Lock */
        case 58:  return 56;  /* Option */
        case 59:  return 29;  /* Control */
        case 60:  return 54;  /* Right Shift */
        case 61:  return 100; /* Right Option */
        case 62:  return 97;  /* Right Control */
        case 96:  return 63;  /* F5 */
        case 97:  return 64;  /* F6 */
        case 98:  return 65;  /* F7 */
        case 99:  return 61;  /* F3 */
        case 100: return 66;  /* F8 */
        case 101: return 67;  /* F9 */
        case 103: return 87;  /* F11 */
        case 109: return 68;  /* F10 */
        case 111: return 88;  /* F12 */
        case 114: return 110; /* Insert / Help */
        case 115: return 102; /* Home */
        case 116: return 104; /* Page Up */
        case 117: return 111; /* Forward Delete */
        case 118: return 62;  /* F4 */
        case 119: return 107; /* End */
        case 120: return 60;  /* F2 */
        case 121: return 109; /* Page Down */
        case 122: return 59;  /* F1 */
        case 123: return 105; /* Left */
        case 124: return 106; /* Right */
        case 125: return 108; /* Down */
        case 126: return 103; /* Up */
        default:  return 0;
    }
}

@interface BOGuestView : NSView
@property (nonatomic, strong) BOVM *vm;
@property (nonatomic, assign) NSRect imageRect;
/* YES before an image has been installed: the window shows what to do instead
 * of a black rectangle, and the whole window is the drop target. */
@property (nonatomic, assign) BOOL showsDropHint;
/* Called on the main thread when a .ados file is dropped anywhere on the window. */
@property (nonatomic, copy) void (^imageDropHandler)(NSURL *url);
- (void)refresh;
@end

@implementation BOGuestView {
    uint8_t *_pixels;
    NSEventModifierFlags _lastFlags;
    BOOL _dragHighlight;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _pixels = calloc(1, (size_t)4096 * 640);
        self.wantsLayer = YES;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}

- (void)dealloc {
    if (_pixels) free(_pixels);
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (BOOL)isOpaque { return YES; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in [[self trackingAreas] copy]) [self removeTrackingArea:area];
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                        options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                                                                 NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                                          owner:self
                                                       userInfo:nil];
    [self addTrackingArea:area];
}

- (NSRect)imageRectForBounds:(NSRect)bounds {
    CGFloat sx = bounds.size.width / 1024.0;
    CGFloat sy = bounds.size.height / 640.0;
    CGFloat s = MIN(sx, sy);
    CGFloat w = 1024.0 * s;
    CGFloat h = 640.0 * s;
    return NSMakeRect(bounds.origin.x + (bounds.size.width - w) / 2.0,
                      bounds.origin.y + (bounds.size.height - h) / 2.0, w, h);
}

- (void)refresh {
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor blackColor] setFill];
    NSRectFill(self.bounds);

    if (_dragHighlight) {
        NSBezierPath *border = [NSBezierPath bezierPathWithRect:NSInsetRect(self.bounds, 3, 3)];
        [border setLineWidth:6.0];
        [[NSColor colorWithCalibratedWhite:1.0 alpha:0.55] setStroke];
        [border stroke];
    }

    if (self.showsDropHint) {
        NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
        style.alignment = NSTextAlignmentCenter;
        NSDictionary *attributes = @{
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.88 alpha:1.0],
            NSFontAttributeName: [NSFont systemFontOfSize:16.0],
            NSParagraphStyleAttributeName: style,
        };
        NSString *text = @"Drag the Blanket OS image here\n\nor click Choose Image";
        NSRect box = NSMakeRect(40.0, NSMidY(self.bounds) - 60.0, self.bounds.size.width - 80.0, 120.0);
        [text drawInRect:box withAttributes:attributes];
        return;
    }

    if (self.vm == nil || _pixels == NULL) return;
    if (![self.vm guestReady]) {
        [self drawNotReady];
        return;
    }
    [self.vm copyFramebufferInto:_pixels];

    NSRect target = [self imageRectForBounds:self.bounds];
    self.imageRect = target;

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, _pixels, (size_t)4096 * 640, NULL);
    if (provider == NULL) { CGColorSpaceRelease(space); return; }
    /* The guest's bytes are B,G,R,X with X undefined; kCGImageAlphaNoneSkipFirst
     * with 32-bit little-endian byte order presents exactly that, ignoring X. */
    CGImageRef image = CGImageCreate(1024, 640, 8, 32, 4096, space,
                                     (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst),
                                     provider, NULL, false, kCGRenderingIntentDefault);
    if (image != NULL) {
        CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
        if (ctx != NULL) {
            CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
            CGContextDrawImage(ctx, NSRectToCGRect(target), image);
        }
        CGImageRelease(image);
    }
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
}

/* The VM is up but the guest has not set its ready word, so there is no frame
 * to show. A black rectangle tells him nothing; this says what the host can
 * see - whether the CPU ever executed, where it is, and anything the guest
 * printed before it stalled - in the window itself, so a stalled boot
 * diagnoses itself without hunting log files. */
- (void)drawNotReady {
    NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *head = @{
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.95 alpha:1.0],
        NSFontAttributeName: [NSFont boldSystemFontOfSize:13.0],
        NSParagraphStyleAttributeName: style,
    };
    NSDictionary *mono = @{
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.84 alpha:1.0],
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightRegular],
        NSParagraphStyleAttributeName: style,
    };
    NSDictionary *dim = @{
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.60 alpha:1.0],
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10.0 weight:NSFontWeightRegular],
        NSParagraphStyleAttributeName: style,
    };

    CGFloat x = 24.0;
    CGFloat w = MAX(self.bounds.size.width - 48.0, 200.0);
    CGFloat y = self.bounds.size.height - 30.0;

    /* EVERY LINE DRAWN HERE IS ALSO WRITTEN TO THE HOST LOG, same text, same
     * order, as it is drawn. A diagnostic that exists only as pixels cannot be
     * quoted: a photograph of this panel was misread three times in one night,
     * once by 132 MB on a fault address. */
    NSMutableString *panelLog = [NSMutableString string];

    NSString *title = @"Blanket OS has not drawn anything yet";
    [title drawInRect:NSMakeRect(x, y - 17.0, w, 17.0) withAttributes:head];
    [panelLog appendFormat:@"%@\n", title];
    y -= 30.0;

    /* The run loop's own state first: it is true whether or not a reading has
     * been taken, and it is the difference between a guest that is still going
     * and one that stopped. The old sentence here said the host had not taken
     * its first reading, which blamed the host for a guest that had finished. */
    NSString *state = [self.vm runStateText];
    NSString *diag = [self.vm diagnosticText];
    if (diag.length == 0) diag = @"No reading yet: the host reads the CPU once a second while it is stopped.";
    diag = [NSString stringWithFormat:@"%@\n%@", state, diag];
    NSRect dRect = [diag boundingRectWithSize:NSMakeSize(w, 240.0)
                                      options:NSStringDrawingUsesLineFragmentOrigin
                                   attributes:mono];
    [diag drawInRect:NSMakeRect(x, y - dRect.size.height, w, dRect.size.height) withAttributes:mono];
    [panelLog appendFormat:@"%@\n", diag];
    y -= dRect.size.height + 22.0;

    if (y < 60.0) { [self logPanel:panelLog]; return; }

    NSString *firstExits = [self.vm firstExitsText];
    if (firstExits.length) {
        [@"Exits to the host:" drawInRect:NSMakeRect(x, y - 13.0, w, 13.0) withAttributes:mono];
        [panelLog appendString:@"Exits to the host:\n"];
        y -= 16.0;
        NSArray<NSString *> *exits = [firstExits componentsSeparatedByString:@"\n"];
        NSUInteger shown = 0;
        for (NSString *line in exits) {
            if (line.length == 0) continue;
            if (shown >= 8 || y < 96.0) break;
            [line drawInRect:NSMakeRect(x, y - 12.0, w, 12.0) withAttributes:dim];
            [panelLog appendFormat:@"%@\n", line];
            y -= 12.0;
            shown++;
        }
        y -= 6.0;
    }

    NSString *hex = [self.vm consoleHexTail:24];
    if (hex.length) {
        NSString *hexLine = [NSString stringWithFormat:@"Last console bytes: %@", hex];
        [hexLine drawInRect:NSMakeRect(x, y - 12.0, w, 12.0) withAttributes:dim];
        [panelLog appendFormat:@"%@\n", hexLine];
        y -= 18.0;
    }

    if (y < 60.0) { [self logPanel:panelLog]; return; }
    NSString *console = [self.vm consoleText];
    NSString *header = console.length ? @"The guest printed:" : @"The guest has printed nothing.";
    [header drawInRect:NSMakeRect(x, y - 14.0, w, 14.0) withAttributes:mono];
    [panelLog appendFormat:@"%@\n", header];
    y -= 20.0;

    if (console.length == 0) { [self logPanel:panelLog]; return; }
    NSArray<NSString *> *lines = [console componentsSeparatedByString:@"\n"];
    NSUInteger from = lines.count > 18 ? lines.count - 18 : 0;
    for (NSUInteger i = from; i < lines.count && y > 34.0; i++) {
        NSString *line = lines[i];
        if (line.length == 0) continue;
        [line drawInRect:NSMakeRect(x, y - 12.0, w, 12.0) withAttributes:dim];
        [panelLog appendFormat:@"%@\n", line];
        y -= 12.0;
    }
    [self logPanel:panelLog];
}

/* The panel's own text, written to the host log when it changes: one record per
 * change, one timestamp in front, and the body is exactly what was drawn. */
- (void)logPanel:(NSString *)text {
    static NSString *last = nil;
    if (text.length == 0) return;
    if (last != nil && [last isEqualToString:text]) return;
    last = [text copy];
    BOLog(@"panel (as drawn):\n%@", text);
}

- (NSPoint)guestPointForEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect r = self.imageRect;
    if (r.size.width <= 0.0 || r.size.height <= 0.0) return NSMakePoint(-1, -1);
    double fx = (p.x - r.origin.x) / r.size.width;
    double fy = (p.y - r.origin.y) / r.size.height;
    int gx = (int)lround(fx * 1023.0);
    int gy = (int)lround((1.0 - fy) * 639.0);
    if (gx < 0) gx = 0;
    if (gx > 1023) gx = 1023;
    if (gy < 0) gy = 0;
    if (gy > 639) gy = 639;
    return NSMakePoint(gx, gy);
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint g = [self guestPointForEvent:event];
    if (g.x >= 0) [self.vm postPointerX:(int32_t)g.x y:(int32_t)g.y];
}

- (void)mouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)mouseEntered:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)mouseExited:(NSEvent *)event { (void)event; }

- (void)mouseDown:(NSEvent *)event {
    [self mouseMoved:event];
    [self.vm postButton:0x110 pressed:YES];
}

- (void)mouseUp:(NSEvent *)event {
    [self mouseMoved:event];
    [self.vm postButton:0x110 pressed:NO];
}

- (void)rightMouseDown:(NSEvent *)event {
    [self mouseMoved:event];
    [self.vm postButton:0x111 pressed:YES];
}

- (void)rightMouseUp:(NSEvent *)event {
    [self.vm postButton:0x111 pressed:NO];
}

- (void)otherMouseDown:(NSEvent *)event {
    [self mouseMoved:event];
    [self.vm postButton:0x112 pressed:YES];
}

- (void)otherMouseUp:(NSEvent *)event {
    [self.vm postButton:0x112 pressed:NO];
}

/* Drag and drop: the whole window is the target. Any .ados file dropped
 * anywhere on it is installed as the system image. */
- (NSURL *)imageURLFromDrag:(id<NSDraggingInfo>)sender {
    NSPasteboard *board = [sender draggingPasteboard];
    NSDictionary *options = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    NSArray *urls = [board readObjectsForClasses:@[[NSURL class]] options:options];
    for (NSURL *url in urls) {
        if ([[url pathExtension] caseInsensitiveCompare:@"ados"] == NSOrderedSame) return url;
    }
    return nil;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if ([self imageURLFromDrag:sender] == nil) return NSDragOperationNone;
    _dragHighlight = YES;
    [self setNeedsDisplay:YES];
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return [self imageURLFromDrag:sender] == nil ? NSDragOperationNone : NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    _dragHighlight = NO;
    [self setNeedsDisplay:YES];
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    return [self imageURLFromDrag:sender] != nil;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    _dragHighlight = NO;
    [self setNeedsDisplay:YES];
    NSURL *url = [self imageURLFromDrag:sender];
    if (url == nil) return NO;
    if (self.imageDropHandler) self.imageDropHandler(url);
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    uint16_t code = BOEventCodeForMacKey(event.keyCode);
    if (code != 0) [self.vm postKey:code pressed:YES];
    /* No super call: an unmapped key must not beep the Mac. */
}

- (void)keyUp:(NSEvent *)event {
    uint16_t code = BOEventCodeForMacKey(event.keyCode);
    if (code != 0) [self.vm postKey:code pressed:NO];
}

/* Modifier keys arrive as flagsChanged rather than keyDown/keyUp, so the guest
 * only ever sees a Shift press if it is synthesised here. */
- (void)flagsChanged:(NSEvent *)event {
    NSEventModifierFlags now = event.modifierFlags & (NSEventModifierFlagShift |
                                                      NSEventModifierFlagControl |
                                                      NSEventModifierFlagOption |
                                                      NSEventModifierFlagCommand);
    NSEventModifierFlags changed = now ^ _lastFlags;
    struct { NSEventModifierFlags flag; uint16_t code; } table[] = {
        { NSEventModifierFlagShift,   42  },
        { NSEventModifierFlagControl, 29  },
        { NSEventModifierFlagOption,  56  },
        { NSEventModifierFlagCommand, 125 },
    };
    for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
        if ((changed & table[i].flag) != 0) {
            [self.vm postKey:table[i].code pressed:((now & table[i].flag) != 0)];
        }
    }
    _lastFlags = now;
}

@end

@interface BOAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic, strong) BOVM *vm;
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) BOGuestView *view;
@property (nonatomic, strong) NSButton *updateButton;
@property (nonatomic, strong) NSButton *chooseImageButton;
/* Shown only when a boot has produced no frame and an older image is still on
 * disk. One press, one rename, no download. */
@property (nonatomic, strong) NSButton *restoreButton;
/* THE CONNECTION HE ASKED FOR. The button starts and ends the listener; the
 * label is the listener's own answer, never the app's guess. */
@property (nonatomic, strong) BOAgentLink *agentLink;
@property (nonatomic, strong) NSButton *agentButton;
@property (nonatomic, strong) NSTextField *agentLabel;
@property (nonatomic, strong) NSTimer *agentTimer;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSMutableString *consoleTail;
@property (nonatomic, assign) NSEventModifierFlags lastFlags;
@property (nonatomic, assign) BOOL agentPolling;
/* Whether an agent was attached on the last read: the app closes the listener
 * when it goes, so one press is one session. */
@property (nonatomic, assign) BOOL agentWasAttached;
@property (nonatomic, assign) BOOL shuttingDown;
@end

@implementation BOAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    BOLog(@"launch: bundle=%@", [[NSBundle mainBundle] bundlePath]);
    [self buildMenu];

    NSRect contentRect = NSMakeRect(0, 0, 1024, 640);
    self.window = [[NSWindow alloc] initWithContentRect:contentRect
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                         NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = [self windowTitle];
    self.window.delegate = self;
    self.window.contentMinSize = NSMakeSize(512, 320);
    self.window.backgroundColor = [NSColor blackColor];

    self.view = [[BOGuestView alloc] initWithFrame:contentRect];
    self.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.window.contentView = self.view;
    [self.window makeFirstResponder:self.view];

    self.updateButton = [NSButton buttonWithTitle:@"Update" target:self action:@selector(checkForUpdates:)];
    self.updateButton.bezelStyle = NSBezelStyleRounded;
    self.updateButton.frame = NSMakeRect(contentRect.size.width - 92, 10, 82, 24);
    self.updateButton.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    self.updateButton.toolTip = @"Download and install the newest Blanket OS build";
    /* The button is always visible: it is the point of the app. With no update
     * source packaged in, it says so plainly instead of disappearing. */
    [self.view addSubview:self.updateButton];

    /* THE CONNECTION, in the window's own bottom bar: one button, one line of
     * text, the same treatment as the update status. No new surface. */
    self.agentLink = [[BOAgentLink alloc] init];
    self.agentButton = [NSButton buttonWithTitle:@"Connect an Agent" target:self action:@selector(toggleAgentConnection:)];
    self.agentButton.bezelStyle = NSBezelStyleRounded;
    self.agentButton.frame = NSMakeRect(contentRect.size.width - 244, 10, 142, 24);
    self.agentButton.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    self.agentButton.toolTip = @"Let an agent on this Mac connect to Blanket OS";
    [self.view addSubview:self.agentButton];

    self.agentLabel = [NSTextField labelWithString:@"Not attached. The OS keeps trying; nothing is listening."];
    self.agentLabel.textColor = [NSColor colorWithCalibratedWhite:0.72 alpha:1.0];
    self.agentLabel.font = [NSFont systemFontOfSize:11];
    self.agentLabel.frame = NSMakeRect(10, 32, contentRect.size.width - 250, 16);
    self.agentLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self.view addSubview:self.agentLabel];

    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.textColor = [NSColor whiteColor];
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.frame = NSMakeRect(10, 14, contentRect.size.width - 110, 16);
    self.statusLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self.view addSubview:self.statusLabel];

    self.chooseImageButton = [NSButton buttonWithTitle:@"Choose Image…" target:self action:@selector(chooseImage:)];
    self.chooseImageButton.bezelStyle = NSBezelStyleRounded;
    self.chooseImageButton.frame = NSMakeRect(NSMidX(contentRect) - 70, NSMidY(contentRect) - 100, 140, 28);
    self.chooseImageButton.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin;
    self.chooseImageButton.hidden = YES;
    [self.view addSubview:self.chooseImageButton];

    self.restoreButton = [NSButton buttonWithTitle:@"Put the Previous Image Back" target:self action:@selector(restorePreviousImage:)];
    self.restoreButton.bezelStyle = NSBezelStyleRounded;
    self.restoreButton.frame = NSMakeRect(NSMidX(contentRect) - 110, NSMidY(contentRect) - 132, 220, 28);
    self.restoreButton.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin;
    self.restoreButton.hidden = YES;
    [self.view addSubview:self.restoreButton];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    __weak BOAppDelegate *weakSelf = self;
    self.view.imageDropHandler = ^(NSURL *url) {
        [weakSelf installImageAtURL:url];
    };

    [self ensureImageThenStart];

    /* What the last update did, if it did something he should know about. A
     * successful swap says nothing - the window is the message. */
    NSString *lastUpdate = BOAppUpdateTakeResultMessage();
    if (lastUpdate.length > 0) {
        BOLog(@"reporting last update result: %@", lastUpdate);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Update";
            alert.informativeText = lastUpdate;
            [alert addButtonWithTitle:@"OK"];
            [alert runModal];
        });
    }
}

/* The image is not inside this app. On a first run there is none, so the app
 * asks for one before it can boot anything: download it from the manifest, or
 * take a copy the user already has on disk. */
- (void)ensureImageThenStart {
    NSString *path = [self existingImagePath];
    if (path != nil) {
        [self startVMWithImage:path];
        return;
    }
    /* No modal here: the window stays live so a drag onto it works, which is the
     * way he will try first. */
    self.view.showsDropHint = YES;
    self.chooseImageButton.hidden = NO;
    self.statusLabel.stringValue = @"No system image yet. Drag it onto this window, or click Choose Image.";
    [self.view refresh];
}


/* The one press that undoes a bad image. The previous image is renamed back
 * into place and the record of what was installed is dropped, so the next
 * Update offers the new image again rather than believing it is installed. */
- (void)restorePreviousImage:(id)sender {
    NSError *error = nil;
    if (![BOUpdater restorePreviousImage:&error]) {
        [self showAlertWithTitle:@"Could not go back" message:error.localizedDescription];
        return;
    }
    self.restoreButton.hidden = YES;
    self.statusLabel.stringValue = @"Put the previous image back. Reopening…";
    [[[BOUpdater alloc] init] relaunch];
}

- (void)chooseImage:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    /* allowedContentTypes would need UniformTypeIdentifiers linked in; this API
     * still works on every macOS this app runs on. */
    panel.allowedFileTypes = @[@"ados"];
#pragma clang diagnostic pop
    panel.message = @"Choose the Blanket OS system image (.ados)";
    if ([panel runModal] != NSModalResponseOK) return;
    [self installImageAtURL:panel.URL];
}

/* One path for both a dropped file and a chosen one. */
- (void)installImageAtURL:(NSURL *)url {
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    if (data == nil) {
        [self showAlertWithTitle:@"Could not read that file" message:error.localizedDescription];
        return;
    }
    /* build:0 on this path is deliberate and it means "unknown", not "older
     * than everything": a file he drags in carries no build number, and the
     * updater compares the DIGEST first, so an unknown build never decides an
     * update on its own. It only becomes the deciding comparison if a manifest
     * ever names a digest for a re-cut of the same image, and then an unknown
     * installed build looks older than any number. Recorded here because the
     * next reader will otherwise assume 0 was a mistake. */
    if (![BOUpdater installImageData:data digest:nil build:0 version:@"" error:&error]) {
        [self showAlertWithTitle:@"That is not a Blanket OS image" message:error.localizedDescription];
        return;
    }
    gImageSourceLabel = @"the file you dropped";
    self.view.showsDropHint = NO;
    self.chooseImageButton.hidden = YES;
    self.statusLabel.stringValue = @"";
    [self.view refresh];
    if (self.vm != nil) {
        [self showAlertWithTitle:@"New image installed"
                         message:@"Quit Blanket OS and open it again to run the new image."];
        return;
    }
    [self startVMWithImage:[BOUpdater installedImagePath]];
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

- (void)startVMWithImage:(NSString *)path {
    [NSThread detachNewThreadSelector:@selector(vmThreadMainWithPath:) toTarget:self withObject:path];
}

- (NSString *)windowTitle {
    return @"Blanket OS";
}

- (void)buildMenu {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"About Blanket OS" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    NSMenuItem *updateItem = [[NSMenuItem alloc] initWithTitle:@"Check for Updates…" action:@selector(checkForUpdates:) keyEquivalent:@"u"];
    updateItem.target = self;
    [appMenu addItem:updateItem];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit Blanket OS" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Copy Console Log" action:@selector(copyConsole:) keyEquivalent:@"c"];
    editItem.submenu = editMenu;
    [mainMenu addItem:editItem];

    [NSApp setMainMenu:mainMenu];
}

- (void)copyConsole:(id)sender {
    (void)sender;
    NSString *text = [self.vm consoleText];
    if (text.length == 0) text = @"(the guest has printed nothing)";
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:text forType:NSPasteboardTypeString];
}

/* ---- the VM thread ---- */
- (void)vmThreadMainWithPath:(NSString *)imagePath {
    @autoreleasepool {
        NSString *path = imagePath;
        NSError *error = nil;
        BOLog(@"booting image %@", path);
        BOVM *vm = [[BOVM alloc] initWithImagePath:path error:&error];
        if (vm == nil) {
            [self showFatal:[NSString stringWithFormat:@"Blanket OS could not load its guest image.\n\n%@", error.localizedDescription]];
            return;
        }
        __block BOOL discardedPrevious = NO;
        vm.frameHandler = ^{
            [self.view refresh];
            BOOL ready = [vm guestReady];
            /* THE WAY BACK IS OFFERED ONLY WHILE THERE IS SOMETHING TO GO BACK
             * TO AND NOTHING HAS BEEN DRAWN. Once a frame exists the new image
             * works, and the old one is stale. */
            self.restoreButton.hidden = ready || ![BOUpdater hasPreviousImage];
            if (ready && !discardedPrevious) {
                discardedPrevious = YES;
                [BOUpdater discardPreviousImage];
            }
        };
        vm.stopHandler = ^(NSString *reason) {
            [self guestStoppedWithReason:reason];
        };
        if (![vm startWithError:&error]) {
            [self showFatal:[NSString stringWithFormat:@"Blanket OS could not start its virtual machine.\n\n%@", error.localizedDescription]];
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.vm = vm;
            self.view.vm = vm;
            /* NOTHING LISTENS UNTIL HE PRESSES. The listener used to go up with
             * the machine, which meant anything on this Mac could attach to the
             * OS the moment it booted without him doing anything. He starts it
             * now, once per session, and nothing about it is remembered. */
            [self refreshAgentLine];
            self.view.showsDropHint = NO;
            [self.view refresh];
            [self.window makeFirstResponder:self.view];
            self.window.title = [NSString stringWithFormat:@"%@ - %@", [self windowTitle],
                                 [vm.imageSHA256 substringToIndex:12]];
            /* Which image is actually running, and where it came from. */
            self.statusLabel.stringValue = [NSString stringWithFormat:@"image %@ %@",
                [vm.imageSHA256 substringToIndex:12],
                gImageSourceLabel ?: @"from an unrecorded source"];
            BOLog(@"running image %@ %@ (%@)", [vm.imageSHA256 substringToIndex:16],
                  gImageSourceLabel ?: @"source unknown", vm.imagePath);
        });
        [vm runUntilStopped];
        BOLog(@"vm thread finished");
    }
}

- (NSString *)existingImagePath {
    NSString *installed = [BOUpdater installedImagePath];
    if ([[NSFileManager defaultManager] fileExistsAtPath:installed]) {
        BOLog(@"using installed image at %@", installed);
        gImageSourceLabel = @"installed earlier";
        return installed;
    }
    NSString *bundled = [[NSBundle mainBundle] pathForResource:@"blanket-os" ofType:@"ados"];
    if (bundled != nil && [[NSFileManager defaultManager] fileExistsAtPath:bundled]) {
        BOLog(@"using image shipped inside the app at %@", bundled);
        gImageSourceLabel = @"shipped inside this app";
        return bundled;
    }
    BOLog(@"no system image found");
    return nil;
}

- (void)guestStoppedWithReason:(NSString *)reason {
    if (self.shuttingDown) return;
    if (self.vm != nil && ![self.vm guestReady]) {
        [self showFatal:[NSString stringWithFormat:
            @"Blanket OS stopped before it drew anything.\n\n%@\n\nThe guest printed:\n%@",
            reason, [self tailOfConsole]]];
    } else {
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Guest stopped: %@", reason];
    }
}

- (NSString *)tailOfConsole {
    NSString *text = [self.vm consoleText];
    if (text.length == 0) return @"(nothing)";
    NSArray *lines = [text componentsSeparatedByString:@"\n"];
    NSUInteger from = lines.count > 24 ? lines.count - 24 : 0;
    return [[lines subarrayWithRange:NSMakeRange(from, lines.count - from)] componentsJoinedByString:@"\n"];
}

- (void)showFatal:(NSString *)message {
    BOLog(@"fatal: %@", message);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.stringValue = @"Stopped. See the log.";
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Blanket OS stopped";
        alert.informativeText = [NSString stringWithFormat:@"%@\n\nLog: %@\nGuest console: %@",
                                 message, BOHostLogPath(), BOGuestLogPath()];
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    });
}

/* ---- update button ---- */
- (void)checkForUpdates:(id)sender {
    (void)sender;
    self.updateButton.enabled = NO;
    self.statusLabel.stringValue = @"Checking for updates…";
    /* The app first: if there is a newer build of the window itself, that is
     * what he wants, and it replaces this process. Only when there is not does
     * the image check run, which is what this button used to do alone. */
    BOAppUpdate *appUpdate = [[BOAppUpdate alloc] init];
    [appUpdate checkWithProgress:^(NSString *status) {
        self.statusLabel.stringValue = status;
    } completion:^(BOOL continueToImageCheck, NSString *message) {
        /* WHAT THE APP HALF SAID IS PART OF THE ANSWER. It used to be dropped on
         * the way to the image check, so "you're on the newest version" never
         * reached the window and a button that had answered looked like a
         * button that did nothing. Say it, let it be read, then carry on. */
        if (message.length > 0) {
            self.statusLabel.stringValue = message;
            BOLog(@"app update: %@", message);
        }
        if (continueToImageCheck) {
            if (message.length > 0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [self checkImageUpdate]; });
            } else {
                [self checkImageUpdate];
            }
            return;
        }
        self.updateButton.enabled = YES;
        self.statusLabel.stringValue = message;
        BOLog(@"app update failed: %@", message);
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Update";
        alert.informativeText = message;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    }];
}

- (void)checkImageUpdate {
    BOUpdater *updater = [[BOUpdater alloc] init];
    [updater checkForUpdatesWithProgress:^(NSString *status) {
        self.statusLabel.stringValue = status;
    } completion:^(BOOL ok, NSString *message) {
        self.updateButton.enabled = YES;
        self.statusLabel.stringValue = message;
        [self.window makeFirstResponder:self.view];
        BOLog(@"update result ok=%d: %@", (int)ok, message);
        if (!ok) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Update failed";
            alert.informativeText = message;
            [alert addButtonWithTitle:@"OK"];
            [alert runModal];
        }
    }];
}

/* ---- the agent connection ---- */
/* One press starts or ends the listener. Nothing here decides whether an agent
 * is attached: the button only owns the listener's life, and the line under it
 * is the listener's own answer. */
- (void)toggleAgentConnection:(id)sender {
    (void)sender;
    if (self.agentLink.running) {
        [self.agentLink endConnection];
        [self.agentTimer invalidate];
        self.agentTimer = nil;
    } else {
        NSString *why = nil;
        if ([self.agentLink startWithError:&why]) {
            [self startAgentTimerIfNeeded];
        } else {
            BOLog(@"agent link: the button could not start the listener: %@", why ?: @"unknown");
        }
    }
    [self refreshAgentLine];
}

- (void)startAgentTimerIfNeeded {
    if (self.agentTimer != nil) return;
    self.agentTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                       target:self
                                                     selector:@selector(agentTick:)
                                                     userInfo:nil
                                                      repeats:YES];
    self.agentTimer.tolerance = 0.2;
}

/* The status read is blocking, so it goes off the main thread and the answer
 * comes back to the label on the main one. One read in flight at a time: a
 * listener that stops answering must not queue up reads behind it. */
- (void)agentTick:(NSTimer *)timer {
    (void)timer;
    if (self.agentPolling) return;
    if (!self.agentLink.running) {
        [self.agentTimer invalidate];
        self.agentTimer = nil;
        [self refreshAgentLine];
        return;
    }
    self.agentPolling = YES;
    BOAgentLink *link = self.agentLink;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [link poll];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.agentPolling = NO;
            [self refreshAgentLine];
        });
    });
}

- (void)refreshAgentLine {
    /* ONE PRESS, ONE SESSION. There is no standing grant: when the agent that
     * attached goes away, the listener closes with it, so the next agent needs
     * him to press the button again. A connection that outlived its agent would
     * be a permission he gave once and forgot about. */
    BOAgentState st = self.agentLink.state;
    if (self.agentWasAttached && st != BOAgentStateAttached && self.agentLink.running) {
        self.agentWasAttached = NO;
        BOLog(@"agent link: the agent has gone, so the listener closes with it; "
              @"the next agent needs the button");
        [self.agentLink endConnection];
        [self.agentTimer invalidate];
        self.agentTimer = nil;
        st = self.agentLink.state;
    }
    if (st == BOAgentStateAttached) self.agentWasAttached = YES;

    NSString *sentence = [self.agentLink stateSentence];
    if (![sentence isEqualToString:self.agentLabel.stringValue]) {
        /* State changes are worth a line in the log: the label is pixels, and a
         * diagnostic that exists only as pixels cannot be read after the fact. */
        BOLog(@"agent link: %@", sentence);
        self.agentLabel.stringValue = sentence;
    }
    /* THE BUTTON FOLLOWS THE LISTENER, NEVER THE ATTACHMENT. The sentence above
     * already says what is attached; the button says what pressing it does to
     * the listener. "End the Connection" beside "Not attached. The OS has
     * stopped." argued with itself in the same bar: there is no connection to
     * end. With nothing listening the button offers to start, which is the only
     * reading that makes sense in a state that has never had a connection. */
    BOOL listening = self.agentLink.running;
    NSString *title = listening ? @"Stop listening" : @"Connect an Agent";
    if (![self.agentButton.title isEqualToString:title]) self.agentButton.title = title;
    NSString *tip = listening ? @"Stop listening for Blanket OS on this Mac"
                              : @"Let an agent on this Mac connect to Blanket OS";
    if (![self.agentButton.toolTip isEqualToString:tip]) self.agentButton.toolTip = tip;
}

/* ---- window / app lifecycle ---- */
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
    (void)app;
    return YES;
}

- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    [self shutdown];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void)note;
    [self.agentTimer invalidate];
    [self.agentLink endConnection];
    [self shutdown];
}

- (void)shutdown {
    if (self.shuttingDown) return;
    self.shuttingDown = YES;
    BOLog(@"shutting down");
    [self.vm requestStop];
}

@end

static BOAppDelegate *gDelegate = nil;

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        /* The installer is this same binary, run with a flag. It does its work
         * and exits without ever creating an application. */
        if (BOAppUpdateIsApplyMode(argc, argv)) return BOAppUpdateRunApply(argc, argv);
        /* THE FIRST THING A LAUNCH DOES. The apply process waits for this file
         * and puts the old app back if it does not appear, so it is written
         * before the window, before the VM, before anything that can be slow. */
        BOAppUpdateWriteStartMarker();
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        gDelegate = [[BOAppDelegate alloc] init];
        app.delegate = gDelegate;
        [app run];
    }
    return 0;
}
