// HideThumbnails.xm
//
// Replace video thumbnails with plain black tiles so feeds show titles only: no clickbait faces,
// arrows or red circles to steer what gets watched.
//
// Feed images are ELMImageNode, a subclass of Texture's ASNetworkImageNode (checked against the
// YouTube 21.41.5 binary), and every remote image goes through -setURL:resetToDefault:. Video
// thumbnails come from *.ytimg.com under /vi/ (and the webp / animated-preview variants), so only
// those are dropped. Channel avatars (yt3.ggpht.com) and the scrubbing storyboards (/sb/) stay.

#import "uYouPlus.h"
#import "UYTLog.h"
#import <YouTubeHeader/YTHotConfig.h>

#import <objc/runtime.h>
#import <YouTubeHeader/ELMCellNode.h>

@interface ASNetworkImageNode : ASDisplayNode
- (NSURL *)URL;
@end

// Texture's ASDimension and ASSizeRange, as encoded in the 21.41.5 binary ({?=qd} and two CGSizes).
typedef struct { NSInteger unit; CGFloat value; } UYTASDimension;
typedef struct { CGSize min; CGSize max; } UYTASSizeRange;

@interface ASLayoutElementStyleYoga (UYTThumbnails)
- (UYTASDimension)maxHeight;
- (void)setHeight:(UYTASDimension)height;
- (void)setMinHeight:(UYTASDimension)height;
- (void)setMaxHeight:(UYTASDimension)height;
@end

static void *UYTThumbnailNodeKey = &UYTThumbnailNodeKey;

static BOOL UYTIsThumbnailNode(id node) {
    return objc_getAssociatedObject(node, UYTThumbnailNodeKey) != nil;
}

static BOOL UYTIsVideoThumbnailURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    if (![host hasSuffix:@"ytimg.com"]) return NO;
    NSString *path = url.path;
    for (NSString *prefix in @[@"/vi/", @"/vi_webp/", @"/vi_lc/", @"/an/", @"/an_webp/"]) {
        if ([path hasPrefix:prefix]) return YES;
    }
    return NO;
}

%hook ASNetworkImageNode
- (void)setURL:(NSURL *)URL resetToDefault:(BOOL)reset {
    if (URL && IS_ENABLED(kHideThumbnails) && UYTIsVideoThumbnailURL(URL)) {
        static NSInteger logBudget = 3;
        if (logBudget > 0) {
            logBudget--;
            UYTDebugInfo(@"[Thumbnails] hid %@ on %@", URL.path, NSStringFromClass([self class]));
        }
        self.backgroundColor = UIColor.blackColor;
        BOOL wasFlagged = UYTIsThumbnailNode(self);
        objc_setAssociatedObject(self, UYTThumbnailNodeKey, @YES, OBJC_ASSOCIATION_RETAIN);
        %orig(nil, YES);
        // Normally the URL arrives before the cell is first measured and the tile is collapsed
        // in that first pass. If this node was already laid out, ask for a fresh pass.
        if (!wasFlagged && IS_ENABLED(kCompactThumbnails) && self.yogaParent && self.calculatedSize.height > 0) {
            static NSInteger lateBudget = 3;
            if (lateBudget > 0) {
                lateBudget--;
                UYTDebugInfo(@"[Thumbnails] thumbnail arrived after layout, relaying out");
            }
            [self setNeedsLayout];
        }
        return;
    }
    if (URL) objc_setAssociatedObject(self, UYTThumbnailNodeKey, nil, OBJC_ASSOCIATION_RETAIN);
    %orig;
}
%end

// With the picture gone, the tile is just black space. Feed cells are laid out with Yoga
// (flexbox) through each node's style, so before a cell is measured find its thumbnail, climb to
// the box that wraps it and its badges (stopping below anything that holds the title or the
// channel picture) and give that box zero height. Done before the first measure, so the cell is
// the right size from the start and nothing jumps while scrolling.
static BOOL UYTSubtreeHasMetadata(ASDisplayNode *node, NSInteger depth) {
    if (depth > 24) return NO;
    if ([node respondsToSelector:@selector(attributedText)]) {
        NSAttributedString *text = [(id)node attributedText];
        // Duration and LIVE badges are short; a title or channel line is not.
        if ([text isKindOfClass:[NSAttributedString class]] && text.length > 12) return YES;
    }
    if ([node isKindOfClass:%c(ASNetworkImageNode)] && !UYTIsThumbnailNode(node)) {
        NSURL *url = [(id)node URL];
        if ([url isKindOfClass:[NSURL class]] && url.host.length) return YES; // channel picture
    }
    for (ASDisplayNode *child in node.yogaChildren) {
        if (UYTSubtreeHasMetadata(child, depth + 1)) return YES;
    }
    return NO;
}

static void UYTCollectThumbnailNodes(ASDisplayNode *node, NSMutableArray *found, NSInteger depth) {
    if (depth > 24) return;
    if (UYTIsThumbnailNode(node)) {
        [found addObject:node];
        return;
    }
    for (ASDisplayNode *child in node.yogaChildren) {
        UYTCollectThumbnailNodes(child, found, depth + 1);
    }
}

static void UYTCollapseNode(ASDisplayNode *node) {
    ASLayoutElementStyleYoga *style = [node style];
    UYTASDimension zero = { 1, 0.0 }; // unit 1 = points
    UYTASDimension current = [style maxHeight];
    if (current.unit != zero.unit || current.value != 0.0) {
        [style setHeight:zero];
        [style setMinHeight:zero];
        [style setMaxHeight:zero];
    }
    if (node.hidden) return;
    // A node whose view already exists must only be touched on the main thread.
    if (![node isNodeLoaded] || [NSThread isMainThread]) {
        node.hidden = YES;
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ node.hidden = YES; });
    }
}

static void UYTCollapseThumbnails(ASDisplayNode *cell) {
    NSMutableArray<ASDisplayNode *> *thumbnails = [NSMutableArray array];
    UYTCollectThumbnailNodes(cell, thumbnails, 0);
    for (ASDisplayNode *thumbnail in thumbnails) {
        ASDisplayNode *box = thumbnail;
        BOOL foundMetadata = NO;
        for (NSInteger i = 0; i < 12; i++) {
            ASDisplayNode *parent = box.yogaParent;
            if (!parent || parent == cell) break;
            if (UYTSubtreeHasMetadata(parent, 0)) {
                foundMetadata = YES;
                break;
            }
            box = parent;
        }
        // No title found on the way up: this is not a normal video row, so only drop the image.
        if (!foundMetadata) box = thumbnail;
        static NSInteger logBudget = 4;
        if (logBudget > 0) {
            logBudget--;
            UYTDebugInfo(@"[Thumbnails] collapsed %@ (wrapper found: %@)", NSStringFromClass([box class]), foundMetadata ? @"yes" : @"no");
        }
        UYTCollapseNode(box);
        if (box != thumbnail) UYTCollapseNode(thumbnail);
    }
}

%hook ELMCellNode
- (void)willCalculateLayout:(UYTASSizeRange)constrainedSize {
    if (IS_ENABLED(kHideThumbnails) && IS_ENABLED(kCompactThumbnails)) {
        @try {
            UYTCollapseThumbnails(self);
        } @catch (NSException *e) {
            UYTDebugErr(@"[Thumbnails] collapsing failed: %@", e);
        }
    }
    %orig;
}
%end

// Pausing on a video in a feed starts a muted inline preview in place of its thumbnail. That is
// its own setting (kDisableFeedPreviews), separate from hiding thumbnails: the still thumbnail
// stays, it just never starts playing. Switched off at three
// levels (signatures checked against the 21.41.5 binary): the feature flag, the feed controller's
// own check, and the node that actually starts the player.
@interface YTInlinePlaybackPlayerNodeView : UIView
@end
@interface YTInlineMutedPlaybackContainerController : NSObject
@end

%hook YTHotConfig
- (BOOL)isInlineMutedEnabled {
    return IS_ENABLED(kDisableFeedPreviews) ? NO : %orig;
}
%end

%hook YTInlineMutedPlaybackContainerController
- (BOOL)isInlineMutedPlayBackEnabled {
    return IS_ENABLED(kDisableFeedPreviews) ? NO : %orig;
}
%end

%hook YTInlinePlaybackPlayerNodeView
- (void)startInlinePlaybackWithDescriptor:(id)descriptor {
    if (IS_ENABLED(kDisableFeedPreviews)) {
        static NSInteger logBudget = 3;
        if (logBudget > 0) {
            logBudget--;
            UYTDebugInfo(@"[Thumbnails] blocked inline feed preview");
        }
        return;
    }
    %orig;
}
%end

%ctor {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // Thumbnails are shown by default. Builds 11 to 14 switched hiding on by default, so undo
    // that once; after this the switch in settings is left alone.
    static NSString * const migrated = @"uyt_thumbnailDefaultsV2";
    if (![defaults boolForKey:migrated]) {
        [defaults setBool:NO forKey:kHideThumbnails];
        [defaults setBool:YES forKey:migrated];
    }
    if ([defaults objectForKey:kCompactThumbnails] == nil) {
        [defaults setBool:YES forKey:kCompactThumbnails];
    }
    if ([defaults objectForKey:kDisableFeedPreviews] == nil) {
        [defaults setBool:YES forKey:kDisableFeedPreviews];
    }
    %init;
}
