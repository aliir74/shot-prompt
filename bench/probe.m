// Injected into an unmodified release build with DYLD_INSERT_LIBRARIES, so the
// same probe measures any commit. It drives the app the way macOS does (a file
// renamed into the capture folder, key events in the app's queue) and reads
// only AppKit windows and views. bench/run.py sends one JSON command a line on
// stdin and reads one JSON result a line from stdout.
//
// Every time comes from the main run loop's "about to sleep" point, after Core
// Animation has committed the frame, and only counts once no visible view in
// that window is left to lay out or draw: the app has drawn the state and is
// free for the next key. The display then shows it at its next refresh.
// One view is not enough: AppKit draws typed text at once, and the rest of the
// window up to a refresh later.
#import <AppKit/AppKit.h>
#import <mach/mach.h>
#import <sys/resource.h>
#import <sys/xattr.h>

static double nowMs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

#pragma mark Reading the app's windows (main thread)

typedef BOOL (^Condition)(void);

static BOOL isPrompt(NSWindow *w) {
    return w.isVisible && w.alphaValue > 0 && [NSStringFromClass(w.class) hasSuffix:@"PromptPanel"];
}

// Behind the lock screen no app gets the keys, so there a shown window counts. run.py records which it was.
static BOOL screenLocked(void) {
    return [CFBridgingRelease(CGSessionCopyCurrentDictionary())[@"CGSSessionScreenIsLocked"] boolValue];
}
static BOOL locked;
static BOOL hasKeys(NSWindow *w) { return w && (w.isKeyWindow || locked); }
// AppKit raises the window's own viewsNeedDisplay again while it draws, so each view is asked.
static BOOL settled(NSView *v) {
    if (v.isHidden) return YES;
    if (v.needsDisplay || v.needsLayout) return NO;
    for (NSView *s in v.subviews) if (!settled(s)) return NO;
    return YES;
}
// No visible view in the window is left to lay out or draw.
static BOOL drawn(NSWindow *w) { return w && settled(w.contentView); }

// The screenshot shows in `v`: the app gives it, as an NSImage, to a layer or an
// image view. Symbols are images too, but small.
static BOOL showsPicture(NSView *v) {
    if (v.isHidden) return NO;
    NSImage *image = [v isKindOfClass:NSImageView.class] ? ((NSImageView *)v).image : v.layer.contents;
    if ([image isKindOfClass:NSImage.class] && image.size.width > 60) return YES;
    for (NSView *s in v.subviews) if (showsPicture(s)) return YES;
    return NO;
}

static NSWindow *iconWindow(void) {
    for (NSWindow *w in NSApp.windows) if (isPrompt(w) && NSWidth(w.frame) < 100) return w;
    return nil;
}

static void collect(NSView *v, Class c, NSMutableArray *into) {
    if (v.isHidden) return;
    if ([v isKindOfClass:c]) [into addObject:v];
    for (NSView *s in v.subviews) collect(s, c, into);
}

static NSArray *views(NSWindow *w, Class c) {
    NSMutableArray *found = [NSMutableArray array];
    if (w.contentView) collect(w.contentView, c, found);
    return found;
}

static NSWindow *popupWindow(void) {
    for (NSWindow *w in NSApp.windows)
        if (isPrompt(w) && NSWidth(w.frame) > 100 && views(w, NSTableView.class).count) return w;
    return nil;
}

static NSWindow *panelWindow(void) {
    NSWindow *popup = popupWindow();
    for (NSWindow *w in NSApp.windows) if (isPrompt(w) && NSWidth(w.frame) > 100 && w != popup) return w;
    return nil;
}

// The prompt, once it can be typed in: its panel shows, has the keys, and the text view is editable.
static NSTextView *composer(void) {
    NSWindow *w = panelWindow();
    if (!hasKeys(w) || ![w.firstResponder isKindOfClass:NSTextView.class]) return nil;
    NSTextView *t = (NSTextView *)w.firstResponder;
    return t.isEditable && !t.isFieldEditor ? t : nil;
}

static NSString *rowTitle(NSTableView *t, NSInteger row, BOOL make) {
    if (row < 0 || row >= t.numberOfRows) return nil;
    NSTableCellView *cell = [t viewAtColumn:0 row:row makeIfNecessary:make];
    return [cell isKindOfClass:NSTableCellView.class] ? cell.textField.stringValue : nil;
}

static NSTableView *popupTable(void) { return views(popupWindow(), NSTableView.class).firstObject; }

static BOOL popupTakesKeys(void) {
    NSWindow *w = popupWindow();
    return hasKeys(w) && [w.firstResponder isKindOfClass:NSTextView.class];
}

static Condition condition(NSString *name, NSString *arg) {
    if ([name isEqual:@"icon"]) return ^BOOL { return hasKeys(iconWindow()) && drawn(iconWindow()); };
    if ([name isEqual:@"iconPicture"]) return ^BOOL { return showsPicture(iconWindow().contentView) && drawn(iconWindow()); };
    if ([name isEqual:@"panelPicture"]) return ^BOOL { return showsPicture(panelWindow().contentView) && drawn(panelWindow()); };
    if ([name isEqual:@"composer"]) return ^BOOL { return [composer().string isEqual:arg] && drawn(panelWindow()); };
    // The picker can be used: it has the keys and its rows are drawn.
    if ([name isEqual:@"popup"]) return ^BOOL {
        return popupTakesKeys() && rowTitle(popupTable(), 1, NO) != nil && drawn(popupWindow());
    };
    // The wanted destination is drawn and selected, so Return picks it.
    if ([name isEqual:@"selected"]) return ^BOOL {
        NSTableView *t = popupTable();
        return [rowTitle(t, t.selectedRow, NO) isEqual:arg] && drawn(popupWindow());
    };
    // The wanted destination is drawn, on whichever row.
    if ([name isEqual:@"row"]) return ^BOOL {
        NSTableView *t = popupTable();
        for (NSInteger i = 0; i < t.numberOfRows; i++) if ([rowTitle(t, i, NO) isEqual:arg]) return drawn(popupWindow());
        return NO;
    };
    // A label or a button's title in the panel holds this text.
    if ([name isEqual:@"label"]) return ^BOOL {
        for (NSTextField *l in views(panelWindow(), NSTextField.class)) if ([l.stringValue containsString:arg]) return drawn(panelWindow());
        for (NSButton *b in views(panelWindow(), NSButton.class)) if ([b.title containsString:arg]) return drawn(panelWindow());
        return NO;
    };
    if ([name isEqual:@"closed"]) return ^BOOL {
        for (NSWindow *w in NSApp.windows) if (isPrompt(w)) return NO;
        return YES;
    };
    return ^BOOL { return NO; };
}

#pragma mark Waiting for drawn states

static NSArray<Condition> *waiting;
static NSMutableArray<NSNumber *> *metAt;
static double busySince, longestBusy;
static dispatch_semaphore_t met;

static void observe(CFRunLoopObserverRef o, CFRunLoopActivity activity, void *info) {
    double t = nowMs();
    if (activity == kCFRunLoopAfterWaiting) { busySince = t; return; }
    if (busySince > 0) longestBusy = MAX(longestBusy, t - busySince);
    busySince = 0;
    if (!waiting) return;
    BOOL all = YES;
    for (NSUInteger i = 0; i < waiting.count; i++) {
        if (metAt[i].doubleValue == 0 && waiting[i]()) metAt[i] = @(t);
        all = all && metAt[i].doubleValue > 0;
    }
    if (all) { waiting = nil; dispatch_semaphore_signal(met); }
}

static void onMain(dispatch_block_t block) { dispatch_sync(dispatch_get_main_queue(), block); }

// Runs `start` (it returns the moment the user acted) and waits until every
// state in `until`, a list of [name, argument], has been drawn. "ms" has one time for each.
static NSDictionary *measure(NSArray *until, double timeout, double (^start)(void)) {
    met = dispatch_semaphore_create(0);
    onMain(^{ longestBusy = 0; locked = screenLocked(); });
    double t0 = start();
    onMain(^{
        NSMutableArray *conditions = [NSMutableArray array];
        metAt = [NSMutableArray array];
        for (NSArray *u in until) { [conditions addObject:condition(u[0], u[1])]; [metAt addObject:@0]; }
        waiting = conditions;
    });
    long late = dispatch_semaphore_wait(met, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_MSEC)));
    __block double stall;
    NSMutableArray *times = [NSMutableArray array];
    onMain(^{
        waiting = nil;
        stall = longestBusy;
        for (NSNumber *t in metAt) [times addObject:t.doubleValue > 0 ? @(t.doubleValue - t0) : (id)NSNull.null];
    });
    NSMutableDictionary *out = [@{ @"t0": @(t0), @"ms": times, @"stall": @(stall) } mutableCopy];
    if (late) out[@"timeout"] = until;
    return out;
}

#pragma mark Acting like the user

static void post(NSString *text, unsigned short code, NSEventModifierFlags flags) {
    NSWindow *w = NSApp.keyWindow ?: popupWindow() ?: panelWindow() ?: iconWindow();
    [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags
                                     timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber
                                       context:nil characters:text charactersIgnoringModifiers:text
                                     isARepeat:NO keyCode:code] atStart:NO];
}

// Writes the picture under a hidden name, tags it as macOS does, and renames
// it into place, which is when it becomes a screenshot.
static double capture(NSString *source, NSString *target, NSArray *rect) {
    NSString *hidden = [[target stringByDeletingLastPathComponent]
        stringByAppendingPathComponent:[@"." stringByAppendingString:target.lastPathComponent]];
    [[NSData dataWithContentsOfFile:source] writeToFile:hidden atomically:NO];
    NSData *yes = [NSPropertyListSerialization dataWithPropertyList:@YES format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    setxattr(hidden.fileSystemRepresentation, "com.apple.metadata:kMDItemIsScreenCapture", yes.bytes, yes.length, 0, 0);
    NSData *place = [NSPropertyListSerialization dataWithPropertyList:rect format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    setxattr(hidden.fileSystemRepresentation, "com.apple.metadata:kMDItemScreenCaptureGlobalRect", place.bytes, place.length, 0, 0);
    double t0 = nowMs();
    rename(hidden.fileSystemRepresentation, target.fileSystemRepresentation);
    return t0;
}

static NSDictionary *usage(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count);
    struct rusage r;
    getrusage(RUSAGE_SELF, &r);
    double cpu = (r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000.0 + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1000.0;
    return @{ @"footprintMB": @(round(vm.phys_footprint / 104857.6) / 10), @"cpuMs": @(round(cpu)),
              @"screenLocked": @(screenLocked()) };
}

// Every view on a line: its kind, place and words. Two builds that look alike give the same lines.
static void describe(NSView *v, NSString *indent, NSMutableArray *lines) {
    NSMutableString *line = [NSMutableString stringWithFormat:@"%@%@ %@", indent,
                             [NSStringFromClass(v.class) componentsSeparatedByString:@"."].lastObject, NSStringFromRect(v.frame)];
    if (v.isHidden) [line appendString:@" hidden"];
    if (v.toolTip.length) [line appendFormat:@" tip=%@", v.toolTip];
    if ([v isKindOfClass:NSButton.class]) [line appendFormat:@" title=%@ enabled=%d", ((NSButton *)v).title, ((NSButton *)v).isEnabled];
    else if ([v isKindOfClass:NSTextField.class]) [line appendFormat:@" text=%@", ((NSTextField *)v).stringValue];
    if ([v isKindOfClass:NSImageView.class] && ((NSImageView *)v).image)
        [line appendFormat:@" image=%@", NSStringFromSize(((NSImageView *)v).image.size)];
    [lines addObject:line];
    if (v.isHidden || [v isKindOfClass:NSTableView.class]) return;
    for (NSView *s in v.subviews) describe(s, [indent stringByAppendingString:@"  "], lines);
}

// What the app shows now: for checks that both builds end in the same state.
static NSDictionary *state(void) {
    NSMutableDictionary *s = [NSMutableDictionary dictionary];
    NSWindow *panel = panelWindow();
    s[@"icon"] = @(iconWindow() != nil);
    if (composer()) s[@"text"] = composer().string;
    NSMutableArray *labels = [NSMutableArray array];
    for (NSTextField *l in views(panel, NSTextField.class)) [labels addObject:l.stringValue];
    for (NSButton *b in views(panel, NSButton.class)) if (b.title.length) [labels addObject:b.title];
    s[@"labels"] = labels;
    if (panel) {
        s[@"panel"] = NSStringFromRect(panel.frame);
        NSMutableArray *lines = [NSMutableArray array];
        describe(panel.contentView, @"", lines);
        s[@"views"] = lines;
    }
    NSTableView *t = popupTable();
    if (t) {
        NSMutableArray *rows = [NSMutableArray array];
        for (NSInteger i = 0; i < t.numberOfRows; i++) {
            NSTableCellView *cell = [t viewAtColumn:0 row:i makeIfNecessary:YES];
            NSMutableArray *text = [NSMutableArray array];
            for (NSTextField *f in cell.subviews)
                if ([f isKindOfClass:NSTextField.class] && !f.isHidden && f.stringValue.length) [text addObject:f.stringValue];
            [rows addObject:[text componentsJoinedByString:@" | "]];
        }
        s[@"rows"] = rows;
        s[@"selected"] = @(t.selectedRow);
        for (NSTextField *f in views(popupWindow(), NSTextField.class)) if (f.isEditable) s[@"search"] = f.stringValue;
        s[@"popup"] = NSStringFromRect(popupWindow().frame);
    }
    return s;
}

static void hideCarets(NSView *v, BOOL hide) {
    if ([NSStringFromClass(v.class) containsString:@"InsertionIndicator"]) v.layer.opacity = hide ? 0 : 1;
    for (NSView *s in v.subviews) hideCarets(s, hide);
}

// Draws the app's own windows into PNG files, at 2x: colours and symbols too,
// and no part of the screen, so it works behind the lock screen. Blurred
// backgrounds stay empty, and the blinking caret is left out.
static NSDictionary *shoot(NSString *folder) {
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    NSDictionary *windows = @{ @"icon": iconWindow() ?: NSNull.null, @"panel": panelWindow() ?: NSNull.null,
                               @"picker": popupWindow() ?: NSNull.null };
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    for (NSString *name in windows) {
        if (windows[name] == NSNull.null) continue;
        NSView *view = ((NSWindow *)windows[name]).contentView;
        CALayer *layer = view.layer;
        CGSize size = layer.bounds.size;
        CGContextRef c = CGBitmapContextCreate(NULL, size.width * 2, size.height * 2, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGContextScaleCTM(c, 2, 2);
        hideCarets(view, YES);
        [layer renderInContext:c];
        hideCarets(view, NO);
        CGImageRef image = CGBitmapContextCreateImage(c);
        files[name] = [folder stringByAppendingPathComponent:[name stringByAppendingString:@".png"]];
        [[[[NSBitmapImageRep alloc] initWithCGImage:image] representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
            writeToFile:files[name] atomically:NO];
        CGImageRelease(image);
        CGContextRelease(c);
    }
    CGColorSpaceRelease(space);
    return files;
}

static NSDictionary *run(NSDictionary *c) {
    NSString *cmd = c[@"cmd"];
    NSArray *until = c[@"until"];
    double timeout = 30000;  // long enough for the slowest step seen: a pick among 2,000 open threads
    if ([cmd isEqual:@"capture"])
        return measure(until, timeout, ^{ return capture(c[@"source"], c[@"target"], c[@"rect"]); });
    if ([cmd isEqual:@"key"])
        return measure(until, timeout, ^{
            __block double t0;
            onMain(^{ t0 = nowMs(); post(c[@"text"], [c[@"code"] unsignedShortValue], [c[@"flags"] unsignedIntegerValue]); });
            return t0;
        });
    // Types at a steady pace and times from the last key: what you wait after you stop typing.
    // With "then", that key follows the last one at once.
    if ([cmd isEqual:@"type"])
        return measure(until, timeout, ^{
            __block double t0 = 0;
            NSString *text = c[@"text"];
            for (NSUInteger i = 0; i < text.length; i++) {
                if (i) usleep([c[@"gap"] unsignedIntValue] * 1000);
                onMain(^{ t0 = nowMs(); post([text substringWithRange:NSMakeRange(i, 1)], 0, 0); });
            }
            if (c[@"then"]) onMain(^{ post(c[@"then"][0], [c[@"then"][1] unsignedShortValue], 0); });
            return t0;
        });
    if ([cmd isEqual:@"wait"]) return measure(until, timeout, ^{ return nowMs(); });
    __block NSDictionary *out = @{ @"error": @"unknown command" };
    if ([cmd isEqual:@"state"]) onMain(^{ out = state(); });
    if ([cmd isEqual:@"shoot"]) onMain(^{ out = shoot(c[@"folder"]); });
    // An empty name follows the system again.
    if ([cmd isEqual:@"appearance"]) onMain(^{ NSApp.appearance = [NSAppearance appearanceNamed:c[@"name"]]; out = @{}; });
    if ([cmd isEqual:@"usage"]) out = usage();
    return out;
}

static void serve(void) {
    char *line = NULL;
    size_t size = 0;
    ssize_t n;
    while ((n = getline(&line, &size, stdin)) > 0) @autoreleasepool {
        NSDictionary *c = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:n] options:0 error:nil];
        NSData *out = [NSJSONSerialization dataWithJSONObject:c ? run(c) : @{ @"error": @"bad command" }
                                                      options:NSJSONWritingSortedKeys error:nil];
        fwrite(out.bytes, 1, out.length, stdout);
        fputc('\n', stdout);
        fflush(stdout);
    }
    exit(0);  // run.py closed the pipe
}

__attribute__((constructor)) static void start(void) {
    // Only the app: a child process inherits the environment too.
    unsetenv("DYLD_INSERT_LIBRARIES");
    CFRunLoopObserverRef o = CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting, true,
                                                     3000000, observe, NULL);  // Core Animation commits at 2000000
    CFRunLoopAddObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSThread detachNewThreadWithBlock:^{ serve(); }];
    });
}
