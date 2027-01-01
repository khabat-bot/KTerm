#import <UIKit/UIKit.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@property (strong, nonatomic) UILabel *label;
@property (assign, nonatomic) NSInteger taps;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *controller = [[UIViewController alloc] init];
    controller.view.backgroundColor = [UIColor colorWithRed:0.08 green:0.12 blue:0.20 alpha:1.0];

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightRegular];
    self.label = label;
    [controller.view addSubview:label];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:@"Tap me" forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    [button addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    [controller.view addSubview:button];

    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:controller.view.leadingAnchor constant:24],
        [label.trailingAnchor constraintEqualToAnchor:controller.view.trailingAnchor constant:-24],
        [label.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor constant:-40],
        [button.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
        [button.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:32],
    ]];

    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    [self refreshText];
    return YES;
}

- (void)refreshText {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSInteger launches = [defaults integerForKey:@"SampleGuestLaunches"] + 1;
    [defaults setInteger:launches forKey:@"SampleGuestLaunches"];
    [defaults synchronize];

    NSString *greetingPath = [[NSBundle mainBundle] pathForResource:@"Greeting" ofType:@"txt"];
    NSString *greeting = greetingPath ? [NSString stringWithContentsOfFile:greetingPath encoding:NSUTF8StringEncoding error:nil] : @"(Greeting.txt missing)";
    NSString *name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"Sample Guest";
    self.label.text = [NSString stringWithFormat:@"%@\n%@\nLaunches: %ld\nTaps: %ld\nHome: %@", name, greeting, (long)launches, (long)self.taps, NSHomeDirectory()];
}

- (void)tapped {
    self.taps += 1;
    [self refreshText];
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
