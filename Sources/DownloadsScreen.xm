// DownloadsScreen.xm
//
// A plain downloads screen that replaces uYou's pager (Downloading / All / Audios tabs, the
// heart, dollar and logo buttons, the "NO DATA" animation).
//
// uYou is closed source, so its screen cannot be edited. Instead this covers the pager
// (DownloadsPagerVC) with our own list and keeps using uYou's engine underneath:
//   - in-progress items come from -[DownloadsManager downloadItemsArray] (DownloadItem / uYouItem)
//   - finished items are read from uYou's own database, Documents/uYou/uyoudb.sqlite
// Class names, selectors, type encodings and the table schema were all read out of the uYou
// 3.0.4 dylib. Everything read from uYou's objects goes through KVC inside @try, so a changed
// property shows as a blank field rather than a crash.
//
// One list: "Downloading" on top while anything is in flight, then finished files newest first.
// Tap to play, swipe to delete or share. The gear opens uYou's download settings.

#import "uYouPlus.h"
#import "UYTLog.h"
#import <sqlite3.h>
#import <objc/runtime.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>

@interface DownloadsManager : NSObject
+ (instancetype)sharedInstance;
- (NSArray *)downloadItemsArray;
- (void)cancelDownloadWithDownloadIdentifier:(id)identifier;
@end

@interface DownloadsPagerVC : UIViewController
- (void)settingsVC;
- (UIColor *)ytBackgroundColor;
- (UIColor *)ytTextColor;
@end

#pragma mark - Small helpers

static id UYTDLValue(id obj, NSString *key) {
    if (!obj) return nil;
    @try {
        id v = [obj valueForKey:key];
        return (v == [NSNull null]) ? nil : v;
    } @catch (NSException *e) {
        return nil;
    }
}

static NSString *UYTDLString(id obj, NSString *key) {
    id v = UYTDLValue(obj, key);
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v respondsToSelector:@selector(stringValue)]) return [v stringValue];
    return nil;
}

static BOOL UYTDLIsDigits(NSString *s) {
    if (!s.length) return NO;
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    return [s rangeOfCharacterFromSet:nonDigits].location == NSNotFound;
}

// uYou stores sizes as text; a bare byte count is formatted, anything else is shown as it is.
static NSString *UYTDLSizeText(id value) {
    if ([value isKindOfClass:[NSNumber class]]) value = [value stringValue];
    if (![value isKindOfClass:[NSString class]] || ![value length]) return nil;
    if (!UYTDLIsDigits(value)) return value;
    long long bytes = [value longLongValue];
    if (bytes <= 0) return nil;
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

static NSString *UYTDLDurationText(NSString *value) {
    if (!value.length) return nil;
    if (!UYTDLIsDigits(value)) return value;
    NSInteger secs = value.integerValue;
    if (secs <= 0) return nil;
    if (secs >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)(secs / 3600), (long)((secs % 3600) / 60), (long)(secs % 60)];
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(secs / 60), (long)(secs % 60)];
}

static NSString *UYTDLDocuments(void) {
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
}

static NSString *UYTDLDatabasePath(void) {
    return [UYTDLDocuments() stringByAppendingPathComponent:@"uYou/uyoudb.sqlite"];
}

// The app container path changes on every reinstall, so a stored absolute path can go stale.
// Try the path as stored, then the same path re-rooted on today's Documents folder, then the
// folders downloads are known to land in.
static NSString *UYTDLResolvePath(NSString *stored) {
    if (!stored.length) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([stored hasPrefix:@"file://"]) stored = [NSURL URLWithString:stored].path ?: stored;
    if ([fm fileExistsAtPath:stored]) return stored;

    NSString *docs = UYTDLDocuments();
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSRange r = [stored rangeOfString:@"/Documents/" options:NSBackwardsSearch];
    if (r.location != NSNotFound) {
        [candidates addObject:[docs stringByAppendingPathComponent:[stored substringFromIndex:NSMaxRange(r)]]];
    }
    [candidates addObject:[docs stringByAppendingPathComponent:stored]];
    NSString *name = stored.lastPathComponent;
    for (NSString *dir in @[@"uYou", @"uYouDownloads", @""]) {
        [candidates addObject:[[docs stringByAppendingPathComponent:dir] stringByAppendingPathComponent:name]];
    }
    for (NSString *candidate in candidates) {
        if ([fm fileExistsAtPath:candidate]) return candidate;
    }
    return nil;
}

static BOOL UYTDLIsAudioPath(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [@[@"m4a", @"mp3", @"aac", @"opus", @"ogg", @"wav", @"flac"] containsObject:ext];
}

#pragma mark - Finished downloads (uYou's database)

@interface UYTDownloadRow : NSObject
@property (nonatomic, copy) NSString *rowID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *channel;
@property (nonatomic, copy) NSString *quality;
@property (nonatomic, copy) NSString *sizeText;
@property (nonatomic, copy) NSString *durationText;
@property (nonatomic, copy) NSString *storedPath;
@property (nonatomic, copy) NSString *path; // resolved; nil when the file is gone
@end

@implementation UYTDownloadRow
@end

static NSString *UYTDLColumn(sqlite3_stmt *stmt, int idx) {
    const unsigned char *text = sqlite3_column_text(stmt, idx);
    return text ? [NSString stringWithUTF8String:(const char *)text] : nil;
}

static NSArray<UYTDownloadRow *> *UYTDLLoadRows(void) {
    NSMutableArray<UYTDownloadRow *> *rows = [NSMutableArray array];
    NSString *dbPath = UYTDLDatabasePath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:dbPath]) return rows;

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.UTF8String, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        UYTDebugErr(@"[Downloads] could not open %@: %s", dbPath, db ? sqlite3_errmsg(db) : "?");
        if (db) sqlite3_close(db);
        return rows;
    }
    const char *sql = "SELECT id, title, channel, qualityLabel, typeAndQuality, size, duration, path "
                      "FROM downloads ORDER BY timestamp DESC";
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            UYTDownloadRow *row = [UYTDownloadRow new];
            row.rowID = UYTDLColumn(stmt, 0);
            row.title = UYTDLColumn(stmt, 1);
            row.channel = UYTDLColumn(stmt, 2);
            NSString *quality = UYTDLColumn(stmt, 3);
            row.quality = quality.length ? quality : UYTDLColumn(stmt, 4);
            row.sizeText = UYTDLSizeText(UYTDLColumn(stmt, 5));
            row.durationText = UYTDLDurationText(UYTDLColumn(stmt, 6));
            row.storedPath = UYTDLColumn(stmt, 7);
            row.path = UYTDLResolvePath(row.storedPath);
            if (row.rowID.length) [rows addObject:row];
        }
    } else {
        UYTDebugErr(@"[Downloads] query failed: %s", sqlite3_errmsg(db));
    }
    if (stmt) sqlite3_finalize(stmt);
    sqlite3_close(db);

    static NSInteger logBudget = 6;
    for (UYTDownloadRow *row in rows) {
        if (logBudget <= 0) break;
        logBudget--;
        UYTDebugInfo(@"[Downloads] row stored=%@ found=%@", row.storedPath, row.path ? @"yes" : @"NO");
    }
    return rows;
}

static BOOL UYTDLDeleteRow(UYTDownloadRow *row) {
    sqlite3 *db = NULL;
    BOOL ok = NO;
    if (sqlite3_open_v2(UYTDLDatabasePath().UTF8String, &db, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK) {
        sqlite3_stmt *stmt = NULL;
        if (sqlite3_prepare_v2(db, "DELETE FROM downloads WHERE id = ?", -1, &stmt, NULL) == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, row.rowID.UTF8String, -1, SQLITE_TRANSIENT);
            ok = (sqlite3_step(stmt) == SQLITE_DONE);
        }
        if (stmt) sqlite3_finalize(stmt);
    }
    if (db) sqlite3_close(db);
    if (!ok) {
        UYTDebugErr(@"[Downloads] could not delete row %@", row.rowID);
        return NO;
    }
    if (row.path.length) [[NSFileManager defaultManager] removeItemAtPath:row.path error:nil];
    return YES;
}

#pragma mark - In-progress downloads (uYou's manager)

static NSArray *UYTDLActiveItems(void) {
    NSMutableArray *active = [NSMutableArray array];
    @try {
        Class cls = NSClassFromString(@"DownloadsManager");
        if (![cls respondsToSelector:@selector(sharedInstance)]) return active;
        id manager = [cls sharedInstance];
        id items = UYTDLValue(manager, @"downloadItemsArray");
        if (![items isKindOfClass:[NSArray class]]) return active;
        for (id item in (NSArray *)items) {
            id uyouItem = UYTDLValue(item, @"uYouItem");
            if ([UYTDLValue(uyouItem, @"isFinished") boolValue]) continue;
            [active addObject:item];
        }
    } @catch (NSException *e) {
        UYTDebugErr(@"[Downloads] reading active downloads failed: %@", e);
    }
    return active;
}

static float UYTDLProgress(id item) {
    float p = [UYTDLValue(item, @"progress") floatValue];
    if (p > 1.0f) p /= 100.0f;
    return MAX(0.0f, MIN(1.0f, p));
}

static NSString *UYTDLActiveDetail(id item) {
    id uyouItem = UYTDLValue(item, @"uYouItem");
    if ([UYTDLValue(uyouItem, @"isConverting") boolValue]) {
        NSInteger pct = [UYTDLValue(uyouItem, @"conversionPercentage") integerValue];
        return pct > 0 ? [NSString stringWithFormat:@"Converting %ld%%", (long)pct] : @"Converting";
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"%.0f%%", UYTDLProgress(item) * 100.0f]];
    NSString *done = UYTDLSizeText(UYTDLValue(item, @"downloadedSize"));
    NSString *total = UYTDLSizeText(UYTDLValue(item, @"totalSize"));
    if (done.length && total.length) [parts addObject:[NSString stringWithFormat:@"%@ of %@", done, total]];
    else if (total.length) [parts addObject:total];
    NSString *speed = UYTDLString(item, @"speed");
    if (speed.length && ![speed isEqualToString:@"0"]) [parts addObject:speed];
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark - Cell

@interface UYTDownloadCell : UITableViewCell
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@end

@implementation UYTDownloadCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;

    _icon = [UIImageView new];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    _icon.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _titleLabel.numberOfLines = 2;

    _detailLabel = [UILabel new];
    _detailLabel.font = [UIFont systemFontOfSize:13];
    _detailLabel.numberOfLines = 1;

    _progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _detailLabel, _progressView]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 5;
    text.translatesAutoresizingMaskIntoConstraints = NO;

    [self.contentView addSubview:_icon];
    [self.contentView addSubview:text];
    UILayoutGuide *margins = self.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_icon.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [_icon.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_icon.widthAnchor constraintEqualToConstant:26],
        [_icon.heightAnchor constraintEqualToConstant:26],
        [text.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:14],
        [text.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [text.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12],
        [text.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-12],
    ]];
    return self;
}

@end

#pragma mark - List

@interface UYTDownloadsListController : UITableViewController
@property (nonatomic, weak) DownloadsPagerVC *pager;
@property (nonatomic, strong) NSArray *activeItems;
@property (nonatomic, strong) NSArray<UYTDownloadRow *> *rows;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) UILabel *emptyLabel;
@end

@implementation UYTDownloadsListController

- (UIColor *)uyt_textColor {
    UIColor *color = nil;
    @try {
        if ([self.pager respondsToSelector:@selector(ytTextColor)]) color = [self.pager ytTextColor];
    } @catch (NSException *e) {}
    return [color isKindOfClass:[UIColor class]] ? color : UIColor.labelColor;
}

- (UIColor *)uyt_backgroundColor {
    UIColor *color = nil;
    @try {
        if ([self.pager respondsToSelector:@selector(ytBackgroundColor)]) color = [self.pager ytBackgroundColor];
    } @catch (NSException *e) {}
    return [color isKindOfClass:[UIColor class]] ? color : UIColor.systemBackgroundColor;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.activeItems = @[];
    self.rows = @[];
    [self.tableView registerClass:[UYTDownloadCell class] forCellReuseIdentifier:@"download"];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.tableView.tableFooterView = [UIView new];
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 56, 0, 0);

    self.emptyLabel = [UILabel new];
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.font = [UIFont systemFontOfSize:15];
    self.emptyLabel.text = @"No downloads yet\n\nUse Download under a video to save it here.";
}

// Shown only when the pager has no navigation bar to carry the title and the settings gear.
- (void)uyt_installHeader {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 56)];
    UILabel *title = [UILabel new];
    title.text = @"Downloads";
    title.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    title.textColor = [self uyt_textColor];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    UIButton *gear = [UIButton buttonWithType:UIButtonTypeSystem];
    [gear setImage:[UIImage systemImageNamed:@"gearshape"] forState:UIControlStateNormal];
    gear.tintColor = [self uyt_textColor];
    gear.translatesAutoresizingMaskIntoConstraints = NO;
    [gear addTarget:self action:@selector(uyt_openSettings) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:title];
    [header addSubview:gear];
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:header.layoutMarginsGuide.leadingAnchor],
        [title.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [gear.trailingAnchor constraintEqualToAnchor:header.layoutMarginsGuide.trailingAnchor],
        [gear.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [gear.widthAnchor constraintEqualToConstant:44],
        [gear.heightAnchor constraintEqualToConstant:44],
    ]];
    self.tableView.tableHeaderView = header;
}

- (void)uyt_openSettings {
    @try {
        if ([self.pager respondsToSelector:@selector(settingsVC)]) [self.pager settingsVC];
    } @catch (NSException *e) {
        UYTDebugErr(@"[Downloads] opening uYou settings failed: %@", e);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    UIColor *background = [self uyt_backgroundColor];
    self.view.backgroundColor = background;
    self.tableView.backgroundColor = background;
    self.emptyLabel.textColor = [[self uyt_textColor] colorWithAlphaComponent:0.6];
    [self uyt_reload];
    [self.timer invalidate];
    __weak __typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        [weakSelf uyt_tick];
    }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}

- (void)dealloc {
    [_timer invalidate];
}

- (void)uyt_reload {
    self.activeItems = UYTDLActiveItems();
    self.rows = UYTDLLoadRows();
    self.tableView.backgroundView = (self.activeItems.count + self.rows.count == 0) ? self.emptyLabel : nil;
    [self.tableView reloadData];
}

// Only repaint while something is downloading (or has just finished), and never under the
// user's finger, so a swipe or scroll is not cancelled by the refresh.
- (void)uyt_tick {
    NSUInteger before = self.activeItems.count;
    NSUInteger now = UYTDLActiveItems().count;
    if (before == 0 && now == 0) return;
    if (self.tableView.isEditing || self.tableView.isDragging || self.tableView.isDecelerating) return;
    [self uyt_reload];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? self.activeItems.count : self.rows.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return self.activeItems.count ? @"Downloading" : nil;
    return (self.activeItems.count && self.rows.count) ? @"Downloaded" : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UYTDownloadCell *cell = [tableView dequeueReusableCellWithIdentifier:@"download" forIndexPath:indexPath];
    UIColor *text = [self uyt_textColor];
    UIColor *secondary = [text colorWithAlphaComponent:0.6];
    cell.titleLabel.textColor = text;
    cell.detailLabel.textColor = secondary;
    cell.icon.tintColor = secondary;

    if (indexPath.section == 0) {
        id item = self.activeItems[indexPath.row];
        id uyouItem = UYTDLValue(item, @"uYouItem");
        NSString *title = UYTDLString(uyouItem, @"title");
        cell.titleLabel.text = title.length ? title : @"Downloading";
        cell.detailLabel.text = UYTDLActiveDetail(item);
        cell.progressView.hidden = NO;
        cell.progressView.progress = UYTDLProgress(item);
        cell.icon.image = [UIImage systemImageNamed:@"arrow.down.circle"];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    UYTDownloadRow *row = self.rows[indexPath.row];
    cell.titleLabel.text = row.title.length ? row.title : (row.storedPath.lastPathComponent ?: @"Untitled");
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (row.channel.length) [parts addObject:row.channel];
    if (row.quality.length) [parts addObject:row.quality];
    if (row.durationText.length) [parts addObject:row.durationText];
    if (row.sizeText.length) [parts addObject:row.sizeText];
    if (!row.path) [parts insertObject:@"File missing" atIndex:0];
    cell.detailLabel.text = [parts componentsJoinedByString:@" · "];
    cell.progressView.hidden = YES;
    BOOL audio = UYTDLIsAudioPath(row.path ?: row.storedPath);
    cell.icon.image = [UIImage systemImageNamed:(!row.path ? @"exclamationmark.triangle" : (audio ? @"music.note" : @"play.rectangle"))];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 1) return;
    UYTDownloadRow *row = self.rows[indexPath.row];
    if (!row.path) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"File missing"
            message:@"This download's file is no longer on the phone. Swipe left on it to remove it from the list."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    AVPlayerViewController *playerVC = [AVPlayerViewController new];
    playerVC.player = [AVPlayer playerWithURL:[NSURL fileURLWithPath:row.path]];
    playerVC.allowsPictureInPicturePlayback = YES;
    UYTDebugInfo(@"[Downloads] playing %@", row.path.lastPathComponent);
    [self presentViewController:playerVC animated:YES completion:^{
        [playerVC.player play];
    }];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    __weak __typeof(self) weakSelf = self;
    if (indexPath.section == 0) {
        id item = self.activeItems[indexPath.row];
        UIContextualAction *cancel = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:@"Cancel" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            @try {
                id identifier = UYTDLValue(item, @"downloadIdentifier");
                id manager = [NSClassFromString(@"DownloadsManager") sharedInstance];
                if (identifier && [manager respondsToSelector:@selector(cancelDownloadWithDownloadIdentifier:)]) {
                    [manager cancelDownloadWithDownloadIdentifier:identifier];
                }
            } @catch (NSException *e) {
                UYTDebugErr(@"[Downloads] cancel failed: %@", e);
            }
            done(YES);
            [weakSelf uyt_reload];
        }];
        return [UISwipeActionsConfiguration configurationWithActions:@[cancel]];
    }

    UYTDownloadRow *row = self.rows[indexPath.row];
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"Delete" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        BOOL ok = UYTDLDeleteRow(row);
        done(ok);
        [weakSelf uyt_reload];
    }];
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray arrayWithObject:del];
    if (row.path) {
        UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Share" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            UIActivityViewController *sheet = [[UIActivityViewController alloc]
                initWithActivityItems:@[[NSURL fileURLWithPath:row.path]] applicationActivities:nil];
            sheet.popoverPresentationController.sourceView = v;
            [weakSelf presentViewController:sheet animated:YES completion:nil];
            done(YES);
        }];
        [actions addObject:share];
    }
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

@end

#pragma mark - Covering uYou's pager

static void *UYTDownloadsListKey = &UYTDownloadsListKey;

// Clear uYou's bar buttons (sort, heart, dollar, logo, search) and leave a title and one gear.
static void UYTDLTidyNavigation(DownloadsPagerVC *pager, UYTDownloadsListController *list) {
    UINavigationItem *item = pager.navigationItem;
    item.leftBarButtonItems = nil;
    item.titleView = nil;
    item.title = @"Downloads";
    UIBarButtonItem *gear = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"gearshape"]
                                                             style:UIBarButtonItemStylePlain
                                                            target:list
                                                            action:@selector(uyt_openSettings)];
    item.rightBarButtonItems = @[gear];
}

static void UYTDLInstall(DownloadsPagerVC *pager) {
    if (objc_getAssociatedObject(pager, UYTDownloadsListKey)) return;
    UYTDownloadsListController *list = [[UYTDownloadsListController alloc] initWithStyle:UITableViewStylePlain];
    list.pager = pager;
    [pager addChildViewController:list];
    list.view.frame = pager.view.bounds;
    list.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [pager.view addSubview:list.view];
    [list didMoveToParentViewController:pager];
    objc_setAssociatedObject(pager, UYTDownloadsListKey, list, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BOOL hasBar = pager.navigationController && !pager.navigationController.navigationBarHidden;
    if (hasBar) UYTDLTidyNavigation(pager, list);
    else [list uyt_installHeader];
    UYTDebugInfo(@"[Downloads] clean screen installed (navigation bar: %@)", hasBar ? @"yes" : @"no");
}

%hook DownloadsPagerVC

- (void)viewDidLoad {
    %orig;
    if (!IS_ENABLED(kCleanDownloadsScreen)) return;
    @try {
        UYTDLInstall(self);
    } @catch (NSException *e) {
        UYTDebugErr(@"[Downloads] installing clean screen failed: %@", e);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    UYTDownloadsListController *list = objc_getAssociatedObject(self, UYTDownloadsListKey);
    if (!list) return;
    [self.view bringSubviewToFront:list.view];
    if (self.navigationController && !self.navigationController.navigationBarHidden) {
        UYTDLTidyNavigation(self, list);
    }
}

%end

%ctor {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kCleanDownloadsScreen] == nil) {
        [defaults setBool:YES forKey:kCleanDownloadsScreen];
    }
    %init;
}
