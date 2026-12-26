#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "YTMCrossfade.h"

@protocol YTMUHeader <NSObject>
- (UIView *)collapseButton;
- (UIView *)audioVideoSwitch;
- (UIView *)castButton;
- (UIView *)actionButton;
@end

@interface YTMUFadeDurationPanel : UIControl
@property(nonatomic, strong) UILabel *value;
@property(nonatomic, strong) UISlider *slider;
@end

@implementation YTMUFadeDurationPanel
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.48];
    self.accessibilityViewIsModal = YES;
    [self addTarget:self action:@selector(cancel) forControlEvents:UIControlEventTouchUpInside];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = UIColor.secondarySystemBackgroundColor;
    card.layer.cornerRadius = 22;
    [self addSubview:card];
    UILabel *title = [UILabel new];
    title.text = @"Crossfade duration";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.75;
    _value = [UILabel new];
    _value.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightSemibold];
    [_value setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[title, _value]];
    heading.spacing = 12;
    _slider = [UISlider new];
    _slider.minimumValue = 1;
    _slider.maximumValue = 12;
    _slider.value = YTMUCrossfadeDuration();
    _slider.accessibilityLabel = title.text;
    [_slider addTarget:self action:@selector(updateSeconds) forControlEvents:UIControlEventValueChanged];
    [self updateSeconds];
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setTitle:@"Cancel" forState:UIControlStateNormal];
    [cancel addTarget:self action:@selector(cancel) forControlEvents:UIControlEventTouchUpInside];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"Done" forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [done addTarget:self action:@selector(saveSeconds) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[cancel, [UIView new], done]];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[heading, _slider, actions]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];
    UILayoutGuide *safe = self.safeAreaLayoutGuide;
    NSLayoutConstraint *width = [card.widthAnchor constraintEqualToConstant:340];
    width.priority = 999;
    [NSLayoutConstraint activateConstraints:@[
        width, [card.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-32],
        [card.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22],
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
        [_slider.heightAnchor constraintEqualToConstant:44],
        [actions.heightAnchor constraintEqualToConstant:44],
        [done.widthAnchor constraintGreaterThanOrEqualToConstant:50]
    ]];
    return self;
}
- (void)updateSeconds {
    NSInteger seconds = lroundf(self.slider.value);
    self.value.text = [NSString stringWithFormat:@"%ld s", (long)seconds];
    self.slider.accessibilityValue = self.value.text;
}
- (void)saveSeconds {
    NSInteger seconds = lroundf(self.slider.value);
    if (seconds != YTMUCrossfadeDuration()) YTMUSetCrossfadeDuration(seconds);
    [self cancel];
}
- (void)cancel {
    [self removeFromSuperview];
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, nil);
}
- (BOOL)accessibilityPerformEscape {
    [self cancel];
    return YES;
}
@end

@interface YTMUFadeButton : UIButton
@property(nonatomic, strong) UIView *pill;
@property(nonatomic, strong) UILabel *valueLabel;
@property(nonatomic, strong) UIImageView *curves;
@end

@implementation YTMUFadeButton
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.accessibilityLabel = @"Crossfade";
    self.accessibilityHint = @"Double tap to toggle. Hold to change duration.";
    self.accessibilityCustomActions = @[[[UIAccessibilityCustomAction alloc]
        initWithName:@"Change crossfade duration" target:self selector:@selector(showDuration)]];
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(holdFade:)];
    hold.minimumPressDuration = 0.45;
    hold.cancelsTouchesInView = YES;
    [self addGestureRecognizer:hold];
    _pill = [UIView new];
    _pill.userInteractionEnabled = NO;
    _pill.layer.cornerRadius = 14;
    [self addSubview:_pill];
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(20, 18)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        UIBezierPath *path = [UIBezierPath bezierPath];
        path.lineWidth = 2;
        path.lineCapStyle = kCGLineCapRound;
        for (int i = 0; i < 2; i++) {
            CGFloat a = i ? 3 : 15, b = 18 - a;
            [path moveToPoint:CGPointMake(1, a)];
            [path addCurveToPoint:CGPointMake(19, b) controlPoint1:CGPointMake(9, a)
                   controlPoint2:CGPointMake(11, b)];
        }
        [path stroke];
    }];
    _curves = [[UIImageView alloc] initWithImage:[image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    [_pill addSubview:_curves];
    _valueLabel = [UILabel new];
    _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    _valueLabel.textAlignment = NSTextAlignmentCenter;
    [_pill addSubview:_valueLabel];
    [self addTarget:self action:@selector(toggleFade) forControlEvents:UIControlEventTouchUpInside];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshFade:)
        name:@"YTMU.Crossfade.Changed" object:nil];
    [self refreshFade:nil];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds);
    self.pill.frame = CGRectMake(0, CGRectGetMidY(self.bounds) - 14, width, 28);
    self.curves.frame = CGRectMake(7, 5, 20, 18);
    self.valueLabel.frame = CGRectMake(28, 0, width - 31, 28);
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self refreshFade:nil];
}
- (void)refreshFade:(NSNotification *)notification {
    BOOL on = YTMUCrossfadeEnabled();
    NSInteger seconds = YTMUCrossfadeDuration();
    self.selected = on;
    self.pill.backgroundColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:0 alpha:0.5];
    self.curves.tintColor = self.valueLabel.textColor = on ? UIColor.blackColor : UIColor.whiteColor;
    self.valueLabel.text = on ? [NSString stringWithFormat:@"%lds", (long)seconds] : @"Off";
    self.accessibilityValue = on ? [NSString stringWithFormat:@"On, %ld seconds", (long)seconds] : @"Off";
}
- (void)holdFade:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    [self cancelTrackingWithEvent:nil];
    self.highlighted = NO;
    if ([self showDuration]) [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
}
- (BOOL)showDuration {
    UIWindow *window = self.window;
    if (!window) return NO;
    for (UIView *child in window.subviews)
        if ([child isKindOfClass:YTMUFadeDurationPanel.class]) return NO;
    YTMUFadeDurationPanel *panel = [[YTMUFadeDurationPanel alloc] initWithFrame:window.bounds];
    panel.overrideUserInterfaceStyle = self.traitCollection.userInterfaceStyle;
    [window addSubview:panel];
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, panel.slider);
    return YES;
}
- (void)toggleFade {
    YTMUSetCrossfadeEnabled(!YTMUCrossfadeEnabled());
}
@end

static char fadeButtonKey;
%hook YTMPlayerHeaderView
- (void)layoutSubviews {
    %orig;
    if (!YTMUCrossfadeAvailable()) return;
    UIView<YTMUHeader> *header = (id)self;
    YTMUFadeButton *button = objc_getAssociatedObject(header, &fadeButtonKey);
    UIView *collapse = [header collapseButton];
    if (!collapse.superview || collapse.hidden) {
        button.hidden = YES;
        return;
    }
    CGRect anchor = [collapse convertRect:collapse.bounds toView:header];
    BOOL rtl = header.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat x = rtl ? CGRectGetMinX(anchor) - 62 : CGRectGetMaxX(anchor) + 4;
    CGFloat height = MIN(44, CGRectGetHeight(header.bounds));
    CGFloat y = MAX(0, MIN(CGRectGetMidY(anchor) - height / 2, CGRectGetHeight(header.bounds) - height));
    CGRect frame = CGRectMake(x, y, 58, height);
    BOOL fits = height >= 28 && CGRectContainsRect(header.bounds, frame);
    for (UIView *view in header.subviews) {
        if (view == button || view == collapse || view.hidden || view.alpha < 0.01 ||
            CGRectContainsRect(view.frame, header.bounds)) continue;
        if (CGRectIntersectsRect(view.frame, frame)) fits = NO;
    }
    if (!fits) {
        button.hidden = YES;
        return;
    }
    if (!button) {
        button = [[YTMUFadeButton alloc] initWithFrame:frame];
        objc_setAssociatedObject(header, &fadeButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [header addSubview:button];
    }
    button.frame = frame;
    button.hidden = NO;
}
- (NSArray *)accessibilityElements {
    NSArray *elements = %orig;
    YTMUFadeButton *button = objc_getAssociatedObject(self, &fadeButtonKey);
    if (!elements || !button || button.hidden || [elements containsObject:button]) return elements;
    return [elements arrayByAddingObject:button];
}
%end
