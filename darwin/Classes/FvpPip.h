// ziptv2 fork: Picture in Picture for iOS.
// Plain Objective-C on purpose: every header in this directory is a public module header,
// so no mdk/STL/AVKit types here. The mdk player is passed as an opaque `mdk::Player*`.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <Foundation/Foundation.h>
#if __has_include(<Flutter/Flutter.h>)
#import <Flutter/Flutter.h>
#endif

API_AVAILABLE(ios(15.0))
@interface FvpPip : NSObject
- (instancetype)initWithMessenger:(NSObject<FlutterBinaryMessenger>*)messenger;
/// `player` is an `mdk::Player*`. The most recently bound player wins.
- (void)bindPlayer:(void*)player token:(int64_t)token;
/// Unbinds only if `token` is the currently bound one. Must be called before the player is destroyed.
- (void)unbindPlayerWithToken:(int64_t)token;
- (void)unbindAll;
@end
#endif
