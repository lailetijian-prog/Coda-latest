// CodaTweak.dylib — overlay route (no SwiftUI/ObjC hooking of app internals).
//
// 1) Swipe on the now-playing cover -> activate the transport button found
//    via the accessibility tree (labels 上一首 / 下一首).
// 2) Two-line lyrics overlay: title/artist/elapsed from
//    MPNowPlayingInfoCenter, synced LRC fetched from LRCLIB, current +
//    next line shown in a non-interactive overlay. Visible only while the
//    player page (accessibilityIdentifier portraitNowPlaying) is on
//    screen, so it never lingers after leaving the player.
//
// Known limits: LRCLIB matching is title/artist based (Chinese catalog
// coverage is thinner than the app's native lyrics); no word-by-word
// timing; immersive lyrics page cannot be forced non-fullscreen.
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <float.h>
#import <dlfcn.h>

// ---------- accessibility tree search ----------

static id CTFind(id root, NSString *value, SEL getter) {
    if (!root || !value || !getter || ![root respondsToSelector:getter]) return nil;
    id candidate = [root performSelector:getter];
    if ([candidate isKindOfClass:NSString.class] && [candidate isEqualToString:value]) return root;
    for (id child in [root accessibilityElements] ?: @[]) {
        id hit = CTFind(child, value, getter);
        if (hit) return hit;
    }
    if ([root isKindOfClass:UIView.class]) {
        for (UIView *sub in [(UIView *)root subviews]) {
            id hit = CTFind(sub, value, getter);
            if (hit) return hit;
        }
    }
    return nil;
}

static UIWindow *CTKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            for (UIWindow *w in [(UIWindowScene *)scene windows])
                if (w.isKeyWindow) return w;
        }
    }
    return UIApplication.sharedApplication.keyWindow;
}

static CGRect CTArtworkFrame(UIView *root);
static BOOL CTPlayerVisible(void) {
    UIWindow *w = CTKeyWindow();
    if (!w) return NO;
    if (CTFind(w, @"portraitNowPlaying",
               @selector(accessibilityIdentifier))) return YES;
    return !CGRectIsNull(CTArtworkFrame(w));
}

// ---------- LRC parsing ----------

@interface CTLyricLine : NSObject
@property (nonatomic) NSTimeInterval time;
@property (nonatomic, copy) NSString *text;
@end
@implementation CTLyricLine
@end

static NSArray<CTLyricLine *> *CTParseLRC(NSString *lrc) {
    NSMutableArray *lines = [NSMutableArray array];
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"\\[(\\d+):(\\d+(?:\\.\\d+)?)\\]"
                             options:0 error:nil];
    for (NSString *raw in [lrc componentsSeparatedByCharactersInSet:
                               NSCharacterSet.newlineCharacterSet]) {
        NSArray *matches = [re matchesInString:raw options:0
                                         range:NSMakeRange(0, raw.length)];
        if (!matches.count) continue;
        NSString *text = [[re stringByReplacingMatchesInString:raw options:0
            range:NSMakeRange(0, raw.length) withTemplate:@""]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceCharacterSet];
        for (NSTextCheckingResult *m in matches) {
            double min = [[raw substringWithRange:[m rangeAtIndex:1]] doubleValue];
            double sec = [[raw substringWithRange:[m rangeAtIndex:2]] doubleValue];
            CTLyricLine *line = [CTLyricLine new];
            line.time = min * 60 + sec;
            line.text = text;
            [lines addObject:line];
        }
    }
    [lines sortUsingComparator:^NSComparisonResult(CTLyricLine *a, CTLyricLine *b) {
        return a.time < b.time ? NSOrderedAscending
             : a.time > b.time ? NSOrderedDescending : NSOrderedSame;
    }];
    return lines;
}

// Largest square-ish image view in upper 65% = player artwork.
static UIImageView *CTArtworkView(UIView *root) {
    UIImageView *best = nil; CGFloat bestArea = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        [stack addObjectsFromArray:v.subviews];
        if (![v isKindOfClass:UIImageView.class] || v.hidden) continue;
        CGRect f = [v convertRect:v.bounds toView:root];
        CGFloat area = f.size.width * f.size.height;
        if (f.size.width > 220 && f.origin.y < root.bounds.size.height * 0.65 &&
            area > bestArea) { best = (UIImageView *)v; bestArea = area; }
    }
    return best;
}
static CGRect CTArtworkFrame(UIView *root) {
    UIImageView *v = CTArtworkView(root);
    return v ? [v convertRect:v.bounds toView:root] : CGRectNull;
}

// ---------- tweak ----------

@interface CodaTweak : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *overlay;
@property (nonatomic, strong) UILabel *currentLabel;
@property (nonatomic, strong) UILabel *nextLabel;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) NSString *trackKey;      // title|artist
@property (nonatomic, strong) NSArray<CTLyricLine *> *lines;
@property (nonatomic, strong) NSMutableDictionary *cache; // trackKey -> lines / NSNull
@property (nonatomic) NSTimeInterval anchorElapsed;  // elapsed at anchorDate
@property (nonatomic, strong) NSDate *anchorDate;
@property (nonatomic) double rate;
@property (nonatomic) BOOL playerVisible;
@property (nonatomic, strong) NSDate *lastVisibilityCheck;
@end

@implementation CodaTweak

+ (instancetype)shared {
    static CodaTweak *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [CodaTweak new]; });
    return s;
}

+ (void)load {
    dispatch_async(dispatch_get_main_queue(), ^{
        CodaTweak *t = [CodaTweak shared];
        t.cache = [NSMutableDictionary dictionary];
        [[NSNotificationCenter defaultCenter] addObserver:t
            selector:@selector(windowDidBecomeKey:)
            name:UIWindowDidBecomeKeyNotification object:nil];
        t.timer = [NSTimer scheduledTimerWithTimeInterval:0.4
            target:t selector:@selector(tick) userInfo:nil repeats:YES];
    });
}

// ----- swipe to skip -----

- (void)windowDidBecomeKey:(NSNotification *)note {
    UIWindow *w = note.object;
    for (UIGestureRecognizer *g in w.gestureRecognizers)
        if ([g.name isEqualToString:@"CodaTweakPan"]) return;
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handlePan:)];
    pan.name = @"CodaTweakPan";
    pan.delegate = self;
    pan.cancelsTouchesInView = NO; // never steal touches from the app
    [w addGestureRecognizer:pan];
}

- (void)handlePan:(UIGestureRecognizer *)pan {
    if (pan.state != UIGestureRecognizerStateEnded) return;
    CGPoint t = [(UIPanGestureRecognizer *)pan translationInView:nil];
    if (fabs(t.x) < 70 || fabs(t.x) < fabs(t.y) * 1.5) return;
    if (!CTPlayerVisible()) return;
    // Restrict the gesture to the actual SwiftUI artwork accessibility frame.
    // A screen-half heuristic can steal gestures from the title, lyric and controls.
    id artwork = CTFind(pan.view, @"portraitLargeArtwork",
                        @selector(accessibilityIdentifier));
    if (!artwork) return;
    CGRect artworkFrame = CGRectNull;
    if ([artwork isKindOfClass:UIView.class]) {
        UIView *view = (UIView *)artwork;
        artworkFrame = [view convertRect:view.bounds toView:pan.view];
    } else if ([artwork respondsToSelector:@selector(accessibilityFrame)]) {
        artworkFrame = [(UIAccessibilityElement *)artwork accessibilityFrame];
        artworkFrame = [pan.view convertRect:artworkFrame fromView:nil];
    }
    CGPoint endPoint = [pan locationInView:pan.view];
    CGPoint startPoint = CGPointMake(endPoint.x - t.x, endPoint.y - t.y);
    if (CGRectIsNull(artworkFrame))
        artworkFrame = CTArtworkFrame(pan.view);
    if (CGRectIsNull(artworkFrame) ||
        !CGRectContainsPoint(artworkFrame, startPoint)) return;
    // Direct Swift call: symbols verified present in 0.1.8 beta2.
    // a11y button lookup was the run9 failure (elements lazy w/o VoiceOver).
    typedef void *(*CTSharedFn)(void);
    typedef void (*CTSkipFn)(void *);
    static CTSharedFn sharedFn; static CTSkipFn nextFn, prevFn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sharedFn = (CTSharedFn)dlsym(RTLD_DEFAULT,
            "_$s8CodaCore13PlayerServiceC6sharedACvpZ");
        nextFn = (CTSkipFn)dlsym(RTLD_DEFAULT,
            "_$s8CodaCore13PlayerServiceC4nextyyF");
        prevFn = (CTSkipFn)dlsym(RTLD_DEFAULT,
            "_$s8CodaCore13PlayerServiceC8previousyyF");
    });
    if (sharedFn && nextFn && prevFn) {
        void *player = sharedFn();
        if (player) { (t.x < 0 ? nextFn : prevFn)(player); return; }
    }
    NSString *label = t.x < 0 ? @"下一首" : @"上一首";
    id button = CTFind(pan.view, label, @selector(accessibilityLabel));
    if ([button respondsToSelector:@selector(accessibilityActivate)])
        [button accessibilityActivate];
}

// Run alongside the app's own recognizers (sheet dismiss, sliders).
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

// ----- lyrics overlay -----

- (void)ensureOverlayInWindow:(UIWindow *)w {
    if (self.overlay.superview == w) return;
    [self.overlay removeFromSuperview];
    UIView *box = [UIView new];
    box.userInteractionEnabled = NO;
    box.backgroundColor = UIColor.clearColor;
    box.layer.cornerRadius = 12;
    box.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *cur = [UILabel new];
    cur.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    cur.textColor = UIColor.whiteColor;
    cur.textAlignment = NSTextAlignmentCenter;
    cur.numberOfLines = 1;
    cur.adjustsFontSizeToFitWidth = YES;
    cur.minimumScaleFactor = 0.7;
    cur.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *next = [UILabel new];
    next.font = [UIFont systemFontOfSize:15];
    next.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.55];
    next.textAlignment = NSTextAlignmentCenter;
    next.numberOfLines = 1;
    next.adjustsFontSizeToFitWidth = YES;
    next.minimumScaleFactor = 0.7;
    next.translatesAutoresizingMaskIntoConstraints = NO;

    [box addSubview:cur];
    [box addSubview:next];
    [w addSubview:box];
    [NSLayoutConstraint activateConstraints:@[
        [box.leadingAnchor constraintEqualToAnchor:w.leadingAnchor constant:24],
        [box.trailingAnchor constraintEqualToAnchor:w.trailingAnchor constant:-24],
        // Above the transport controls, below the artwork area.
        [box.bottomAnchor constraintEqualToAnchor:w.safeAreaLayoutGuide.bottomAnchor
                                         constant:-150],
        [cur.topAnchor constraintEqualToAnchor:box.topAnchor constant:8],
        [cur.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
        [cur.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
        [next.topAnchor constraintEqualToAnchor:cur.bottomAnchor constant:4],
        [next.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
        [next.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
        [next.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-8],
    ]];
    self.overlay = box;
    self.currentLabel = cur;
    self.nextLabel = next;
}

- (void)fetchLyricsForKey:(NSString *)key title:(NSString *)title
                   artist:(NSString *)artist duration:(NSTimeInterval)duration {
    NSCharacterSet *cs = NSCharacterSet.URLQueryAllowedCharacterSet;
    NSString *q = [NSString stringWithFormat:
        @"track_name=%@&artist_name=%@",
        [title stringByAddingPercentEncodingWithAllowedCharacters:cs],
        [artist stringByAddingPercentEncodingWithAllowedCharacters:cs]];
    NSString *urlStr = [NSString stringWithFormat:
        @"https://lrclib.net/api/search?%@", q];
    NSMutableURLRequest *req =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    [req setValue:@"CodaTweak/1.0 (personal sideload tweak)"
        forHTTPHeaderField:@"User-Agent"];
    req.timeoutInterval = 10;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSArray *results = data
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
            : nil;
        NSDictionary *best = nil;
        double bestDiff = DBL_MAX;
        if ([results isKindOfClass:NSArray.class]) {
            for (NSDictionary *r in results) {
                NSString *synced = r[@"syncedLyrics"];
                if (![synced isKindOfClass:NSString.class] || !synced.length)
                    continue;
                double diff = duration > 0
                    ? fabs([r[@"duration"] doubleValue] - duration) : 0;
                if (diff < bestDiff) { bestDiff = diff; best = r; }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *lines = best ? CTParseLRC(best[@"syncedLyrics"]) : nil;
            self.cache[key] = lines.count ? lines : NSNull.null;
            if ([self.trackKey isEqualToString:key])
                self.lines = lines.count ? lines : nil;
        });
    }] resume];
}

- (void)tick {
    // Visibility check walks the a11y tree; throttle to ~1s.
    if (!self.lastVisibilityCheck ||
        [self.lastVisibilityCheck timeIntervalSinceNow] < -1.0) {
        self.lastVisibilityCheck = [NSDate date];
        self.playerVisible = CTPlayerVisible();
    }
    UIWindow *w = CTKeyWindow();
    if (!self.playerVisible || !w) {
        self.overlay.hidden = YES;
        return;
    }

    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    NSString *title = info[MPMediaItemPropertyTitle];
    NSString *artist = info[MPMediaItemPropertyArtist] ?: @"";
    if (!title.length) { self.overlay.hidden = YES; return; }

    NSString *key = [NSString stringWithFormat:@"%@|%@", title, artist];
    if (![key isEqualToString:self.trackKey]) {
        self.trackKey = key;
        self.lines = nil;
        id cached = self.cache[key];
        if ([cached isKindOfClass:NSArray.class]) {
            self.lines = cached;
        } else if (!cached) {
            NSTimeInterval dur =
                [info[MPMediaItemPropertyPlaybackDuration] doubleValue];
            [self fetchLyricsForKey:key title:title artist:artist duration:dur];
        }
    }

    // Anchor elapsed time; nowPlayingInfo elapsed only updates on changes.
    double elapsed = [info[MPNowPlayingInfoPropertyElapsedPlaybackTime] doubleValue];
    double rate = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue];
    if (fabs(elapsed - self.anchorElapsed) > 1.5 || rate != self.rate ||
        !self.anchorDate) {
        self.anchorElapsed = elapsed;
        self.anchorDate = [NSDate date];
        self.rate = rate;
    }
    NSTimeInterval pos = self.anchorElapsed +
        self.rate * [[NSDate date] timeIntervalSinceDate:self.anchorDate];

    if (!self.lines.count) { self.overlay.hidden = YES; return; }
    NSInteger idx = -1;
    for (NSInteger i = 0; i < (NSInteger)self.lines.count; i++) {
        if (self.lines[i].time <= pos) idx = i; else break;
    }
    [self ensureOverlayInWindow:w];
    // GPT ipa8 layout: cover shrinks, two lines sit under it.
    UIImageView *art = CTArtworkView(w);
    if (art) {
        if (CGAffineTransformIsIdentity(art.transform)) {
            CGFloat h = art.bounds.size.height;
            art.transform = CGAffineTransformTranslate(
                CGAffineTransformMakeScale(0.82, 0.82), 0, -h * 0.10);
        }
        CGRect f = [art convertRect:art.bounds toView:w];
        // scaled visual bottom
        CGFloat visualBottom = f.origin.y + f.size.height * 0.82;
        for (NSLayoutConstraint *c in w.constraints)
            if (c.firstItem == self.overlay &&
                c.firstAttribute == NSLayoutAttributeBottom) {
                c.constant = -(w.bounds.size.height - visualBottom - 76);
            }
    }
    self.overlay.hidden = NO;
    self.currentLabel.text = idx >= 0 ? self.lines[idx].text : @"♪";
    self.nextLabel.text = (idx + 1 < (NSInteger)self.lines.count)
        ? self.lines[idx + 1].text : @"";
}
@end

// rebuild trigger 2026-12-24
// retry 2
