#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Work around Reynard 0.23.3's first-composition caret off-by-one bug in
// contenteditable rich-text editors (e.g. antigravity.google.com) on iOS 15:
// wrapping initial text in a <p> block adds a leading '\n' flat-text offset
// (+1), causing UnmarkText(aPreserveSelection=true) to pull the caret back by
// 1 character before the last committed character, and refreshSelectionUI on
// iOS <17 skips notifying UIKit's UITextSelection when marked text ends.

static BOOL CGIMEFixInstalled = NO;
static IMP CGOriginalSetAttributedMarkedText = NULL;
static IMP CGOriginalUnmarkText = NULL;
static IMP CGOriginalInsertText = NULL;
static IMP CGOriginalSetSelectedTextRange = NULL;

static char CGLastMarkedTextKey;
static char CGLastMarkedAtEndKey;
static char CGEditGenerationKey;
static char CGFixingCaretKey;

static NSUInteger CGCurrentEditGeneration(id view) {
    NSNumber *num = objc_getAssociatedObject(view, &CGEditGenerationKey);
    return num ? num.unsignedIntegerValue : 0;
}

static NSUInteger CGNextEditGeneration(id view) {
    NSUInteger next = CGCurrentEditGeneration(view) + 1;
    objc_setAssociatedObject(view, &CGEditGenerationKey, @(next),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return next;
}

static void CGFixPostCommitCaretIfNeeded(UIView<UITextInput> *view,
                                         NSString *committedText,
                                         NSUInteger expectedGen) {
    if (!view || !committedText.length) return;
    if ([objc_getAssociatedObject(view, &CGFixingCaretKey) boolValue]) return;
    if (CGCurrentEditGeneration(view) != expectedGen) return;

    unichar lastChar = [committedText characterAtIndex:committedText.length - 1];
    if (lastChar == '\n' || lastChar == '\r') return;
    if ([view markedTextRange] != nil) return;

    UITextRange *sel = [view selectedTextRange];
    UITextPosition *docStart = [view beginningOfDocument];
    UITextPosition *docEnd = [view endOfDocument];
    if (!sel || !docStart || !docEnd) return;

    NSInteger selStart = [view offsetFromPosition:docStart toPosition:sel.start];
    NSInteger selEnd = [view offsetFromPosition:docStart toPosition:sel.end];
    NSInteger docLen = [view offsetFromPosition:docStart toPosition:docEnd];
    if (selStart != selEnd || selStart < 0 || docLen <= 0 || selStart >= docLen) return;

    NSInteger L = (NSInteger)committedText.length;

    // If the caret already sits directly after the committed text, leave it untouched.
    if (selStart >= L) {
        UITextPosition *beforePos = [view positionFromPosition:docStart offset:selStart - L];
        if (beforePos) {
            UITextRange *beforeRange = [view textRangeFromPosition:beforePos toPosition:sel.start];
            NSString *beforeStr = beforeRange ? [view textInRange:beforeRange] : nil;
            if ([beforeStr isEqualToString:committedText]) return;
        }
    }

    // Check if the committed text actually ends 1..2 UTF-16 code units ahead of selStart.
    NSInteger maxShift = MIN(2, MIN(L, docLen - selStart));
    for (NSInteger shift = 1; shift <= maxShift; shift++) {
        NSInteger targetEnd = selStart + shift;
        NSInteger targetStart = targetEnd - L;
        if (targetStart < 0) continue;

        UITextPosition *candStart = [view positionFromPosition:docStart offset:targetStart];
        UITextPosition *candEnd = [view positionFromPosition:docStart offset:targetEnd];
        if (!candStart || !candEnd) continue;

        UITextRange *candRange = [view textRangeFromPosition:candStart toPosition:candEnd];
        NSString *candStr = candRange ? [view textInRange:candRange] : nil;
        if ([candStr isEqualToString:committedText]) {
            objc_setAssociatedObject(view, &CGFixingCaretKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UITextRange *newSel = [view textRangeFromPosition:candEnd toPosition:candEnd];
            if (newSel) {
                [view setSelectedTextRange:newSel];

                SEL assistantSel = NSSelectorFromString(@"interactionAssistant");
                if ([view respondsToSelector:assistantSel]) {
                    id assistant = ((id (*)(id, SEL))objc_msgSend)(view, assistantSel);
                    SEL selChanged = NSSelectorFromString(@"selectionChanged");
                    if (assistant && [assistant respondsToSelector:selChanged]) {
                        ((void (*)(id, SEL))objc_msgSend)(assistant, selChanged);
                    }
                }
                SEL refreshSel = NSSelectorFromString(@"refreshSelectionUI");
                if ([view respondsToSelector:refreshSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(view, refreshSel);
                }
            }
            objc_setAssociatedObject(view, &CGFixingCaretKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            break;
        }
    }
}

static BOOL CGIsTextInputView(id obj) {
    if (!obj) return NO;
    return [obj conformsToProtocol:@protocol(UITextInput)] ||
           ([obj respondsToSelector:@selector(selectedTextRange)] &&
            [obj respondsToSelector:@selector(textInRange:)]);
}

static void CGSchedulePostCommitCaretFix(UIView<UITextInput> *view,
                                         NSString *committedText,
                                         NSUInteger gen) {
    CGFixPostCommitCaretIfNeeded(view, committedText, gen);
    __weak UIView<UITextInput> *weakView = view;
    NSString *copied = [committedText copy];
    for (NSNumber *delayNum in @[@0.04, @0.12]) {
        NSTimeInterval delay = delayNum.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView<UITextInput> *strongView = weakView;
            if (strongView) {
                CGFixPostCommitCaretIfNeeded(strongView, copied, gen);
            }
        });
    }
}

static void CGChildViewSetAttributedMarkedText(id self, SEL _cmd,
                                              NSAttributedString *text,
                                              NSRange selectedRange) {
    NSString *str = text.string ?: @"";
    BOOL atEnd = (selectedRange.length == 0 && selectedRange.location >= str.length);
    objc_setAssociatedObject(self, &CGLastMarkedTextKey,
                             str.length ? [str copy] : nil,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(self, &CGLastMarkedAtEndKey, @(atEnd),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGNextEditGeneration(self);
    if (CGOriginalSetAttributedMarkedText) {
        ((void (*)(id, SEL, NSAttributedString *, NSRange))CGOriginalSetAttributedMarkedText)
            (self, _cmd, text, selectedRange);
    }
}

static void CGChildViewUnmarkText(id self, SEL _cmd) {
    NSString *marked = objc_getAssociatedObject(self, &CGLastMarkedTextKey);
    BOOL atEnd = [objc_getAssociatedObject(self, &CGLastMarkedAtEndKey) boolValue];
    objc_setAssociatedObject(self, &CGLastMarkedTextKey, nil,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(self, &CGLastMarkedAtEndKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSUInteger gen = CGNextEditGeneration(self);
    if (CGOriginalUnmarkText) {
        ((void (*)(id, SEL))CGOriginalUnmarkText)(self, _cmd);
    }
    if (atEnd && marked.length > 0 && CGIsTextInputView(self)) {
        CGSchedulePostCommitCaretFix((UIView<UITextInput> *)self, marked, gen);
    }
}

static void CGChildViewInsertText(id self, SEL _cmd, NSString *text) {
    objc_setAssociatedObject(self, &CGLastMarkedTextKey, nil,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(self, &CGLastMarkedAtEndKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSUInteger gen = CGNextEditGeneration(self);
    if (CGOriginalInsertText) {
        ((void (*)(id, SEL, NSString *))CGOriginalInsertText)(self, _cmd, text);
    }
    if (text.length > 0 && CGIsTextInputView(self)) {
        CGSchedulePostCommitCaretFix((UIView<UITextInput> *)self, text, gen);
    }
}

static void CGChildViewSetSelectedTextRange(id self, SEL _cmd, UITextRange *range) {
    if (![objc_getAssociatedObject(self, &CGFixingCaretKey) boolValue]) {
        CGNextEditGeneration(self);
    }
    if (CGOriginalSetSelectedTextRange) {
        ((void (*)(id, SEL, UITextRange *))CGOriginalSetSelectedTextRange)(self, _cmd, range);
    }
}

void CGInstallIMEFixes(void) {
    if (CGIMEFixInstalled) return;
    Class cls = NSClassFromString(@"ChildView");
    if (!cls) return;

    Method mSetMarked = class_getInstanceMethod(cls, @selector(setAttributedMarkedText:selectedRange:));
    if (mSetMarked) {
        CGOriginalSetAttributedMarkedText = method_getImplementation(mSetMarked);
        class_replaceMethod(cls, @selector(setAttributedMarkedText:selectedRange:),
                            (IMP)CGChildViewSetAttributedMarkedText,
                            method_getTypeEncoding(mSetMarked));
    }

    Method mUnmark = class_getInstanceMethod(cls, @selector(unmarkText));
    if (mUnmark) {
        CGOriginalUnmarkText = method_getImplementation(mUnmark);
        class_replaceMethod(cls, @selector(unmarkText),
                            (IMP)CGChildViewUnmarkText,
                            method_getTypeEncoding(mUnmark));
    }

    Method mInsert = class_getInstanceMethod(cls, @selector(insertText:));
    if (mInsert) {
        CGOriginalInsertText = method_getImplementation(mInsert);
        class_replaceMethod(cls, @selector(insertText:),
                            (IMP)CGChildViewInsertText,
                            method_getTypeEncoding(mInsert));
    }

    Method mSetSel = class_getInstanceMethod(cls, @selector(setSelectedTextRange:));
    if (mSetSel) {
        CGOriginalSetSelectedTextRange = method_getImplementation(mSetSel);
        class_replaceMethod(cls, @selector(setSelectedTextRange:),
                            (IMP)CGChildViewSetSelectedTextRange,
                            method_getTypeEncoding(mSetSel));
    }

    CGIMEFixInstalled = YES;
}
