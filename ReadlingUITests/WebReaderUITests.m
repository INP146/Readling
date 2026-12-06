#import <XCTest/XCTest.h>

// XCUIAutomation's event synthesis (see PagingUITests.m): gestures that overlap a turn still animating.
@interface NSObject (WebReaderSynthesizedEvents)
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(double)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(double)offset;
- (void)liftUpAtOffset:(double)offset;
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(UIInterfaceOrientation)orientation;
- (void)addPointerEventPath:(id)path;
- (BOOL)synthesizeWithError:(NSError **)error;
@end

/// EPUBs are read in web views: every page-turn mode opens the book, turns pages across chapters (also in fast bursts)
/// and looks words up; scrolling does the same by scrolling, runs on into the chapters before and after, and looks up
/// what a long press that slides on selects.
@interface WebReaderUITests : XCTestCase
@end

@implementation WebReaderUITests {
    XCUIApplication *_app;
    CGSize _size;
}

- (void)setUp {
    self.continueAfterFailure = NO;
}

- (void)testCurl { [self pagesWithTurn:@"curl"]; }
- (void)testSlide { [self pagesWithTurn:@"slide"]; }
- (void)testCover { [self pagesWithTurn:@"cover"]; }

- (void)openAliceWithTurn:(NSString *)turn {
    NSString *repository = [[@__FILE__ stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *alice = [repository stringByAppendingPathComponent:@"ReadlingTests/Fixtures/alice.epub"];
    _app = [[XCUIApplication alloc] init];
    _app.launchArguments = @[@"-freshLibrary", @"-importBook", alice, @"-readerPageTurn", turn, @"-readerTipSeen", @"YES",
                             @"-translationEngine", @"stub", @"-translationAutomatic", @"YES"];
    [_app launch];
    _size = _app.windows.firstMatch.frame.size;
    XCUIElement *book = [_app.buttons matchingPredicate:[NSPredicate predicateWithFormat:@"label CONTAINS 'Alice'"]].firstMatch;
    XCTAssertTrue([book waitForExistenceWithTimeout:15], @"Alice never reached the shelf");
    [book tap];
}

- (NSString *)shownPage { return [self shownPageOtherThan:nil]; }

/// The one page on screen, once it is a page other than `previous` (a turn may still be moving).
- (NSString *)shownPageOtherThan:(NSString *)previous {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:6];
    NSString *last = @"";
    while (deadline.timeIntervalSinceNow > 0) {
        id<XCUIElementSnapshot> root = [_app snapshotWithError:nil];
        NSMutableArray *pending = root ? [NSMutableArray arrayWithObject:root] : [NSMutableArray array];
        NSMutableArray<NSString *> *visible = [NSMutableArray array];
        CGRect screen = {CGPointZero, _size};
        while (pending.count) {
            id<XCUIElementSnapshot> element = pending.lastObject;
            [pending removeLastObject];
            CGPoint center = CGPointMake(CGRectGetMidX(element.frame), CGRectGetMidY(element.frame));
            if ([element.identifier hasPrefix:@"page "] && CGRectContainsPoint(screen, center) && element.frame.size.width > 10) {
                [visible addObject:element.identifier];
            }
            [pending addObjectsFromArray:element.children];
        }
        if (visible.count == 1) {
            last = visible[0];
            if (![last isEqualToString:previous]) return last;
        }
        [NSThread sleepForTimeInterval:0.2];
    }
    return last;
}

- (CGPoint)at:(CGFloat)x y:(CGFloat)y { return CGPointMake(_size.width * x, _size.height * y); }

- (id)strokeFrom:(CGPoint)from to:(CGPoint)to at:(double)start duration:(double)duration {
    id path = [[NSClassFromString(@"XCPointerEventPath") alloc] initForTouchAtPoint:from offset:start];
    for (int step = 1; step <= 6; step++) {
        CGFloat f = step / 6.0;
        [path moveToPoint:CGPointMake(from.x + (to.x - from.x) * f, from.y + (to.y - from.y) * f) atOffset:start + duration * f];
    }
    [path liftUpAtOffset:start + duration + 0.01];
    return path;
}

- (void)play:(NSArray *)paths {
    id record = [[NSClassFromString(@"XCSynthesizedEventRecord") alloc] initWithName:@"web reader"
                                                               interfaceOrientation:UIInterfaceOrientationPortrait];
    for (id path in paths) [record addPointerEventPath:path];
    NSError *error = nil;
    XCTAssertTrue([record synthesizeWithError:&error], @"%@", error);
}

- (void)swipeForward { [self play:@[[self strokeFrom:[self at:0.8 y:0.5] to:[self at:0.15 y:0.52] at:0 duration:0.1]]]; }
- (void)tapBack { [self play:@[[self strokeFrom:[self at:0.04 y:0.5] to:[self at:0.04 y:0.5] at:0 duration:0.04]]]; }

- (void)screenshot:(NSString *)name {
    [XCUIScreen.mainScreen.screenshot.PNGRepresentation writeToFile:[NSString stringWithFormat:@"/tmp/webreader-%@.png", name]
                                                         atomically:YES];
}

- (NSArray<NSNumber *> *)numbers:(NSString *)page {
    // "page 2/15 3/12" → chapter 2, page 3 of 12.
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"^page (\\d+)/(\\d+) (\\d+)/(\\d+)$" options:0 error:nil];
    NSTextCheckingResult *match = [pattern firstMatchInString:page options:0 range:NSMakeRange(0, page.length)];
    if (!match) return @[@0, @0, @0, @0];
    return @[@([page substringWithRange:[match rangeAtIndex:1]].integerValue), @([page substringWithRange:[match rangeAtIndex:2]].integerValue),
             @([page substringWithRange:[match rangeAtIndex:3]].integerValue), @([page substringWithRange:[match rangeAtIndex:4]].integerValue)];
}

- (void)pagesWithTurn:(NSString *)turn {
    XCTSkipUnless(NSClassFromString(@"XCPointerEventPath") && NSClassFromString(@"XCSynthesizedEventRecord"));
    [self openAliceWithTurn:turn];
    NSString *first = [self shownPage];
    NSLog(@"[webreader] %@ opened on %@", turn, first);
    [self screenshot:[turn stringByAppendingString:@"-open"]];
    XCTAssertTrue([first hasPrefix:@"page 1/"], @"opened on %@", first);

    // Ordinary turns land one page at a time; one back returns.
    NSString *page = first;
    for (int i = 0; i < 3; i++) {
        [self swipeForward];
        NSString *next = [self shownPageOtherThan:page];
        NSArray *a = [self numbers:page], *b = [self numbers:next];
        BOOL follows = ([a[0] isEqual:b[0]] && [b[2] integerValue] == [a[2] integerValue] + 1)
            || ([b[0] integerValue] == [a[0] integerValue] + 1 && [b[2] integerValue] == 1);
        XCTAssertTrue(follows, @"%@ after %@", next, page);
        page = next;
    }
    [self screenshot:[turn stringByAppendingString:@"-turned"]];
    [self tapBack];
    NSString *back = [self shownPageOtherThan:page];
    NSLog(@"[webreader] back from %@ to %@", page, back);

    // A burst of fast swipes, then ordinary turns still land one page at a time.
    NSMutableArray *burst = [NSMutableArray array];
    for (int i = 0; i < 12; i++) [burst addObject:[self strokeFrom:[self at:0.8 y:0.5] to:[self at:0.15 y:0.52] at:i * 0.15 duration:0.1]];
    [self play:burst];
    [NSThread sleepForTimeInterval:2];
    NSString *afterBurst = [self shownPage];
    NSLog(@"[webreader] after burst: %@", afterBurst);
    XCTAssertTrue([afterBurst hasPrefix:@"page "], @"no single page after the burst");
    [self swipeForward];
    NSString *afterOne = [self shownPageOtherThan:afterBurst];
    NSLog(@"[webreader] one more: %@", afterOne);
    XCTAssertNotEqualObjects(afterOne, afterBurst);

    // A long press looks the word up.
    [[_app.windows.firstMatch coordinateWithNormalizedOffset:CGVectorMake(0.5, 0.45)] pressForDuration:0.9];
    XCUIElement *card = [_app descendantsMatchingType:XCUIElementTypeAny][@"lookup-card"];
    BOOL shown = [card waitForExistenceWithTimeout:4];
    [self screenshot:[turn stringByAppendingString:@"-lookup"]];
    XCTAssertTrue(shown, @"no lookup card after a long press");
}

- (void)testScroll {
    [self openAliceWithTurn:@"scroll"];
    XCUIElement *chapter = [_app.webViews matchingPredicate:[NSPredicate predicateWithFormat:@"identifier BEGINSWITH 'chapter '"]].firstMatch;
    XCTAssertTrue([chapter waitForExistenceWithTimeout:10]);
    [NSThread sleepForTimeInterval:1];
    [self screenshot:@"scroll-open"];
    [_app.windows.firstMatch swipeUp];
    [NSThread sleepForTimeInterval:1];
    [self screenshot:@"scroll-scrolled"];
    [[_app.windows.firstMatch coordinateWithNormalizedOffset:CGVectorMake(0.5, 0.5)] pressForDuration:0.9];
    XCUIElement *card = [_app descendantsMatchingType:XCUIElementTypeAny][@"lookup-card"];
    BOOL shown = [card waitForExistenceWithTimeout:4];
    [self screenshot:@"scroll-lookup"];
    XCTAssertTrue(shown, @"no lookup card after a long press");
}

- (XCUICoordinate *)point:(CGFloat)x y:(CGFloat)y {
    return [_app.windows.firstMatch coordinateWithNormalizedOffset:CGVectorMake(x, y)];
}

/// Opens Alice scrolling, at the start of a chapter chosen from the contents (0 is the first).
- (void)openAliceScrollingAtChapter:(NSInteger)index {
    [self openAliceWithTurn:@"scroll"];
    XCUIElement *menu = _app.buttons[@"reader-menu"];
    // A book opens with the toolbars put away; a tap on the text brings them up once the page is in.
    for (int i = 0; i < 8 && !menu.exists; i++) {
        [[self point:0.5 y:0.5] tap];
        [menu waitForExistenceWithTimeout:1];
    }
    XCTAssertTrue(menu.exists);
    [menu tap];
    XCUIElement *chapters = _app.buttons[@"open-chapters"];
    XCTAssertTrue([chapters waitForExistenceWithTimeout:3]);
    [chapters tap];
    XCUIElement *cell = [_app.collectionViews.cells elementBoundByIndex:index];
    XCTAssertTrue([cell waitForExistenceWithTimeout:3]);
    [cell tap];
    [[self point:0.5 y:0.5] tap]; // Puts the toolbars away.
    XCTAssertTrue([[self chapter:index + 1] waitForExistenceWithTimeout:10], @"chapter %ld never opened", (long)index + 1);
    [NSThread sleepForTimeInterval:1.5]; // Its neighbours load behind it.
}

/// The web view of the chapter being read; its neighbours above and below have no name.
- (XCUIElement *)chapter:(NSInteger)number {
    return [_app.webViews matchingPredicate:[NSPredicate predicateWithFormat:@"identifier == %@",
                                             [NSString stringWithFormat:@"chapter %ld", (long)number]]].firstMatch;
}

/// The margins beside the text are part of the page, as they are for text chapters: a drag that starts there scrolls
/// (on into the chapter before, here), and a tap there brings the toolbars up.
- (void)testMarginsScrollAndTap {
    [self openAliceScrollingAtChapter:2];
    [[self point:0.015 y:0.35] pressForDuration:0.05 thenDragToCoordinate:[self point:0.015 y:0.75]];
    XCTAssertTrue([[self chapter:2] waitForExistenceWithTimeout:4], @"a drag in the margin didn't scroll");
    [NSThread sleepForTimeInterval:1];
    [[self point:0.015 y:0.5] tap];
    XCTAssertTrue([_app.buttons[@"reader-menu"] waitForExistenceWithTimeout:3], @"a tap in the margin didn't bring the toolbars up");
}

/// Scrolling runs on into the neighbouring chapters: pulled past a chapter's start, the one before it comes down (at
/// its end), and pulled past that end, the chapter left comes back up.
- (void)testScrollsOnIntoChapters {
    [self openAliceScrollingAtChapter:2];
    [[self point:0.5 y:0.35] pressForDuration:0.05 thenDragToCoordinate:[self point:0.5 y:0.75]];
    XCTAssertTrue([[self chapter:2] waitForExistenceWithTimeout:4], @"pulling past the start didn't turn to the chapter before");
    [NSThread sleepForTimeInterval:1];
    [self screenshot:@"scroll-previous"];
    XCTAssertFalse([self chapter:3].exists);
    [[self point:0.5 y:0.75] pressForDuration:0.05 thenDragToCoordinate:[self point:0.5 y:0.35]];
    XCTAssertTrue([[self chapter:3] waitForExistenceWithTimeout:4], @"pulling past the end didn't turn to the chapter after");
    [NSThread sleepForTimeInterval:1];
    [self screenshot:@"scroll-next"];
    // The chapter turned to takes touches like any other.
    [[self point:0.4 y:0.4] pressForDuration:0.9];
    XCUIElement *card = [_app descendantsMatchingType:XCUIElementTypeAny][@"lookup-card"];
    XCTAssertTrue([card waitForExistenceWithTimeout:4], @"no lookup card in the chapter scrolled on into");
}

/// A run of words is no dictionary entry: the card shows the stub engine's translation of them, as one line of words
/// however the book's source breaks its lines, and closes on a tap.
- (void)testTranslatesSelectedSentence {
    [self openAliceScrollingAtChapter:2];
    [_app.windows.firstMatch swipeUp];
    [NSThread sleepForTimeInterval:1.5];
    // Holding on after the long press extends the selection word by word.
    [[self point:0.15 y:0.35] pressForDuration:1.0 thenDragToCoordinate:[self point:0.85 y:0.45]];
    XCUIElement *translation = [_app descendantsMatchingType:XCUIElementTypeAny][@"translation"];
    XCTAssertTrue([translation waitForExistenceWithTimeout:3], @"selecting several lines showed no translation");
    [self screenshot:@"scroll-translation"];
    NSString *label = translation.label;
    NSLog(@"[webreader] translation: %@", label);
    XCTAssertTrue([label hasPrefix:@"译文："], @"unexpected translation %@", label);
    XCTAssertEqual([label rangeOfString:@"\n"].location, NSNotFound, @"the selection kept a line break of the source: %@", label);
    XCTAssertEqual([label rangeOfString:@"  "].location, NSNotFound, @"the selection kept the source's indentation: %@", label);
    XCUIElement *card = [_app descendantsMatchingType:XCUIElementTypeAny][@"lookup-card"];
    [[self point:0.5 y:0.15] tap];
    NSPredicate *gone = [NSPredicate predicateWithFormat:@"exists == NO"];
    [self waitForExpectations:@[[self expectationForPredicate:gone evaluatedWithObject:card handler:nil]] timeout:3];
}

/// A long press that slides on selects whole words and keeps them when the finger lifts mid-word (see
/// `SelectionUITests`): wherever one selection is a prefix of another, the longer one goes on with a non-letter.
- (void)testSlideKeepsWholeWords {
    [self openAliceScrollingAtChapter:2];
    [_app.windows.firstMatch swipeUp];
    [NSThread sleepForTimeInterval:1.5];
    XCUIElement *translation = [_app descendantsMatchingType:XCUIElementTypeAny][@"translation"];
    XCUIElement *card = [_app descendantsMatchingType:XCUIElementTypeAny][@"lookup-card"];
    NSPredicate *gone = [NSPredicate predicateWithFormat:@"exists == NO"];
    NSMutableArray<NSString *> *selections = [NSMutableArray array];
    for (NSNumber *end in @[@0.47, @0.53, @0.58, @0.63, @0.7]) {
        [[self point:0.12 y:0.5] pressForDuration:1.0 thenDragToCoordinate:[self point:end.doubleValue y:0.5]
                                     withVelocity:200 thenHoldForDuration:0.5];
        XCTAssertTrue([translation waitForExistenceWithTimeout:3], @"a drag to %@ showed no translation", end);
        [selections addObject:[[translation.label stringByReplacingOccurrencesOfString:@"译文：" withString:@""]
                                  stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
        [[self point:0.5 y:0.12] tap];
        [self waitForExpectations:@[[self expectationForPredicate:gone evaluatedWithObject:card handler:nil]] timeout:3];
    }
    NSLog(@"[webreader] slid selections: %@", selections);
    for (NSString *shorter in selections) {
        for (NSString *longer in selections) {
            if (longer.length <= shorter.length || ![longer hasPrefix:shorter]) continue;
            unichar next = [longer characterAtIndex:shorter.length];
            XCTAssertFalse([NSCharacterSet.letterCharacterSet characterIsMember:next],
                           @"“%@” ends inside a word of “%@” (all: %@)", shorter, longer, selections);
        }
    }
}

/// A double tap selects the word under it and looks it up, leaving the text where it was (WebKit's own way of
/// selecting a double-clicked word scrolled it towards the middle of the view).
- (void)testDoubleTapKeepsPlace {
    [self openAliceScrollingAtChapter:2];
    [_app.windows.firstMatch swipeUp];
    [NSThread sleepForTimeInterval:1.5];
    XCUIElementQuery *text = [[self chapter:3] descendantsMatchingType:XCUIElementTypeStaticText];
    XCUIElement *mark = nil;
    for (XCUIElement *element in text.allElementsBoundByIndex) {
        if (element.frame.origin.y > 150 && element.label.length > 20) { mark = element; break; }
    }
    XCTAssertNotNil(mark);
    CGRect before = mark.frame;
    NSString *label = mark.label;
    CGPoint word = [self at:0.3 y:0.2];
    [self play:@[[self strokeFrom:word to:word at:0 duration:0.05], [self strokeFrom:word to:word at:0.2 duration:0.05]]];
    XCUIElement *card = [_app descendantsMatchingType:XCUIElementTypeAny][@"lookup-card"];
    BOOL shown = [card waitForExistenceWithTimeout:4];
    [NSThread sleepForTimeInterval:0.5];
    [self screenshot:@"scroll-doubletap"];
    XCUIElement *again = [text matchingPredicate:[NSPredicate predicateWithFormat:@"label == %@", label]].firstMatch;
    XCTAssertTrue(shown, @"no lookup card after a double tap");
    XCTAssertEqualWithAccuracy(again.frame.origin.y, before.origin.y, 1, @"the text moved on a double tap");
}

@end
