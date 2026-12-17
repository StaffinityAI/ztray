#import <AppKit/AppKit.h>
#include <stdbool.h>
#include <stdatomic.h>

static NSStatusItem *ztray_tray_status_item = nil;
static NSMenu *ztray_tray_menu = nil;
static NSMenu *ztray_tray_pending_menu = nil;
/* Open submenus while a menu update is being built; the innermost is last. */
static NSMutableArray<NSMenu *> *ztray_tray_submenu_stack = nil;
static id ztray_tray_menu_target = nil;
static atomic_int ztray_tray_pending_action_id = -1;
/* 1 while a wake event is queued, so repeated ztray.wake() calls post one event. */
static atomic_int ztray_wake_pending = 0;

/* NSEventTypeApplicationDefined subtype of the event posted by ZTrayMacOSWake. */
static const short ZTrayWakeEventSubtype = 0x5A54;

enum {
    // Bit 0: Zig `Modifier.primary` → Command on macOS.
    ZTrayTrayModifierCommand = 1u << 0,
    ZTrayTrayModifierShift = 1u << 1,
    ZTrayTrayModifierOption = 1u << 2,
    ZTrayTrayModifierControl = 1u << 3,
    ZTrayTrayModifierSuper = 1u << 4,
};

@interface ZTrayTrayMenuTarget : NSObject
- (void)performZTrayTrayAction:(id)sender;
@end

@implementation ZTrayTrayMenuTarget
- (void)performZTrayTrayAction:(id)sender {
    NSInteger tag = [sender respondsToSelector:@selector(tag)] ? [sender tag] : -1;
    (void)[sender isKindOfClass:[NSMenuItem class]];
    atomic_store(&ztray_tray_pending_action_id, (int)tag);
}
@end

static NSString *ztrayTrayString(const char *value) {
    if (value == NULL) return @"";
    return [NSString stringWithUTF8String:value] ?: @"";
}

static NSEventModifierFlags ztrayTrayModifierFlags(unsigned int modifiers) {
    NSEventModifierFlags flags = 0;
    if ((modifiers & ZTrayTrayModifierCommand) != 0) flags |= NSEventModifierFlagCommand;
    if ((modifiers & ZTrayTrayModifierSuper) != 0) flags |= NSEventModifierFlagCommand;
    if ((modifiers & ZTrayTrayModifierShift) != 0) flags |= NSEventModifierFlagShift;
    if ((modifiers & ZTrayTrayModifierOption) != 0) flags |= NSEventModifierFlagOption;
    if ((modifiers & ZTrayTrayModifierControl) != 0) flags |= NSEventModifierFlagControl;
    return flags;
}

/* nil when neither source yields an image. */
static NSImage *ztrayTrayLoadImage(const char *icon_path_utf8_or_null, const unsigned char *png_bytes, size_t png_len, bool template_image) {
    NSImage *img = nil;
    if (png_len > 0 && png_bytes != NULL) {
        img = [[NSImage alloc] initWithData:[NSData dataWithBytes:png_bytes length:png_len]];
    } else if (icon_path_utf8_or_null != NULL && icon_path_utf8_or_null[0] != '\0') {
        img = [[NSImage alloc] initWithContentsOfFile:[NSString stringWithUTF8String:icon_path_utf8_or_null]];
    }
    if (img == nil) return nil;
    img.size = NSMakeSize(18, 18);
    img.template = template_image ? YES : NO;
    return img;
}

bool ZTrayMacOSTrayInstall(const char *tooltip, const char *icon_path_utf8_or_null, const unsigned char *png_bytes, size_t png_len, bool template_image) {
    if (ztray_tray_status_item != nil) return false;

    if (ztray_tray_menu_target == nil) {
        ztray_tray_menu_target = [[ZTrayTrayMenuTarget alloc] init];
        if (ztray_tray_menu_target == nil) return false;
    }

    NSStatusBar *bar = [NSStatusBar systemStatusBar];
    ztray_tray_status_item = [bar statusItemWithLength:NSSquareStatusItemLength];
    if (ztray_tray_status_item == nil) return false;

    ztray_tray_menu = [[NSMenu alloc] initWithTitle:@"Tray"];
    if (ztray_tray_menu == nil) {
        [[NSStatusBar systemStatusBar] removeStatusItem:ztray_tray_status_item];
        ztray_tray_status_item = nil;
        return false;
    }

    ztray_tray_status_item.menu = ztray_tray_menu;
    ztray_tray_status_item.button.toolTip = ztrayTrayString(tooltip);

    ztray_tray_status_item.button.image = ztrayTrayLoadImage(icon_path_utf8_or_null, png_bytes, png_len, template_image);
    if (ztray_tray_status_item.button.image == nil) {
        ztray_tray_status_item.button.title = @"●";
    }

    return true;
}

/* Replaces the status item image. Without a decodable image the previous one stays and this returns false. */
bool ZTrayMacOSTraySetIcon(const char *icon_path_utf8_or_null, const unsigned char *png_bytes, size_t png_len, bool template_image) {
    if (ztray_tray_status_item == nil) return false;
    NSImage *img = ztrayTrayLoadImage(icon_path_utf8_or_null, png_bytes, png_len, template_image);
    if (img == nil) return false;
    ztray_tray_status_item.button.title = @"";
    ztray_tray_status_item.button.image = img;
    return true;
}

bool ZTrayMacOSTraySetTooltip(const char *tooltip) {
    if (ztray_tray_status_item == nil) return false;
    ztray_tray_status_item.button.toolTip = ztrayTrayString(tooltip);
    return true;
}

/* Menus built by ztray carry explicit enabled states, so AppKit must not recompute them. */
static NSMenu *ztrayTrayNewMenu(NSString *title) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    menu.autoenablesItems = NO;
    return menu;
}

static NSMenu *ztrayTrayCurrentMenu(void) {
    if (ztray_tray_submenu_stack.count > 0) return ztray_tray_submenu_stack.lastObject;
    return ztray_tray_pending_menu;
}

bool ZTrayMacOSTrayBeginMenuUpdate(void) {
    if (ztray_tray_menu == nil || ztray_tray_pending_menu != nil) return false;
    ztray_tray_pending_menu = ztrayTrayNewMenu(ztray_tray_menu.title ?: @"Tray");
    ztray_tray_submenu_stack = [NSMutableArray array];
    return ztray_tray_pending_menu != nil && ztray_tray_submenu_stack != nil;
}

/* Adds a submenu item to the current menu and makes its menu current until ZTrayMacOSTrayEndSubmenu. */
bool ZTrayMacOSTrayBeginSubmenu(const char *title, bool enabled) {
    NSMenu *parent = ztrayTrayCurrentMenu();
    if (parent == nil) return false;
    NSString *t = ztrayTrayString(title);
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:t action:nil keyEquivalent:@""];
    NSMenu *submenu = ztrayTrayNewMenu(t);
    if (item == nil || submenu == nil) return false;
    item.enabled = enabled ? YES : NO;
    item.submenu = submenu;
    [parent addItem:item];
    [ztray_tray_submenu_stack addObject:submenu];
    return true;
}

bool ZTrayMacOSTrayEndSubmenu(void) {
    if (ztray_tray_submenu_stack.count == 0) return false;
    [ztray_tray_submenu_stack removeLastObject];
    return true;
}

bool ZTrayMacOSTrayCommitMenuUpdate(void) {
    if (ztray_tray_status_item == nil || ztray_tray_pending_menu == nil || ztray_tray_submenu_stack.count != 0) return false;
    ztray_tray_submenu_stack = nil;
    ztray_tray_menu = ztray_tray_pending_menu;
    ztray_tray_pending_menu = nil;
    ztray_tray_status_item.menu = ztray_tray_menu;
    return true;
}

void ZTrayMacOSTrayCancelMenuUpdate(void) {
    ztray_tray_pending_menu = nil;
    ztray_tray_submenu_stack = nil;
}

bool ZTrayMacOSTrayAddItem(const char *title, int action_id, const char *key, unsigned int modifiers, bool enabled, bool checked) {
    NSMenu *menu = ztrayTrayCurrentMenu();
    if (menu == nil) return false;

    NSMenuItem *item = [menu addItemWithTitle:ztrayTrayString(title) action:@selector(performZTrayTrayAction:) keyEquivalent:ztrayTrayString(key)];
    if (item == nil) return false;

    item.target = ztray_tray_menu_target;
    item.tag = action_id;
    item.enabled = enabled ? YES : NO;
    item.keyEquivalentModifierMask = ztrayTrayModifierFlags(modifiers);
    item.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    return true;
}

bool ZTrayMacOSTrayAddSeparator(void) {
    NSMenu *menu = ztrayTrayCurrentMenu();
    if (menu == nil) return false;
    [menu addItem:NSMenuItem.separatorItem];
    return true;
}

int ZTrayMacOSTrayPollAction(void) {
    return atomic_exchange(&ztray_tray_pending_action_id, -1);
}

void ZTrayMacOSTrayShutdown(void) {
    if (ztray_tray_status_item != nil) {
        ztray_tray_status_item.menu = nil;
        [[NSStatusBar systemStatusBar] removeStatusItem:ztray_tray_status_item];
        ztray_tray_status_item = nil;
    }
    ztray_tray_menu = nil;
    ztray_tray_pending_menu = nil;
    ztray_tray_submenu_stack = nil;
    ztray_tray_menu_target = nil;
    atomic_store(&ztray_tray_pending_action_id, -1);
}

static bool ztrayIsWakeEvent(NSEvent *ev) {
    return ev.type == NSEventTypeApplicationDefined && ev.subtype == ZTrayWakeEventSubtype;
}

/* Waits until `until` for the first event, then handles it and every event already queued. */
static void ztrayRunEventsUntil(NSDate *until) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        NSEvent *ev = [app nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        while (ev != nil) {
            if (ztrayIsWakeEvent(ev))
                atomic_store(&ztray_wake_pending, 0);
            else
                [app sendEvent:ev];
            ev = [app nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES];
        }
        [app updateWindows];
    }
}

void ZTrayMacOSPumpEventsTimeoutMs(unsigned ms) {
    ztrayRunEventsUntil([NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)ms / 1000.0]);
}

/* Negative timeout waits without limit. */
void ZTrayMacOSWaitEvents(long long timeout_ms) {
    ztrayRunEventsUntil(timeout_ms < 0 ? NSDate.distantFuture : [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)timeout_ms / 1000.0]);
}

/* Callable from any thread. Without an NSApplication there is no loop to wake. */
void ZTrayMacOSWake(void) {
    NSApplication *app = NSApp;
    if (app == nil) return;
    if (atomic_exchange(&ztray_wake_pending, 1) != 0) return;
    @autoreleasepool {
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:ZTrayWakeEventSubtype
                                            data1:0
                                            data2:0];
        if (ev == nil) {
            atomic_store(&ztray_wake_pending, 0);
            return;
        }
        [app postEvent:ev atStart:NO];
    }
}
