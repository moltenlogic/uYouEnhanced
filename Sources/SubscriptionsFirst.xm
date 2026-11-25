// SubscriptionsFirst.xm
//
// Keep the app on Subscriptions: no Home or Shorts tab in the bottom bar, Subscriptions first,
// and selected at launch, so there is no screen of recommendations to land on.
//
// In November 2026 YouTube switched some accounts (server side, same 21.41.5 binary) to a "modern
// IA" layout: an icon-only floating bottom bar built from YTIPivotBarIconOnlyItemRenderer items,
// Subscriptions removed from the bar (hot config iosRemoveSubsFromMinimalPivotBar,
// removeSubsFromDefaultGuide) and moved into a Home / Subs / Music / Live tab strip inside Home.
// The older Hide Home tab code only looks at pivotBarItemRenderer items, so it stopped matching.
// This handles both item kinds, adds a Subscriptions item when the server leaves it out, and
// turns the remove-Subs flags off so the server's own Subscriptions item comes back if it can.

#import "uYouPlus.h"
#import "UYTLog.h"
#import <objc/runtime.h>

@interface YTPivotBarViewController : UIViewController
@property (nonatomic, copy) NSString *selectedPivotIdentifier;
@property (nonatomic, strong) YTIPivotBarRenderer *renderer;
- (void)selectItemWithPivotIdentifier:(NSString *)pivotIdentifier;
- (void)resetViewControllersCache;
@end

static NSString *const kUYTSubsId = @"FEsubscriptions";
static NSString *const kUYTHomeId = @"FEwhat_to_watch";
static NSString *const kUYTShortsId = @"FEshorts";

static BOOL UYTSubsFirst(void) {
    return IS_ENABLED(kSubscriptionsFirst);
}

static NSString *UYTPivotId(YTIPivotBarSupportedRenderers *item) {
    NSString *pid = item.pivotBarItemRenderer.pivotIdentifier;
    if (pid.length) return pid;
    return item.pivotBarIconOnlyItemRenderer.pivotIdentifier ?: @"";
}

static int UYTPivotIcon(YTIPivotBarSupportedRenderers *item) {
    if (item.pivotBarItemRenderer.pivotIdentifier.length) return item.pivotBarItemRenderer.icon.iconType;
    return item.pivotBarIconOnlyItemRenderer.icon.iconType;
}

static NSString *UYTPivotBrowseId(YTIPivotBarSupportedRenderers *item) {
    return item.pivotBarItemRenderer.navigationEndpoint.browseEndpoint.browseId ?: @"";
}

static BOOL UYTPivotIs(YTIPivotBarSupportedRenderers *item, NSString *browseId, int icon, int cairoIcon) {
    int type = UYTPivotIcon(item);
    return [UYTPivotId(item) isEqualToString:browseId] || [UYTPivotBrowseId(item) isEqualToString:browseId]
        || type == icon || type == cairoIcon;
}

static YTIPivotBarSupportedRenderers *UYTMakeSubscriptionsItem(BOOL cairo) {
    YTIBrowseEndpoint *endpoint = [[%c(YTIBrowseEndpoint) alloc] init];
    endpoint.browseId = kUYTSubsId;
    YTICommand *command = [[%c(YTICommand) alloc] init];
    command.browseEndpoint = endpoint;

    YTIPivotBarItemRenderer *renderer = [[%c(YTIPivotBarItemRenderer) alloc] init];
    renderer.pivotIdentifier = kUYTSubsId;
    renderer.navigationEndpoint = command;
    renderer.title = [%c(YTIFormattedString) formattedStringWithString:@"Subscriptions"];
    @try { renderer.icon.iconType = cairo ? YT_TAB_SUBSCRIPTIONS_CAIRO : YT_TAB_SUBSCRIPTIONS; } @catch (NSException *e) {}

    YTIPivotBarSupportedRenderers *item = [[%c(YTIPivotBarSupportedRenderers) alloc] init];
    item.pivotBarItemRenderer = renderer;
    return item;
}

static NSString *UYTDescribePivotItems(NSArray<YTIPivotBarSupportedRenderers *> *items) {
    NSMutableArray *parts = [NSMutableArray array];
    for (YTIPivotBarSupportedRenderers *item in items) {
        [parts addObject:[NSString stringWithFormat:@"%@%@(icon=%d%@)", item.pivotBarItemRenderer.pivotIdentifier.length ? @"" : @"iconOnly:",
                          UYTPivotId(item), UYTPivotIcon(item),
                          UYTPivotBrowseId(item).length ? [@" browse=" stringByAppendingString:UYTPivotBrowseId(item)] : @""]];
    }
    return [parts componentsJoinedByString:@", "];
}

static void UYTRewritePivotBar(YTIPivotBarRenderer *renderer) {
    NSMutableArray<YTIPivotBarSupportedRenderers *> *items = renderer.itemsArray;
    if (![items isKindOfClass:[NSMutableArray class]] || items.count == 0) return;
    static NSInteger logBudget = 20;
    NSString *before = logBudget > 0 ? UYTDescribePivotItems(items) : nil;

    BOOL hideShorts = [[NSUserDefaults standardUserDefaults] boolForKey:@"hideShortsTab"] || UYTSubsFirst();
    BOOL hideHome = IS_ENABLED(kHideHomeTab) || UYTSubsFirst();
    BOOL cairo = NO;
    NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
    NSUInteger subsIndex = NSNotFound;
    for (NSUInteger i = 0; i < items.count; i++) {
        YTIPivotBarSupportedRenderers *item = items[i];
        if (UYTPivotIcon(item) >= 1000) cairo = YES;
        if (subsIndex == NSNotFound && UYTPivotIs(item, kUYTSubsId, YT_TAB_SUBSCRIPTIONS, YT_TAB_SUBSCRIPTIONS_CAIRO)) subsIndex = i;
        else if (hideHome && UYTPivotIs(item, kUYTHomeId, YT_TAB_HOME, YT_TAB_HOME_CAIRO)) [drop addIndex:i];
        else if (hideShorts && UYTPivotIs(item, kUYTShortsId, YT_TAB_SHORTS, YT_TAB_SHORTS_CAIRO)) [drop addIndex:i];
    }

    YTIPivotBarSupportedRenderers *subs = nil;
    if (UYTSubsFirst()) {
        subs = subsIndex != NSNotFound ? items[subsIndex] : UYTMakeSubscriptionsItem(cairo);
        if (subsIndex != NSNotFound) [drop addIndex:subsIndex];
    }
    [items removeObjectsAtIndexes:drop];
    if (subs) [items insertObject:subs atIndex:0];

    if (logBudget > 0) {
        logBudget--;
        UYTDebugInfo(@"[Tabs] pivot bar: [%@] -> [%@]%@", before, UYTDescribePivotItems(items),
                     subs && subsIndex == NSNotFound ? @" (added Subscriptions)" : @"");
    }
}

%hook YTPivotBarView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer {
    @try {
        UYTRewritePivotBar(renderer);
    } @catch (NSException *e) {
        UYTDebugErr(@"[Tabs] pivot bar rewrite failed: %@", e.reason);
    }
    %orig;
}
%end

// With Home removed, YouTube still loads Home's feed into the first remaining tab at launch.
// Same fix as YTLitePlus (switch away, drop the cached tab controllers, switch back), but always
// landing on Subscriptions.
static BOOL gUYTStartupTabFixed;
%hook YTPivotBarViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (gUYTStartupTabFixed || !(UYTSubsFirst() || IS_ENABLED(kHideHomeTab))) return;
    gUYTStartupTabFixed = YES;
    if (![self respondsToSelector:@selector(selectItemWithPivotIdentifier:)] || ![self respondsToSelector:@selector(resetViewControllersCache)]) {
        UYTDebugWarn(@"[Tabs] YTPivotBarViewController API missing; startup tab not fixed");
        return;
    }
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (YTIPivotBarSupportedRenderers *item in self.renderer.itemsArray) {
        NSString *pid = UYTPivotId(item);
        if (pid.length && ![pid isEqualToString:kUYTHomeId]) [ids addObject:pid];
    }
    NSString *target = [ids containsObject:kUYTSubsId] ? kUYTSubsId : ids.firstObject;
    NSString *other = nil;
    for (NSString *pid in ids) {
        if (![pid isEqualToString:target]) { other = pid; break; }
    }
    UYTDebugInfo(@"[Tabs] startup: selected=%@ tabs=[%@] -> %@ (via %@)", self.selectedPivotIdentifier,
                 [ids componentsJoinedByString:@","], target, other);
    if (!target) return;
    if (other) [self selectItemWithPivotIdentifier:other];
    [self resetViewControllersCache];
    [self selectItemWithPivotIdentifier:target];
}
%end

// Turn off the server flags that take Subscriptions out of the bottom bar. They live on the
// generated hot/cold config classes, so find them by name instead of hard-coding the class.
static void UYTSubsFirstPatchConfigFlags(void) {
    NSArray<NSString *> *patterns = @[@"RemoveSubsFromMinimalPivotBar", @"RemoveSubsFromDefaultGuide"];
    NSMutableSet<NSString *> *images = [NSMutableSet set];
    for (NSString *name in @[@"YTHotConfig", @"YTColdConfig"]) {
        Class c = objc_getClass(name.UTF8String);
        const char *image = c ? class_getImageName(c) : NULL;
        if (image) [images addObject:@(image)];
    }
    NSMutableArray<NSString *> *patched = [NSMutableArray array];
    for (NSString *image in images) {
        unsigned int classCount = 0;
        const char **names = objc_copyClassNamesForImage(image.UTF8String, &classCount);
        for (unsigned int i = 0; i < classCount; i++) {
            if (strncmp(names[i], "YTHotConfig", 11) != 0 && strncmp(names[i], "YTColdConfig", 12) != 0) continue;
            Class cls = objc_getClass(names[i]);
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(cls, &methodCount);
            for (unsigned int j = 0; j < methodCount; j++) {
                SEL sel = method_getName(methods[j]);
                NSString *selName = NSStringFromSelector(sel);
                BOOL match = NO;
                for (NSString *p in patterns) {
                    if ([selName rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) { match = YES; break; }
                }
                if (!match) continue;
                char ret[8] = {0};
                method_getReturnType(methods[j], ret, sizeof(ret));
                if (method_getNumberOfArguments(methods[j]) != 2 || (ret[0] != 'B' && ret[0] != 'c')) continue;
                IMP orig = method_getImplementation(methods[j]);
                NSString *label = [NSString stringWithFormat:@"%s.%@", names[i], selName];
                __block BOOL logged = NO;
                method_setImplementation(methods[j], imp_implementationWithBlock(^BOOL(id me) {
                    BOOL value = ((BOOL (*)(id, SEL))orig)(me, sel);
                    BOOL force = UYTSubsFirst();
                    if (!logged) {
                        logged = YES;
                        UYTDebugInfo(@"[Tabs] hot config %@ = %d%@", label, value, force && value ? @" (forcing NO)" : @"");
                    }
                    return force ? NO : value;
                }));
                [patched addObject:label];
            }
            free(methods);
        }
        free(names);
    }
    UYTDebugInfo(@"[Tabs] remove-Subs flags hooked: %@", patched.count ? [patched componentsJoinedByString:@", "] : @"none found");
}

%ctor {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kSubscriptionsFirst] == nil) {
        [defaults setBool:YES forKey:kSubscriptionsFirst];
    }
    %init;
    UYTSubsFirstPatchConfigFlags();
}
