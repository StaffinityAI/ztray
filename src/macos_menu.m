#import <AppKit/AppKit.h>
#include <stdbool.h>
#include <stdatomic.h>

static bool ztray_menu_bar_set_up = false;
static atomic_int ztray_pending_action_id = -1;
static NSMenu *ztray_pending_main_menu = nil;
static NSMenu *ztray_pending_menu = nil;
/* Open submenus of ztray_pending_menu; the innermost is last. */
static NSMutableArray<NSMenu *> *ztray_submenu_stack = nil;
static id ztray_menu_target = nil;

enum {
    // Bit 0: Zig `Modifier.primary` → Command on macOS.
    ZTrayModifierCommand = 1u << 0,
    ZTrayModifierShift = 1u << 1,
    ZTrayModifierOption = 1u << 2,
    ZTrayModifierControl = 1u << 3,
    // Bit 4: Zig `Modifier.super` (GUI / ⊞). No separate AppKit flag; same physical ⌘ chord for menu key equivalents.
    ZTrayModifierSuper = 1u << 4,
};

@interface ZTrayMenuTarget : NSObject
- (void)performZTrayAction:(id)sender;
@end

@implementation ZTrayMenuTarget
- (void)performZTrayAction:(id)sender {
    NSInteger tag = [sender respondsToSelector:@selector(tag)] ? [sender tag] : -1;
    atomic_store(&ztray_pending_action_id, (int)tag);
}
@end

static NSString *ztrayString(const char *value) {
    if (value == NULL) return @"";
    return [NSString stringWithUTF8String:value] ?: @"";
}

static NSEventModifierFlags ztrayModifierFlags(unsigned int modifiers) {
    NSEventModifierFlags flags = 0;
    if ((modifiers & ZTrayModifierCommand) != 0) flags |= NSEventModifierFlagCommand;
    if ((modifiers & ZTrayModifierSuper) != 0) flags |= NSEventModifierFlagCommand;
    if ((modifiers & ZTrayModifierShift) != 0) flags |= NSEventModifierFlagShift;
    if ((modifiers & ZTrayModifierOption) != 0) flags |= NSEventModifierFlagOption;
    if ((modifiers & ZTrayModifierControl) != 0) flags |= NSEventModifierFlagControl;
    return flags;
}

static NSMenu *ztrayEnsureMainMenu(NSApplication *app) {
    NSMenu *mainMenu = app.mainMenu;
    if (mainMenu != nil) return mainMenu;

    mainMenu = [[NSMenu alloc] initWithTitle:@""];
    if (mainMenu == nil) return nil;

    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    if (appItem == nil) return nil;
    [mainMenu addItem:appItem];

    NSString *appName = NSProcessInfo.processInfo.processName ?: @"Application";
    NSMenu *appSubmenu = [[NSMenu alloc] initWithTitle:appName];
    if (appSubmenu == nil) return nil;

    [appSubmenu addItemWithTitle:[@"About " stringByAppendingString:appName] action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appSubmenu addItem:NSMenuItem.separatorItem];
    [appSubmenu addItemWithTitle:[@"Hide " stringByAppendingString:appName] action:@selector(hide:) keyEquivalent:@"h"];

    NSMenuItem *hideOthers = [appSubmenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;

    [appSubmenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appSubmenu addItem:NSMenuItem.separatorItem];
    [appSubmenu addItemWithTitle:[@"Quit " stringByAppendingString:appName] action:@selector(terminate:) keyEquivalent:@"q"];

    appItem.submenu = appSubmenu;
    app.mainMenu = mainMenu;
    return mainMenu;
}

static void ztrayAddWindowMenu(NSMenu *mainMenu) {
    if (mainMenu == nil || [mainMenu itemWithTitle:@"Window"] != nil) return;

    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    if (windowMenu == nil) return;

    [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [windowMenu addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];

    NSMenuItem *windowItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:nil keyEquivalent:@""];
    if (windowItem == nil) return;
    windowItem.submenu = windowMenu;
    [mainMenu addItem:windowItem];
}

bool ZTrayMacOSBeginMainMenu(void) {
    if (ztray_menu_bar_set_up) return false;

    NSApplication *app = NSApplication.sharedApplication;
    NSMenu *mainMenu = ztrayEnsureMainMenu(app);
    if (mainMenu == nil) return false;

    if (ztray_menu_target == nil) {
        ztray_menu_target = [[ZTrayMenuTarget alloc] init];
        if (ztray_menu_target == nil) return false;
    }

    ztray_pending_main_menu = mainMenu;
    ztray_pending_menu = nil;
    return true;
}

/* Menus built by zmenu carry explicit enabled states, so AppKit must not recompute them. */
static NSMenu *ztrayNewMenu(NSString *title) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    menu.autoenablesItems = NO;
    return menu;
}

static NSMenu *ztrayCurrentMenu(void) {
    if (ztray_submenu_stack.count > 0) return ztray_submenu_stack.lastObject;
    return ztray_pending_menu;
}

bool ZTrayMacOSBeginMenu(const char *title) {
    if (ztray_pending_main_menu == nil || ztray_pending_menu != nil) return false;
    ztray_pending_menu = ztrayNewMenu(ztrayString(title));
    ztray_submenu_stack = [NSMutableArray array];
    return ztray_pending_menu != nil && ztray_submenu_stack != nil;
}

bool ZTrayMacOSBeginSubmenu(const char *title, bool enabled) {
    NSMenu *parent = ztrayCurrentMenu();
    if (parent == nil) return false;
    NSString *t = ztrayString(title);
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:t action:nil keyEquivalent:@""];
    NSMenu *submenu = ztrayNewMenu(t);
    if (item == nil || submenu == nil) return false;
    item.enabled = enabled ? YES : NO;
    item.submenu = submenu;
    [parent addItem:item];
    [ztray_submenu_stack addObject:submenu];
    return true;
}

bool ZTrayMacOSEndSubmenu(void) {
    if (ztray_submenu_stack.count == 0) return false;
    [ztray_submenu_stack removeLastObject];
    return true;
}

bool ZTrayMacOSAddItem(const char *title, int action_id, const char *key, unsigned int modifiers, bool enabled, bool checked) {
    NSMenu *menu = ztrayCurrentMenu();
    if (menu == nil) return false;

    NSMenuItem *item = [menu addItemWithTitle:ztrayString(title) action:@selector(performZTrayAction:) keyEquivalent:ztrayString(key)];
    if (item == nil) return false;

    item.target = ztray_menu_target;
    item.tag = action_id;
    item.enabled = enabled ? YES : NO;
    item.keyEquivalentModifierMask = ztrayModifierFlags(modifiers);
    item.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    return true;
}

bool ZTrayMacOSAddSeparator(void) {
    NSMenu *menu = ztrayCurrentMenu();
    if (menu == nil) return false;
    [menu addItem:NSMenuItem.separatorItem];
    return true;
}

bool ZTrayMacOSEndMenu(void) {
    if (ztray_pending_main_menu == nil || ztray_pending_menu == nil || ztray_submenu_stack.count != 0) return false;
    ztray_submenu_stack = nil;

    NSMenuItem *menuItem = [[NSMenuItem alloc] initWithTitle:ztray_pending_menu.title action:nil keyEquivalent:@""];
    if (menuItem == nil) return false;

    menuItem.submenu = ztray_pending_menu;
    NSUInteger index = MAX((NSUInteger)1, (NSUInteger)ztray_pending_main_menu.numberOfItems);
    NSMenuItem *windowItem = [ztray_pending_main_menu itemWithTitle:@"Window"];
    if (windowItem != nil) index = [ztray_pending_main_menu indexOfItem:windowItem];
    [ztray_pending_main_menu insertItem:menuItem atIndex:index];

    ztray_pending_menu = nil;
    return true;
}

bool ZTrayMacOSEndMainMenu(void) {
    if (ztray_pending_main_menu == nil || ztray_pending_menu != nil) return false;
    ztrayAddWindowMenu(ztray_pending_main_menu);
    ztray_pending_main_menu = nil;
    ztray_menu_bar_set_up = true;
    return true;
}

int ZTrayMacOSPollAction(void) {
    return atomic_exchange(&ztray_pending_action_id, -1);
}
