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

@interface ASNetworkImageNode : ASDisplayNode
@end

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
        %orig(nil, YES);
        return;
    }
    %orig;
}
%end

// Pausing on a video in a feed starts a muted inline preview in place of its thumbnail, which
// brings the picture straight back. With thumbnails hidden, switch that preview off at three
// levels (signatures checked against the 21.41.5 binary): the feature flag, the feed controller's
// own check, and the node that actually starts the player.
@interface YTInlinePlaybackPlayerNodeView : UIView
@end
@interface YTInlineMutedPlaybackContainerController : NSObject
@end

%hook YTHotConfig
- (BOOL)isInlineMutedEnabled {
    return IS_ENABLED(kHideThumbnails) ? NO : %orig;
}
%end

%hook YTInlineMutedPlaybackContainerController
- (BOOL)isInlineMutedPlayBackEnabled {
    return IS_ENABLED(kHideThumbnails) ? NO : %orig;
}
%end

%hook YTInlinePlaybackPlayerNodeView
- (void)startInlinePlaybackWithDescriptor:(id)descriptor {
    if (IS_ENABLED(kHideThumbnails)) {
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
    if ([defaults objectForKey:kHideThumbnails] == nil) {
        [defaults setBool:YES forKey:kHideThumbnails];
    }
    %init;
}
